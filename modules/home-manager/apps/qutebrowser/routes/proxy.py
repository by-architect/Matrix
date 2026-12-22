"""matrix-qute-route: the proxy on this machine that qutebrowser sends everything
through, so each tab can go its own way: direct, through a VPN (an .ovpn
file), through Tor, or with custom DNS (the hosts file's entries).

How it works:
  1. qutebrowser's content.proxy is http://127.0.0.1:<port>/ (routes/default.nix).
     systemd listens there (matrix-qute-route.socket) and starts this at the
     first connection; started by hand, it listens itself.
  2. Each QtWebEngine profile logs in to it (proxy authentication) with a user
     name that says its way out, given by the workspaces plugin (route.py):
       all.<tag>    the way all of qutebrowser goes now (state.json's "all")
       vpn.<name>   through the VPN <name>.ovpn in the VPN folder
       tor.<tag>    through Tor, on circuits of its own (one per <tag>)
       dns.<tag>    direct, with custom DNS: a name the hosts file has an entry
                    for goes to the entry's address (as /etc/hosts would have
                    it, for these tabs only), the rest as usual
     and the password in the secret file the plugin makes (0600), so no other
     program can use it. Without a login, or with a wrong one, the answer is
     407: the profile logs in, and nothing goes out before it has.
  3. A VPN is OpenVPN in a network namespace of its own, made without root by
     pasta, with matrix-qute-vpn (netns.py) inside: only the connections asked
     for here use it, and they can use nothing else (they are bound to its
     tun device), so when it is down they fail instead of going direct.
  4. Tor is a tor process of its own, with its SOCKS port on a socket in the
     runtime folder.
  4b. Custom DNS: the hosts file (config's hostsFile; routes/hosts.py edits it
     from the runner) in /etc/hosts' form: an address, then its names, and
     *.example.com for every name under example.com. It is read again when
     it changes (inotify, and every few seconds), and the connections that
     went through custom DNS are closed then, so none keeps the old address.
  5. state.json (the plugin writes it): the way of "all", and the VPNs and Tor
     the tabs want (started before the first connection asks; once the
     qutebrowser that wrote it is gone, none is wanted, and they stop when
     unused). It is read again whenever it changes; when "all" changes, the
     connections that went the old way are closed, so nothing keeps going the
     old way.
     status.json (written here): how each VPN and Tor is doing, for the
     sidebar's icons and the messages.

Run:   matrix-qute-route CONFIG.json   (routes/default.nix writes it)
"""

import asyncio
import base64
import binascii
import collections
import contextlib
import ctypes
import ctypes.util
import hmac
import ipaddress
import json
import os
import re
import signal
import socket
import struct
import sys
import time
import urllib.parse

READ = 65536            # bytes per read when copying
HEAD = 65536            # the most a request's or answer's head may be
CONNECT_TIMEOUT = 30    # seconds for a direct connection
IDLE_STOP = 90          # a VPN or Tor nobody wants is stopped after this long unused
RETRY_AFTER = 20        # a VPN that failed is started again by a new connection after this
HOP = {"connection", "keep-alive", "proxy-authorization", "proxy-authenticate",
       "proxy-connection"}


def log(text):
    print(text, file=sys.stderr, flush=True)


class RouteError(Exception):

    """A connection that can't go the way it should (the reason, in words)."""


# --- config, state, secret ----------------------------------------------------------

def runtime_dir(config):
    given = os.environ.get("MATRIX_ROUTE_DIR") or config.get("runtimeDir")
    if given:
        return given
    base = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    return os.path.join(base, "matrix-qute-route")


def state_dir(config):
    given = os.environ.get("MATRIX_ROUTE_STATE") or config.get("stateDir")
    if given:
        return given
    base = os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state")
    return os.path.join(base, "matrix-qute-route")


def valid_name(name):
    """A VPN's name: a file name in the VPN folder (no folders, no hidden files)."""
    return (bool(name) and len(name) <= 200 and "/" not in name
            and not name.startswith(".") and not any(c in name for c in "\0\n\r"))


def parse_login(user):
    """(kind, arg) from a login's user name, or None when it is none of ours."""
    kind, _, arg = user.partition(".")
    arg = urllib.parse.unquote(arg)
    if kind not in ("all", "vpn", "tor", "dns") or not arg:
        return None
    if kind == "vpn" and not valid_name(arg):
        return None
    return kind, arg


def parse_way(text):
    """The way "all" goes, from state.json: ("direct",), ("tor",), ("dns",) or ("vpn", name)."""
    if text == "tor":
        return ("tor",)
    if text == "dns":
        return ("dns",)
    if isinstance(text, str) and text.startswith("vpn:") and valid_name(text[4:]):
        return ("vpn", text[4:])
    return ("direct",)


