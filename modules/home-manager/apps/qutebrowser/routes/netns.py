"""matrix-qute-vpn: one VPN for matrix-qute-route (proxy.py), inside a network
namespace of its own.

matrix-qute-route starts it under pasta, which makes a user and network
namespace for it (no root) and lets it reach the internet:
    pasta ... -- matrix-qute-vpn --name NAME --config NAME.ovpn --run DIR
                 --openvpn PATH --dns 1.1.1.1,9.9.9.9
How it works:
  1. Copies the .ovpn without what can't work here (user/group, scripts, the
     management socket, Windows-only options); the user and password come
     from NAME.auth beside it (the user on the first line, the password on
     the second), a private key's password from NAME.pass.
  2. Runs openvpn on the copy. openvpn's route-up and down run this again
     (--hook) to say the tunnel is up (its device, address and DNS servers)
     or down.
  3. While it is up, answers on DIR/vpn-<id>/socket: "C host port" connects
     there through the tunnel and hands the connected socket back
     (SCM_RIGHTS). Every socket is bound to the tunnel's device: when the
     tunnel is down nothing connects, nothing goes another way. Names are
     looked up at the VPN's DNS servers (or --dns), through the tunnel too.
  4. Tells matrix-qute-route how it goes on stdout, as lines "@ {json}":
     up, down, failed (with the reason) and log (openvpn's lines).
"""

import argparse
import asyncio
import hashlib
import ipaddress
import json
import os
import re
import signal
import socket
import sys
import time

# What a .ovpn may say that can't work in the namespace (or on Linux), and is
# left out: dropping privileges (only root is mapped here), scripts and
# plugins (this program is the script), the log. So are the management
# socket's options (every management-*).
DROP = {
    "user", "group", "chroot", "daemon", "log", "log-append", "syslog", "status",
    "writepid", "script-security", "up", "down", "route-up", "route-pre-down",
    "ipchange", "tls-verify", "learn-address", "client-connect",
    "client-disconnect", "auth-user-pass-verify", "plugin", "block-outside-dns",
    "register-dns", "route-method", "ip-win32", "dhcp-renew", "dhcp-release",
    "dev-node", "iproute", "cd", "mlock", "up-delay", "up-restart", "down-pre",
    "service", "win-sys", "allow-nonadmin", "route-noexec", "ifconfig-noexec",
    "disable-dco", "enable-dco", "machine-readable-output",
}

FAILURES = (
    ("AUTH_FAILED", "the VPN refused the user name or password (AUTH_FAILED): check {name}.auth"),
    ("could not read Auth username", "it asks for a user name and password: write them in {name}.auth beside it (the user on the first line, the password on the second)"),
    ("Options error", None),
    ("Cannot resolve host address", "the VPN's server name could not be looked up (no internet?)"),
    ("TLS key negotiation failed", "the VPN's server did not answer (TLS handshake failed)"),
    ("Cannot load", None),
    ("Cannot open", None),
    ("Exiting due to fatal error", None),
)


def emit(event, **data):
    print("@ " + json.dumps(dict(data, event=event)), flush=True)


def quote(value):
    if re.fullmatch(r"[A-Za-z0-9_./+=:@-]+", value):
        return value
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def clean_config(text, folder, name):
    """The .ovpn without what can't work here: (text, what it still lacks)."""
    auth = os.path.join(folder, name + ".auth")
    secret = os.path.join(folder, name + ".pass")
    out = []
    lacks = []
    block = None
    for raw in text.splitlines():
        line = raw.strip()
        if block is not None:
            out.append(raw)
            if line.lower() == f"</{block}>":
                block = None
            continue
        opening = re.fullmatch(r"<([A-Za-z0-9-]+)>", line)
        if opening:
            block = opening.group(1).lower()
            out.append(raw)
            continue
        if not line or line[0] in "#;":
            out.append(raw)
            continue
        words = line.split()
        key = words[0].lower().lstrip("-")
        if key in DROP or key.startswith("management"):
            out.append("# (left out by matrix-qute-vpn) " + raw)
        elif key == "auth-user-pass" and os.path.isfile(auth):
            out.append("auth-user-pass " + quote(auth))
        elif key == "askpass" and os.path.isfile(secret):
            out.append("askpass " + quote(secret))
        elif key == "dev" and len(words) > 1 and words[1].lower().startswith("tap"):
            raise ValueError("a tap VPN (dev tap) is not supported, only dev tun")
        else:
            if key == "auth-user-pass" and len(words) == 1:
                lacks.append("auth")
            if key == "askpass" and len(words) == 1:
                lacks.append("pass")
            out.append(raw)
    return "\n".join(out) + "\n", lacks