LABEL = r"[a-z0-9_](?:[a-z0-9_-]{0,61}[a-z0-9_])?"
HOST_NAME = re.compile(rf"(?:\*\.)?(?:{LABEL}\.)*{LABEL}")


def parse_hosts(text):
    """A hosts file's entries, {name: address} (names lower case, *.name for every
    name under it): /etc/hosts' form, an address and then its names, # a comment.
    A name's first entry counts; a line that is none is skipped."""
    found = {}
    for line in text.splitlines():
        words = line.split("#", 1)[0].split()
        if len(words) < 2:
            continue
        try:
            address = str(ipaddress.ip_address(words[0].strip("[]")))
        except ValueError:
            continue
        for word in words[1:]:
            name = word.lower().rstrip(".")
            if HOST_NAME.fullmatch(name) and name not in found:
                found[name] = address
    return found


class Hosts:

    """The custom DNS entries: the hosts file, read again when it changes."""

    def __init__(self, path):
        self.path = path
        self.entries = {}
        self._mtime = None

    def reload(self):
        """Read the file again if it changed; whether its entries did."""
        try:
            mtime = os.stat(self.path).st_mtime_ns if self.path else None
        except OSError:
            mtime = None
        if mtime == self._mtime:
            return False
        self._mtime = mtime
        text = ""
        if mtime is not None:
            try:
                with open(self.path, encoding="utf-8", errors="replace") as f:
                    text = f.read()
            except OSError as e:
                log(f"could not read the hosts file {self.path}: {e}")
        old, self.entries = self.entries, parse_hosts(text)
        return self.entries != old

    def lookup(self, host):
        """The address of a name's entry (its own, else the nearest *. one), or None."""
        host = host.lower().rstrip(".")
        if host in self.entries:
            return self.entries[host]
        labels = host.split(".")
        for i in range(1, len(labels)):
            wild = "*." + ".".join(labels[i:])
            if wild in self.entries:
                return self.entries[wild]
        return None


def write_json(path, data):
    """Write a JSON file whole (a reader never sees half of it)."""
    tmp = f"{path}.{os.getpid()}.tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=1, sort_keys=True)
    os.replace(tmp, path)


class Inotify:

    """Calls back when a file in a folder is written or replaced (Linux inotify)."""

    IN_CLOSE_WRITE = 0x08
    IN_MOVED_TO = 0x80
    IN_NONBLOCK = 0o4000
    IN_CLOEXEC = 0o2000000

    def __init__(self, loop, folder, callback):
        self.fd = -1
        libc = ctypes.CDLL(ctypes.util.find_library("c") or "libc.so.6", use_errno=True)
        fd = libc.inotify_init1(self.IN_NONBLOCK | self.IN_CLOEXEC)
        if fd < 0:
            raise OSError(ctypes.get_errno(), "inotify_init1")
        mask = self.IN_CLOSE_WRITE | self.IN_MOVED_TO
        if libc.inotify_add_watch(fd, folder.encode(), mask) < 0:
            os.close(fd)
            raise OSError(ctypes.get_errno(), "inotify_add_watch")
        self.fd = fd
        self.callback = callback
        loop.add_reader(fd, self._read)

    def _read(self):
        names = set()
        try:
            data = os.read(self.fd, 65536)
        except BlockingIOError:
            return
        offset = 0
        while offset + 16 <= len(data):
            _wd, _mask, _cookie, length = struct.unpack_from("iIII", data, offset)
            raw = data[offset + 16:offset + 16 + length]
            names.add(raw.split(b"\0", 1)[0].decode("utf-8", "replace"))
            offset += 16 + length
        for name in names:
            self.callback(name)


# --- the two directions of a connection ---------------------------------------------

async def copy(reader, writer):
    """Copy until the end; then end the other side's writing too."""
    try:
        while True:
            data = await reader.read(READ)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except (ConnectionError, OSError):
        writer.transport.abort()
        return
    with contextlib.suppress(Exception):
        if writer.can_write_eof():
            writer.write_eof()


async def splice(a, b):
    """Copy both ways between two (reader, writer) pairs until both are done."""
    await asyncio.gather(copy(a[0], b[1]), copy(b[0], a[1]),
                         return_exceptions=True)


def close(writer):
    if writer is None:
        return
    with contextlib.suppress(Exception):
        writer.close()


# --- Tor ------------------------------------------------------------------------------

SOCKS_ERRORS = {
    1: "Tor could not connect (general failure)", 2: "not allowed",
    3: "network unreachable", 4: "host unreachable", 5: "connection refused",
    6: "Tor's circuit timed out", 7: "command not supported",
    8: "address type not supported", 0xF0: "onion service not found",
    0xF1: "onion service descriptor is invalid", 0xF2: "onion service intro failed",
    0xF3: "onion service rendezvous failed", 0xF4: "onion service missing client auth",
    0xF5: "onion service wrong client auth", 0xF6: "bad onion address",
    0xF7: "onion service intro timed out",
}


# The machine's own Tor (matrix/system/tor), while `matrix security shield tor`
# has it on: everything then goes through it, and a second Tor inside it is
# refused ("Tor over Tor"), so the tabs that go through Tor use its SOCKS port.
SYSTEM_TOR_STATE = "/run/matrix/tor.json"
SYSTEM_TOR_SOCKS = ("127.0.0.1", 9050)


def system_tor():
    return os.path.exists(SYSTEM_TOR_STATE)


class Tor:

    """One tor process, started when a connection or a tab wants it; or the
    machine's own Tor while that one is on."""

    def __init__(self, daemon):
        self.daemon = daemon
        self.state = "stopped"     # stopped, starting, up, failed
        self.progress = 0
        self.error = ""
        self.proc = None
        self.sessions = 0
        self.last_used = 0.0
        self.failed_at = 0.0
        self.lines = collections.deque(maxlen=20)
        self.folder = os.path.join(daemon.run, "tor")
        self.socket = os.path.join(self.folder, "socks.sock")
        self._ready = None

    def info(self):
        if system_tor():
            return {"state": "up", "progress": 100, "error": "", "system": True}
        return {"state": self.state, "progress": self.progress, "error": self.error}

    async def start(self):
        if self.state in ("starting", "up"):
            return
        self.state = "starting"
        tor = self.daemon.config.get("tor")
        if not tor:
            self._fail("tor is not installed (routes/default.nix gives its path)")
            return
        os.makedirs(self.folder, mode=0o700, exist_ok=True)
        os.chmod(self.folder, 0o700)
        data = os.path.join(self.daemon.state, "tor")
        os.makedirs(data, mode=0o700, exist_ok=True)
        os.chmod(data, 0o700)
        with contextlib.suppress(FileNotFoundError):
            os.unlink(self.socket)
        torrc = os.path.join(self.folder, "torrc")
        with open(torrc, "w", encoding="utf-8") as f:
            f.write(f"SocksPort unix:\"{self.socket}\"\n"
                    f"DataDirectory {data}\n"
                    "ClientOnly 1\nAvoidDiskWrites 1\nSafeLogging 1\n"
                    "Log notice stdout\n")
        self.state, self.progress, self.error = "starting", 0, ""
        self.lines.clear()
        self._ready = asyncio.get_running_loop().create_future()
        self.daemon.changed()
        try:
            self.proc = await asyncio.create_subprocess_exec(
                tor, "-f", torrc, stdin=asyncio.subprocess.DEVNULL,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT,
                start_new_session=True)
        except OSError as e:
            self._fail(f"tor did not start: {e}")
            return
        asyncio.get_running_loop().create_task(self._watch(self.proc))

    async def _watch(self, proc):
        async for raw in proc.stdout:
            line = raw.decode("utf-8", "replace").rstrip()
            self.lines.append(line)
            match = re.search(r"Bootstrapped (\d+)%", line)
            if match:
                self.progress = int(match.group(1))
                if self.progress >= 100:
                    self.state = "up"
                self.daemon.changed()
            if "Opening Socks listener" in line or "Opened Socks listener" in line:
                self._set_ready()
        code = await proc.wait()
        if proc is not self.proc:
            return
        self.proc = None
        if self.state != "stopped":
            last = [x for x in self.lines if "[err]" in x or "[warn]" in x]
            self._fail(f"tor stopped ({code}): " + (last[-1] if last else (self.lines[-1] if self.lines else "")))

    def _set_ready(self):
        if self._ready is not None and not self._ready.done():
            self._ready.set_result(True)

    def _fail(self, reason):
        self.state, self.error = "failed", reason
        self.failed_at = time.monotonic()
        _refuse(self._ready, reason)
        log(f"tor: {reason}")
        self.daemon.changed()

    async def ensure(self):
        if self.state == "failed" and time.monotonic() - self.failed_at < RETRY_AFTER:
            raise RouteError(f"Tor failed: {self.error}")
        if self.state in ("stopped", "failed"):
            await self.start()
        if self._ready is None:
            raise RouteError(self.error or "tor is not running")
        await asyncio.wait_for(asyncio.shield(self._ready), 60)
        for _ in range(50):
            if os.path.exists(self.socket):
                return
            await asyncio.sleep(0.1)
        raise RouteError("tor's SOCKS socket did not appear")

    async def connect(self, host, port, isolation):
        if system_tor():
            # The machine's Tor carries everything now: its SOCKS port, with the
            # same isolation by login; a tor of our own would be refused inside it.
            if self.proc is not None:
                self.stop()
            self.last_used = time.monotonic()
            reader, writer = await asyncio.open_connection(*SYSTEM_TOR_SOCKS)
        else:
            await self.ensure()
            self.last_used = time.monotonic()
            reader, writer = await asyncio.open_unix_connection(self.socket)
        try:
            await asyncio.wait_for(self._socks(reader, writer, host, port, isolation),
                                   self.daemon.config.get("torTimeout", 120))
        except BaseException:
            close(writer)
            raise
        return reader, writer

    @staticmethod
    async def _socks(reader, writer, host, port, isolation):
        # SOCKS5 with a user name and password: Tor keeps each name's streams
        # on circuits of their own (IsolateSOCKSAuth), and checks nothing.
        user = isolation.encode()[:255]
        writer.write(b"\x05\x01\x02")
        answer = await reader.readexactly(2)
        if answer != b"\x05\x02":
            raise RouteError("tor refused the SOCKS greeting")
        writer.write(b"\x01" + bytes([len(user)]) + user + b"\x01x")
        if (await reader.readexactly(2))[1] != 0:
            raise RouteError("tor refused the SOCKS login")
        name = host.encode("idna") if not _is_ip(host) else host.encode()
        if len(name) > 255:
            raise RouteError("the address is too long")
        writer.write(b"\x05\x01\x00\x03" + bytes([len(name)]) + name + struct.pack(">H", port))
        head = await reader.readexactly(4)
        if head[1] != 0:
            raise RouteError(SOCKS_ERRORS.get(head[1], f"Tor said no ({head[1]})"))
        kind = head[3]
        size = 4 if kind == 1 else 16 if kind == 4 else (await reader.readexactly(1))[0]
        await reader.readexactly(size + 2)

    def stop(self):
        self.state = "stopped"
        self.progress = 0
        _refuse(self._ready, "Tor was stopped")
        self._ready = None
        _kill(self.proc)
        self.proc = None
        self.daemon.changed()