# --- openvpn's hooks ---------------------------------------------------------------

def hook(what, path):
    """route-up / down, run by openvpn: say the tunnel's device, address and DNS."""
    if what == "down":
        try:
            os.unlink(path)
        except FileNotFoundError:
            pass
        return 0
    dns = []
    for key in sorted((k for k in os.environ if k.startswith("foreign_option_")),
                      key=lambda k: int(k.rsplit("_", 1)[1]) if k.rsplit("_", 1)[1].isdigit() else 0):
        words = os.environ[key].split()
        if len(words) == 3 and words[0] == "dhcp-option" and words[1] in ("DNS", "DNS6"):
            dns.append(words[2])
    data = {"dev": os.environ.get("dev", ""),
            "local": os.environ.get("ifconfig_local", ""),
            "local6": os.environ.get("ifconfig_ipv6_local", ""),
            "dns": dns, "at": time.time()}
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f)
    os.replace(tmp, path)
    return 0


# --- names and connections through the tunnel ----------------------------------------

class Tunnel:

    def __init__(self, fallback_dns):
        self.dev = ""
        self.local = ""
        self.local6 = ""
        self.dns = []
        self.fallback = fallback_dns
        self.cache = {}

    def set(self, data):
        self.dev = data.get("dev") or ""
        self.local = data.get("local") or ""
        self.local6 = data.get("local6") or ""
        self.dns = [d for d in data.get("dns") or [] if _ip(d)]
        self.cache.clear()

    def bound(self, family, kind):
        """A socket that can only use the tunnel (its device, its address)."""
        if not self.dev:
            raise OSError("the tunnel is down")
        source = self.local if family == socket.AF_INET else self.local6
        if not source:
            raise OSError("the tunnel has no IPv6" if family == socket.AF_INET6
                          else "the tunnel has no address")
        s = socket.socket(family, kind)
        try:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, self.dev.encode())
            s.bind((source, 0))
        except OSError:
            s.close()
            raise
        s.setblocking(False)
        return s

    def _query(self, name, rdtype):
        import dns.flags
        import dns.message
        import dns.query
        import dns.rcode
        import dns.rdatatype
        query = dns.message.make_query(name, rdtype)
        servers = self.dns or self.fallback
        last = None
        for server in servers:
            family = socket.AF_INET6 if ":" in server else socket.AF_INET
            try:
                s = self.bound(family, socket.SOCK_DGRAM)
                try:
                    reply = dns.query.udp(query, server, timeout=4, sock=s)
                finally:
                    s.close()
                if reply.flags & dns.flags.TC:
                    t = self.bound(family, socket.SOCK_STREAM)
                    try:
                        t.setblocking(True)
                        t.settimeout(4)
                        t.connect((server, 53))
                        t.setblocking(False)
                        reply = dns.query.tcp(query, server, timeout=4, sock=t)
                    finally:
                        t.close()
            except Exception as e:  # noqa: BLE001 - the next server, then the error
                last = e
                continue
            if reply.rcode() == dns.rcode.NXDOMAIN:
                return []
            if reply.rcode() != dns.rcode.NOERROR:
                last = OSError(f"{server} said {dns.rcode.to_text(reply.rcode())}")
                continue
            wanted = dns.rdatatype.from_text(rdtype)
            return [r.address for rrset in reply.answer if rrset.rdtype == wanted
                    for r in rrset]
        raise OSError(f"the name could not be looked up through the VPN ({last})")

    def resolve(self, host):
        """[(family, address)] for a name, looked up through the tunnel."""
        literal = _ip(host)
        if literal is not None:
            return [(socket.AF_INET6 if literal.version == 6 else socket.AF_INET, host)]
        key = host.lower().rstrip(".")
        hit = self.cache.get(key)
        if hit and hit[0] > time.monotonic():
            return hit[1]
        found = [(socket.AF_INET, a) for a in self._query(key, "A")]
        if self.local6:
            try:
                found += [(socket.AF_INET6, a) for a in self._query(key, "AAAA")]
            except OSError:
                pass
        if not found:
            raise OSError(f"{host} was not found (DNS through the VPN)")
        self.cache[key] = (time.monotonic() + 120, found)
        return found

    async def connect(self, host, port):
        loop = asyncio.get_running_loop()
        addresses = await asyncio.to_thread(self.resolve, host)
        last = None
        for family, address in addresses:
            if family == socket.AF_INET6 and not self.local6:
                continue
            try:
                s = self.bound(family, socket.SOCK_STREAM)
            except OSError as e:
                last = e
                continue
            try:
                await asyncio.wait_for(loop.sock_connect(s, (address, port)), 20)
            except (OSError, asyncio.TimeoutError) as e:
                s.close()
                last = e if isinstance(e, OSError) else OSError("timed out")
                continue
            return s
        raise last or OSError("no address to connect to")