def _refuse(future, reason):
    """Fail a "ready" future: whoever waits on it gets the reason."""
    if future is not None and not future.done():
        future.set_exception(RouteError(reason))
        future.exception()   # retrieved: no "never retrieved" warning


def _alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def _is_ip(host):
    try:
        ipaddress.ip_address(host)
    except ValueError:
        return False
    return True


def _kill(proc):
    if proc is None or proc.returncode is not None:
        return
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        return

    async def later():
        try:
            await asyncio.wait_for(proc.wait(), 8)
        except asyncio.TimeoutError:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(proc.pid, signal.SIGKILL)
    asyncio.get_running_loop().create_task(later())


# --- VPN tunnels -------------------------------------------------------------------

class Tunnel:

    """One VPN: openvpn and matrix-qute-vpn in a namespace pasta made."""

    def __init__(self, daemon, name):
        self.daemon = daemon
        self.name = name
        self.state = "stopped"     # stopped, starting, up, failed
        self.error = ""
        self.failed_at = 0.0
        self.proc = None
        self.socket = None
        self.sessions = 0
        self.last_used = 0.0
        self.lines = collections.deque(maxlen=30)
        self._ready = None

    def info(self):
        return {"state": self.state, "error": self.error,
                "log": list(self.lines)[-8:]}

    def path(self):
        return os.path.join(self.daemon.config["ovpnFolder"], self.name + ".ovpn")

    async def start(self):
        if self.state in ("starting", "up"):
            return
        self._ready = asyncio.get_running_loop().create_future()
        self.state, self.error = "starting", ""
        self.lines.clear()
        self.daemon.changed()
        config = self.daemon.config
        if not os.path.isfile(self.path()):
            self._fail(f"there is no {self.name}.ovpn in {config['ovpnFolder']}")
            return
        args = ([config["pasta"]] + list(config.get("pastaArgs") or [])
                + ["--", config["netns"], "--name", self.name, "--config", self.path(),
                   "--run", self.daemon.run, "--openvpn", config["openvpn"],
                   "--dns", ",".join(config.get("fallbackDns") or [])])
        try:
            self.proc = await asyncio.create_subprocess_exec(
                *args, stdin=asyncio.subprocess.DEVNULL,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT,
                start_new_session=True)
        except OSError as e:
            self._fail(f"pasta did not start: {e}")
            return
        log(f"vpn {self.name}: starting")
        asyncio.get_running_loop().create_task(self._watch(self.proc))

    async def _watch(self, proc):
        async for raw in proc.stdout:
            line = raw.decode("utf-8", "replace").rstrip()
            if not line.startswith("@ "):
                self.lines.append(line)
                continue
            try:
                event = json.loads(line[2:])
            except ValueError:
                continue
            what = event.get("event")
            if what == "up":
                self.socket = event.get("socket")
                self.state, self.error = "up", ""
                log(f"vpn {self.name}: up ({event.get('dev')}, {event.get('local')})")
                if self._ready is not None and not self._ready.done():
                    self._ready.set_result(True)
                self.daemon.changed()
            elif what == "down":
                # openvpn restarts the tunnel (a lost server): wait for it again.
                if self.state == "up":
                    self.state = "starting"
                    self._ready = asyncio.get_running_loop().create_future()
                    log(f"vpn {self.name}: down, openvpn connects again")
                    self.daemon.drop_sessions(lambda s: s.tunnel is self)
                    self.daemon.changed()
            elif what == "failed":
                self.error = event.get("reason") or self.error
            elif what == "log":
                self.lines.append(event.get("line", ""))
        code = await proc.wait()
        if proc is not self.proc:
            return
        self.proc = None
        self.socket = None
        if self.state != "stopped":
            reason = self.error or _last_error(self.lines) or f"it stopped ({code})"
            self._fail(reason)
        self.daemon.drop_sessions(lambda s: s.tunnel is self)

    def _fail(self, reason):
        self.state, self.error = "failed", reason
        self.failed_at = time.monotonic()
        _refuse(self._ready, reason)
        log(f"vpn {self.name}: {reason}")
        self.daemon.changed()

    async def ensure(self):
        if self.state == "failed" and time.monotonic() - self.failed_at < RETRY_AFTER:
            raise RouteError(f"the VPN {self.name} failed: {self.error}")
        if self.state in ("stopped", "failed"):
            await self.start()
        if self._ready is None:
            raise RouteError(f"the VPN {self.name} is not running")
        await asyncio.wait_for(asyncio.shield(self._ready),
                               self.daemon.config.get("vpnTimeout", 60))

    async def connect(self, host, port):
        await self.ensure()
        self.last_used = time.monotonic()
        sock = await _ask_socket(self.socket, host, port, 40)
        return await asyncio.open_connection(sock=sock)

    def stop(self):
        self.state = "stopped"
        _refuse(self._ready, f"the VPN {self.name} was stopped")
        self._ready = None
        _kill(self.proc)
        self.proc = None
        self.socket = None
        log(f"vpn {self.name}: stopped")
        self.daemon.changed()


def _last_error(lines):
    """The line of openvpn's output that says best why it stopped."""
    keys = ("AUTH_FAILED", "Options error", "Cannot resolve", "TLS Error",
            "Cannot open", "ERROR", "Exiting due to fatal error", "error")
    for key in keys:
        for line in reversed(lines):
            if key in line:
                return line.strip()
    return ""


async def _ask_socket(path, host, port, timeout):
    """A connected socket from matrix-qute-vpn: it connects inside the VPN's
    namespace and hands the socket over (SCM_RIGHTS)."""
    if not path:
        raise RouteError("the VPN has no socket")
    loop = asyncio.get_running_loop()
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.setblocking(False)
    try:
        await asyncio.wait_for(loop.sock_connect(s, path), 5)
        await loop.sock_sendall(s, f"C {host} {port}\n".encode())
        readable = loop.create_future()
        loop.add_reader(s.fileno(), lambda: readable.done() or readable.set_result(None))
        try:
            await asyncio.wait_for(readable, timeout)
        finally:
            loop.remove_reader(s.fileno())
        message, fds, _flags, _addr = socket.recv_fds(s, 4096, 1)
    finally:
        s.close()
    text = message.decode("utf-8", "replace").strip()
    if text == "OK" and fds:
        for extra in fds[1:]:
            os.close(extra)
        sock = socket.socket(fileno=fds[0])
        sock.setblocking(False)
        return sock
    for fd in fds:
        os.close(fd)
    raise RouteError(text[4:] if text.startswith("ERR ") else (text or "the VPN closed"))


# --- the proxy -------------------------------------------------------------------------

class Session:

    """One connection from qutebrowser, for closing it when its way changes."""

    def __init__(self, login, way, writer):
        self.login = login
        self.way = way
        self.writer = writer
        self.upstream = None
        self.tunnel = None
        self.tor = False

    def kill(self):
        for writer in (self.writer, self.upstream):
            if writer is not None:
                with contextlib.suppress(Exception):
                    writer.transport.abort()