def _ip(text):
    try:
        return ipaddress.ip_address(text)
    except ValueError:
        return None


async def serve(path, tunnel):
    """The socket matrix-qute-route asks for connections on."""
    loop = asyncio.get_running_loop()
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(path)
    os.chmod(path, 0o600)
    server.listen(128)
    server.setblocking(False)

    async def answer(client):
        try:
            data = b""
            while not data.endswith(b"\n") and len(data) < 1024:
                chunk = await asyncio.wait_for(loop.sock_recv(client, 1024), 10)
                if not chunk:
                    return
                data += chunk
            words = data.decode("utf-8", "replace").split()
            if len(words) != 3 or words[0] != "C" or not words[2].isdigit():
                await loop.sock_sendall(client, b"ERR bad request\n")
                return
            try:
                sock = await tunnel.connect(words[1], int(words[2]))
            except Exception as e:  # noqa: BLE001 - told to matrix-qute-route
                reason = str(e).replace("\n", " ") or type(e).__name__
                await loop.sock_sendall(client, f"ERR {reason}\n".encode())
                return
            try:
                client.setblocking(True)
                socket.send_fds(client, [b"OK\n"], [sock.fileno()])
            finally:
                sock.close()
        except (OSError, asyncio.TimeoutError):
            pass
        finally:
            client.close()

    while True:
        client, _ = await loop.sock_accept(server)
        client.setblocking(False)
        loop.create_task(answer(client))


# --- the VPN ------------------------------------------------------------------------