class Daemon:

    def __init__(self, config):
        self.config = config
        self.run = runtime_dir(config)
        self.state = state_dir(config)
        for folder in (self.run, self.state):
            os.makedirs(folder, mode=0o700, exist_ok=True)
            os.chmod(folder, 0o700)
        self.sessions = set()
        self.tunnels = {}
        self.tor = Tor(self)
        self.hosts = Hosts(config.get("hostsFile"))
        self.hosts.reload()
        self.all = ("direct",)
        self.wanted = set()
        self.writer = None      # the pid of the qutebrowser that wrote state.json
        self._state_mtime = None
        self._secret = (None, None)
        self._status_due = False

    # --- what the plugin says ------------------------------------------------------

    def secret(self):
        path = os.path.join(self.run, "secret")
        try:
            mtime = os.stat(path).st_mtime_ns
        except OSError:
            return None
        if self._secret[0] != mtime:
            with open(path, encoding="utf-8") as f:
                self._secret = (mtime, f.read().strip())
        return self._secret[1] or None

    def read_state(self, force=False):
        path = os.path.join(self.run, "state.json")
        try:
            mtime = os.stat(path).st_mtime_ns
        except OSError:
            mtime = None
        if mtime == self._state_mtime and not force:
            return
        self._state_mtime = mtime
        data = {}
        if mtime is not None:
            try:
                with open(path, encoding="utf-8") as f:
                    data = json.load(f)
            except (OSError, ValueError):
                data = {}
        old = self.all
        self.all = parse_way(data.get("all", "direct"))
        self.wanted = {w for w in data.get("wanted") or [] if isinstance(w, str)}
        self.writer = data.get("pid") if isinstance(data.get("pid"), int) else None
        if self.all != old:
            log(f"all of qutebrowser: {self.all}")
            # Nothing keeps going the old way: qutebrowser connects again.
            self.drop_sessions(lambda s: s.login[0] == "all" and s.way != self._way(s.login))
            self.changed()
        self._start_wanted()

    def _wanted_ways(self):
        """The ways to keep up: none once the qutebrowser that wants them is gone."""
        if self.writer is not None and not _alive(self.writer):
            return set()
        ways = {parse_way(w) for w in self.wanted}
        ways.add(self.all)
        return ways

    def _start_wanted(self):
        for way in self._wanted_ways():
            if way == ("tor",) and self.tor.state in ("stopped",):
                asyncio.get_running_loop().create_task(self.tor.start())
            elif way[0] == "vpn":
                tunnel = self.tunnel(way[1])
                if tunnel.state == "stopped":
                    asyncio.get_running_loop().create_task(tunnel.start())

    def tunnel(self, name):
        if name not in self.tunnels:
            self.tunnels[name] = Tunnel(self, name)
        return self.tunnels[name]

    def changed(self):
        """Write status.json soon (once for many changes)."""
        if not self._status_due:
            self._status_due = True
            asyncio.get_running_loop().call_later(0.1, self._write_status)

    def _write_status(self):
        self._status_due = False
        data = {"pid": os.getpid(), "updated": time.time(),
                "all": f"vpn:{self.all[1]}" if self.all[0] == "vpn" else self.all[0],
                "tor": self.tor.info(),
                "dns": {"entries": len(self.hosts.entries)},
                "vpn": {name: t.info() for name, t in self.tunnels.items()}}
        try:
            write_json(os.path.join(self.run, "status.json"), data)
        except OSError as e:
            log(f"could not write status.json: {e}")

    def drop_sessions(self, which):
        for session in [s for s in self.sessions if which(s)]:
            session.kill()

    def check_hosts(self):
        """The hosts file changed: the connections with custom DNS are closed (qutebrowser
        connects again, to the new addresses)."""
        if self.hosts.reload():
            log(f"custom DNS: {len(self.hosts.entries)} entries")
            self.drop_sessions(lambda s: s.way == ("dns",))
            self.changed()

    async def keeper(self):
        """Every few seconds: stop the VPNs and Tor nobody wants or uses."""
        while True:
            await asyncio.sleep(5)
            self.read_state()
            self.check_hosts()
            ways = self._wanted_ways()
            now = time.monotonic()
            for name, tunnel in list(self.tunnels.items()):
                if ("vpn", name) in ways or tunnel.sessions:
                    continue
                if tunnel.state in ("starting", "up") and now - tunnel.last_used > IDLE_STOP:
                    tunnel.stop()
                if tunnel.state in ("stopped", "failed") and now - tunnel.last_used > IDLE_STOP:
                    del self.tunnels[name]
                    self.changed()
            if (("tor",) not in ways and not self.tor.sessions
                    and self.tor.state in ("starting", "up")
                    and now - self.tor.last_used > IDLE_STOP):
                self.tor.stop()

    # --- a connection ---------------------------------------------------------------

    def check_login(self, headers):
        value = headers.get("proxy-authorization", "")
        scheme, _, token = value.partition(" ")
        if scheme.lower() != "basic":
            return None
        try:
            user, _, password = base64.b64decode(token.strip()).decode("utf-8").partition(":")
        except (binascii.Error, UnicodeDecodeError):
            return None
        secret = self.secret()
        if not secret or not hmac.compare_digest(password.encode(), secret.encode()):
            return None
        return parse_login(user)

    def _way(self, login):
        kind, arg = login
        if kind == "all":
            if self.all == ("tor",):
                return ("tor", "all-" + arg)
            return self.all
        if kind == "tor":
            return ("tor", "tab-" + arg)
        if kind == "dns":
            return ("dns",)
        return ("vpn", arg)

    async def open_upstream(self, session, host, port):
        way = session.way
        if way[0] != "tor" and host.lower().rstrip(".").endswith(".onion"):
            raise RouteError(".onion addresses open only through Tor")
        if way[0] == "direct":
            return await asyncio.wait_for(
                asyncio.open_connection(host, port, happy_eyeballs_delay=0.25),
                CONNECT_TIMEOUT)
        if way[0] == "dns":
            address = self.hosts.lookup(host)
            if address is None:
                return await asyncio.wait_for(
                    asyncio.open_connection(host, port, happy_eyeballs_delay=0.25),
                    CONNECT_TIMEOUT)
            try:
                return await asyncio.wait_for(asyncio.open_connection(address, port), CONNECT_TIMEOUT)
            except OSError as e:
                raise RouteError(f"{address} (its custom DNS entry): {e.strerror or e}") from None
        if way[0] == "tor":
            session.tor = True
            self.tor.sessions += 1
            return await self.tor.connect(host, port, way[1])
        tunnel = self.tunnel(way[1])
        session.tunnel = tunnel
        tunnel.sessions += 1
        return await tunnel.connect(host, port)

    async def handle(self, reader, writer):
        session = None
        try:
            try:
                head = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 60)
            except (asyncio.IncompleteReadError, asyncio.LimitOverrunError,
                    asyncio.TimeoutError, ConnectionError):
                return
            method, target, version, headers, lines = parse_head(head)
            if method is None:
                await answer(writer, 400, "Bad Request")
                return
            self.read_state()
            self.check_hosts()
            login = self.check_login(headers)
            if login is None:
                await answer(writer, 407, "Proxy Authentication Required",
                             [("Proxy-Authenticate", 'Basic realm="matrix-qute-route"')])
                return
            session = Session(login, self._way(login), writer)
            self.sessions.add(session)
            if method == "CONNECT":
                await self.tunnel_to(session, reader, writer, target)
            elif target.lower().startswith("http://"):
                await self.forward(session, reader, writer, method, target, version, lines)
            else:
                await answer(writer, 400, "Bad Request", body="Only proxy requests here.")
        except Exception as e:  # noqa: BLE001 - one connection, never the proxy
            log(f"connection failed: {type(e).__name__}: {e}")
        finally:
            if session is not None:
                self.sessions.discard(session)
                if session.tunnel is not None:
                    session.tunnel.sessions -= 1
                    session.tunnel.last_used = time.monotonic()
                if session.tor:
                    self.tor.sessions -= 1
                    self.tor.last_used = time.monotonic()
                close(session.upstream)
            close(writer)

    async def _upstream(self, session, writer, host, port, html):
        try:
            up = await self.open_upstream(session, host, port)
        except Exception as e:  # noqa: BLE001 - told to qutebrowser as a 502
            reason = str(e) or type(e).__name__
            if isinstance(e, asyncio.TimeoutError):
                reason = "timed out"
            log(f"{_way_text(session.way)}: {host}:{port}: {reason}")
            body = None
            if html:
                body = (f"<title>Not reachable</title><h3>{_html(host)} could not be reached "
                        f"{_html(_way_text(session.way, True))}</h3><p>{_html(reason)}</p>")
            await answer(writer, 502, "Bad Gateway", body=body)
            return None
        session.upstream = up[1]
        return up

    async def tunnel_to(self, session, reader, writer, target):
        host, port = split_host_port(target, 443)
        if host is None:
            await answer(writer, 400, "Bad Request")
            return
        up = await self._upstream(session, writer, host, port, False)
        if up is None:
            return
        writer.write(b"HTTP/1.1 200 Connection established\r\n\r\n")
        await writer.drain()
        await splice((reader, writer), up)

    async def forward(self, session, reader, writer, method, target, version, lines):
        parts = urllib.parse.urlsplit(target)
        host = parts.hostname
        try:
            port = parts.port or 80
        except ValueError:
            host = None
        if not host:
            await answer(writer, 400, "Bad Request")
            return
        up = await self._upstream(session, writer, host, port, True)
        if up is None:
            return
        path = parts.path or "/"
        if parts.query:
            path += "?" + parts.query
        out = [f"{method} {path} {version}"] + without_hop(lines) + ["Connection: close"]
        up[1].write(("\r\n".join(out) + "\r\n\r\n").encode("latin-1"))
        body = asyncio.get_running_loop().create_task(copy(reader, up[1]))
        try:
            head = await up[0].readuntil(b"\r\n\r\n")
        except (asyncio.IncompleteReadError, asyncio.LimitOverrunError, ConnectionError):
            body.cancel()
            await answer(writer, 502, "Bad Gateway", body="<p>The site sent no answer.</p>")
            return
        status, *rest = head.decode("latin-1").split("\r\n")
        answer_lines = [status] + without_hop([x for x in rest if x])
        answer_lines += ["Connection: close", "Proxy-Connection: close"]
        writer.write(("\r\n".join(answer_lines) + "\r\n\r\n").encode("latin-1"))
        await copy(up[0], writer)
        body.cancel()


def _way_text(way, sentence=False):
    if way[0] == "vpn":
        return f"through the VPN {way[1]}" if sentence else f"vpn {way[1]}"
    if way[0] == "tor":
        return "through Tor" if sentence else f"tor {way[1]}"
    if way[0] == "dns":
        return "with custom DNS" if sentence else "dns"
    return "directly" if sentence else "direct"


def _html(text):
    return (str(text).replace("&", "&amp;").replace("<", "&lt;")
            .replace(">", "&gt;"))


def parse_head(head):
    """(method, target, version, {lower name: value}, header lines) of a request."""
    try:
        text = head.decode("latin-1")
    except UnicodeDecodeError:
        return None, None, None, {}, []
    lines = text.split("\r\n")
    first = lines[0].split(" ")
    if len(first) != 3 or not first[2].startswith("HTTP/"):
        return None, None, None, {}, []
    headers = {}
    kept = []
    for line in lines[1:]:
        if not line:
            continue
        name, sep, value = line.partition(":")
        if not sep or not name.strip() or name != name.strip():
            return None, None, None, {}, []
        headers[name.lower()] = value.strip()
        kept.append(line)
    return first[0].upper(), first[1], first[2], headers, kept


def without_hop(lines):
    """Header lines without the ones meant for one hop only."""
    named = set(HOP)
    for line in lines:
        name, _, value = line.partition(":")
        if name.strip().lower() == "connection":
            named |= {v.strip().lower() for v in value.split(",") if v.strip()}
    return [x for x in lines if x.partition(":")[0].strip().lower() not in named]