async def run(args):
    loop = asyncio.get_running_loop()
    ident = hashlib.sha256(args.name.encode()).hexdigest()[:12]
    folder = os.path.join(args.run, f"vpn-{ident}")
    os.makedirs(folder, mode=0o700, exist_ok=True)
    state_file = os.path.join(folder, "up.json")
    socket_path = os.path.join(folder, "socket")
    for stale in (state_file, socket_path):
        try:
            os.unlink(stale)
        except FileNotFoundError:
            pass

    # The folder the .ovpn is in, not where a link to it points (home-manager
    # links each file on its own): NAME.auth and the files it names are there.
    source = os.path.abspath(args.config)
    home = os.path.dirname(source)
    try:
        with open(source, encoding="utf-8", errors="replace") as f:
            text, lacks = clean_config(f.read(), home, args.name)
    except (OSError, ValueError) as e:
        emit("failed", reason=f"{args.name}.ovpn: {e}")
        return 1
    if "auth" in lacks:
        emit("failed", reason=f"{args.name}.ovpn asks for a user name and password: write them in "
                              f"{args.name}.auth beside it (the user on the first line, the password on the second)")
        return 1
    if "pass" in lacks:
        emit("failed", reason=f"{args.name}.ovpn's key has a password: write it in {args.name}.pass beside it")
        return 1
    config = os.path.join(folder, "config.ovpn")
    fd = os.open(config, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(text)

    me = f"{sys.executable} {os.path.abspath(sys.argv[0])}"
    command = [args.openvpn, "--cd", home, "--config", config,
               "--disable-dco", "--script-security", "2",
               "--route-up", f"{me} --hook up {state_file}",
               "--down", f"{me} --hook down {state_file}",
               "--redirect-gateway", "def1",
               "--pull-filter", "ignore", "block-outside-dns",
               "--pull-filter", "ignore", "register-dns",
               "--auth-nocache", "--verb", "3", "--suppress-timestamps",
               "--connect-retry-max", "3"]
    proc = await asyncio.create_subprocess_exec(
        *command, stdin=asyncio.subprocess.DEVNULL,
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)

    tunnel = Tunnel([d for d in args.dns.split(",") if _ip(d)])
    tasks = []

    async def read_output():
        async for raw in proc.stdout:
            line = raw.decode("utf-8", "replace").rstrip()
            emit("log", line=line)
            for key, reason in FAILURES:
                if key in line:
                    emit("failed", reason=(reason or line).format(name=args.name))
                    break

    async def watch_state():
        seen = None
        server = None
        while True:
            try:
                mtime = os.stat(state_file).st_mtime_ns
            except FileNotFoundError:
                mtime = None
            if mtime != seen:
                seen = mtime
                if mtime is None:
                    tunnel.set({})
                    emit("down")
                else:
                    try:
                        with open(state_file, encoding="utf-8") as f:
                            tunnel.set(json.load(f))
                    except (OSError, ValueError):
                        seen = None
                        await asyncio.sleep(0.1)
                        continue
                    if server is None:
                        server = loop.create_task(serve(socket_path, tunnel))
                        tasks.append(server)
                        await asyncio.sleep(0.05)
                    emit("up", socket=socket_path, dev=tunnel.dev, local=tunnel.local,
                         dns=tunnel.dns or tunnel.fallback)
            if os.getppid() == 1:
                proc.terminate()     # pasta is gone: so is the way out
            await asyncio.sleep(0.2)

    def stop():
        if proc.returncode is None:
            proc.terminate()

    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        loop.add_signal_handler(sig, stop)
    tasks += [loop.create_task(read_output()), loop.create_task(watch_state())]
    try:
        code = await asyncio.wait_for(proc.wait(), None)
    finally:
        for task in tasks:
            task.cancel()
    try:
        os.unlink(socket_path)
    except FileNotFoundError:
        pass
    emit("exit", code=code)
    return code or 0


def main():
    if len(sys.argv) >= 4 and sys.argv[1] == "--hook":
        # openvpn adds its own words after the command (device, MTU, address, …).
        return hook(sys.argv[2], sys.argv[3])
    parser = argparse.ArgumentParser(prog="matrix-qute-vpn")
    parser.add_argument("--name")
    parser.add_argument("--config")
    parser.add_argument("--run")
    parser.add_argument("--openvpn", default="openvpn")
    parser.add_argument("--dns", default="1.1.1.1,9.9.9.9")
    args = parser.parse_args()
    if not (args.name and args.config and args.run):
        parser.error("--name, --config and --run are needed")
    return asyncio.run(run(args))


if __name__ == "__main__":
    sys.exit(main())