def split_host_port(text, default):
    """("host", port) from "host:port" or "[v6]:port"; (None, None) when broken."""
    match = re.fullmatch(r"\[([0-9A-Fa-f:.]+)\](?::(\d{1,5}))?|([^:\[\]\s]+)(?::(\d{1,5}))?", text)
    if not match:
        return None, None
    host = match.group(1) or match.group(3)
    port = int(match.group(2) or match.group(4) or default)
    if not 0 < port < 65536:
        return None, None
    return host, port


async def answer(writer, code, reason, extra=(), body=None):
    data = (body or "").encode("utf-8")
    lines = [f"HTTP/1.1 {code} {reason}"] + [f"{k}: {v}" for k, v in extra]
    if body is not None:
        lines.append("Content-Type: text/html; charset=utf-8")
    lines += [f"Content-Length: {len(data)}", "Connection: close", "Proxy-Connection: close"]
    with contextlib.suppress(Exception):
        writer.write(("\r\n".join(lines) + "\r\n\r\n").encode("latin-1") + data)
        await writer.drain()


def listening_socket(config):
    """systemd's socket (socket activation), or one of our own."""
    if os.environ.get("LISTEN_PID") == str(os.getpid()) and int(os.environ.get("LISTEN_FDS", "0")) >= 1:
        sock = socket.socket(fileno=3)
        sock.setblocking(False)
        return sock
    host, port = split_host_port(config.get("listen", "127.0.0.1:9909"), 9909)
    sock = socket.create_server((host, port), backlog=256)
    sock.setblocking(False)
    return sock


async def main(config_path):
    with open(config_path, encoding="utf-8") as f:
        config = json.load(f)
    daemon = Daemon(config)
    loop = asyncio.get_running_loop()
    daemon.read_state(force=True)
    try:
        Inotify(loop, daemon.run, lambda name: daemon.read_state() if name == "state.json" else None)
    except OSError as e:
        log(f"no inotify ({e}): state.json is read every few seconds")
    hosts = daemon.hosts.path
    if hosts and os.path.isdir(os.path.dirname(hosts)):
        try:
            Inotify(loop, os.path.dirname(hosts),
                    lambda name: daemon.check_hosts() if name == os.path.basename(hosts) else None)
        except OSError as e:
            log(f"no inotify for the hosts file ({e}): it is read every few seconds")
    server = await asyncio.start_server(daemon.handle, sock=listening_socket(config), limit=HEAD)
    daemon.changed()
    log(f"listening on {server.sockets[0].getsockname()}; runtime folder {daemon.run}")
    stop = loop.create_future()
    for sig in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(sig, lambda: stop.done() or stop.set_result(None))
    keeper = loop.create_task(daemon.keeper())
    await stop
    keeper.cancel()
    server.close()
    for tunnel in daemon.tunnels.values():
        tunnel.stop()
    daemon.tor.stop()
    daemon._write_status()
    await asyncio.sleep(0.5)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        print("usage: matrix-qute-route CONFIG.json", file=sys.stderr)
        sys.exit(2)
    asyncio.run(main(sys.argv[1]))
