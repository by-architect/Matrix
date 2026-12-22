"""VPN, Tor and custom DNS, for one tab or for all of qutebrowser.

Pure Python (no Qt, no qutebrowser), so it is tested on its own:
tests/qutebrowser-workspaces/test_route.py.

qutebrowser sends everything through matrix-qute-route, a proxy on this
machine (content.proxy; ../../routes/proxy.py, set up by ../../routes). Each
QtWebEngine profile logs in to it once, and the user name it logs in with
says its way out (qb.py answers the login for every page):
  all.<tag>    the way all of qutebrowser goes: direct, a VPN, Tor or custom
               DNS (:ws-route)
  vpn.<name>   a tab's own VPN, NAME.ovpn in the VPN folder (:ws-tab-route)
  tor.<tag>    a tab's own Tor, on circuits of its own
  dns.<tag>    a tab's own custom DNS: direct, but a name the hosts file has
               an entry for goes to its address (../../routes/hosts.py)
A tab with a way of its own runs in a temporary container that has it: the
login is the profile's, so the way is too, and the tabs opened from that tab
keep it. Routes keeps which temporary container has which way, the way of
all (saved in matrix-route.json in qutebrowser's data folder), and the files
it shares with the proxy in the runtime folder:
  secret       the login's password (0600, made here)
  state.json   the way of all and the ways the open tabs want (written here)
  status.json  how each VPN and Tor is doing (written by the proxy)

A way, as text: "direct", "tor", "dns", or "vpn:NAME".
"""

import json
import os
import secrets
import time
import urllib.parse

DIRECT = "direct"
TOR = "tor"
DNS = "dns"
VPN_PREFIX = "vpn:"
OFF_WORDS = ("", "off", "direct", "none", "no", "clear")


class RouteError(Exception):

    """A way that can't be used (the reason, in words)."""


def valid_name(name):
    """A VPN's name: a file name in the VPN folder, fit for a command line."""
    return (bool(name) and len(name) <= 200 and "/" not in name
            and not name.startswith(".")
            and not any(c in name for c in "\0\n\r;"))


def parse(text):
    """A way from what was typed: tor, dns, vpn:NAME (or vpn NAME), off/direct."""
    text = (text or "").strip()
    lower = text.lower()
    if lower in OFF_WORDS:
        return DIRECT
    if lower == "tor":
        return TOR
    if lower in ("dns", "hosts"):
        return DNS
    for prefix in ("vpn:", "vpn "):
        if lower.startswith(prefix):
            name = text[len(prefix):].strip()
            if not valid_name(name):
                raise RouteError(f"{name!r} can't be a VPN's name.")
            return VPN_PREFIX + name
    raise RouteError(f"No way {text!r}: say tor, vpn:NAME, dns or off.")


def kind(way):
    """direct, tor, dns or vpn."""
    if way == TOR:
        return TOR
    if way == DNS:
        return DNS
    if way and way.startswith(VPN_PREFIX):
        return "vpn"
    return DIRECT


def vpn_name(way):
    return way[len(VPN_PREFIX):] if kind(way) == "vpn" else None


def describe(way):
    """A way in words: "the VPN se-1", "Tor", "custom DNS", "direct"."""
    if kind(way) == "vpn":
        return f"the VPN {vpn_name(way)}"
    if way == TOR:
        return "Tor"
    if way == DNS:
        return "custom DNS"
    return "direct"


def short(way):
    """A way's label in a picker or tooltip: "VPN se-1", "Tor", "DNS", "direct"."""
    if kind(way) == "vpn":
        return f"VPN {vpn_name(way)}"
    return {TOR: "Tor", DNS: "Custom DNS"}.get(way, "direct")


def hides(way):
    """Whether a way hides where the tab is (a VPN, Tor): its pages get no
    WebRTC and no DNS prefetch, which would go around it. Custom DNS hides
    nothing."""
    return kind(way) in (TOR, "vpn")


def hosts_entries(path):
    """How many custom DNS entries the hosts file has (names), as proxy.py
    reads it: an address, then its names; # a comment."""
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            text = f.read()
    except OSError:
        return 0
    names = set()
    for line in text.splitlines():
        words = line.split("#", 1)[0].split()
        if len(words) >= 2 and any(c in words[0] for c in ".:"):
            names.update(w.lower().rstrip(".") for w in words[1:])
    return len(names)


def vpn_names(folder):
    """The VPNs there are: the .ovpn files in the folder, by name."""
    try:
        entries = sorted(os.listdir(folder), key=str.lower)
    except OSError:
        return []
    names = []
    for entry in entries:
        if not entry.endswith(".ovpn"):
            continue
        name = entry[:-5]
        if valid_name(name) and os.path.isfile(os.path.join(folder, entry)):
            names.append(name)
    return names


def runtime_dir():
    given = os.environ.get("MATRIX_ROUTE_DIR")
    if given:
        return given
    base = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    return os.path.join(base, "matrix-qute-route")


def _write_json(path, data, mode=0o600):
    tmp = f"{path}.{os.getpid()}.tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=1, sort_keys=True)
    os.replace(tmp, path)


class Routes:

    """The ways of one qutebrowser: of all of it, and of the temporary
    containers that have one of their own."""

    def __init__(self, options, data_dir):
        options = options or {}
        self.enabled = bool(options)
        self.port = int(options.get("port") or 9909)
        self.folder = os.path.expanduser(options.get("ovpn_folder")
                                         or "~/.local/share/qutebrowser/ovpn")
        self.hosts_file = os.path.expanduser(options.get("hosts_file")
                                             or os.path.join(data_dir, "matrix-hosts"))
        self.run = options.get("runtime_dir") or runtime_dir()
        self.saved = os.path.join(data_dir, "matrix-route.json")
        self.containers = {}      # temporary container (negative) -> way
        self.wanted = None        # the ways the open tabs want, last written
        self.nonce = secrets.token_hex(3)   # Tor tabs of this run: new circuits
        self._status = ({}, None)
        self._attempts = {}
        self.all = self._load_all() if self.enabled else DIRECT

    # --- the way of all ------------------------------------------------------------

    def _load_all(self):
        try:
            with open(self.saved, encoding="utf-8") as f:
                return parse(json.load(f).get("all", DIRECT))
        except (OSError, ValueError, AttributeError, RouteError):
            return DIRECT

    def set_all(self, way):
        self.all = way
        _write_json(self.saved, {"all": way})
        self.write_state(force=True)

    # --- the containers' ways --------------------------------------------------------

    def claim(self, container, way):
        """A temporary container has this way from now on (for the session)."""
        if container >= 0 or kind(way) == DIRECT:
            raise RouteError("Only a temporary container has a way of its own.")
        self.containers[container] = way

    def of(self, container):
        """A container's own way, or None."""
        return self.containers.get(container) if container and container < 0 else None

    def effective(self, container):
        return self.of(container) or self.all

    def reserved(self):
        """Temporary container numbers that keep their way (not given again)."""
        return {-c for c in self.containers}

    # --- what the proxy is told ------------------------------------------------------

    def check(self, way):
        """Raise when a way can't be used now (no such VPN)."""
        if not self.enabled:
            raise RouteError("VPN and Tor are off: programs.qutebrowser.routes.enable "
                             "(modules/home-manager/apps/qutebrowser/routes).")
        if kind(way) == "vpn":
            name = vpn_name(way)
            if name not in vpn_names(self.folder):
                raise RouteError(f"There is no {name}.ovpn in {self.folder}.")

    def _folder(self):
        os.makedirs(self.run, mode=0o700, exist_ok=True)
        os.chmod(self.run, 0o700)
        return self.run

    def secret(self):
        """The login's password: read, or made (once per boot: in the runtime folder)."""
        path = os.path.join(self._folder(), "secret")
        try:
            with open(path, encoding="utf-8") as f:
                value = f.read().strip()
            if value:
                return value
        except FileNotFoundError:
            pass
        value = secrets.token_urlsafe(24)
        tmp = f"{path}.{os.getpid()}.tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(value + "\n")
        try:
            os.link(tmp, path)        # the first one made wins
        except FileExistsError:
            os.unlink(tmp)
            return self.secret()
        os.unlink(tmp)
        return value

    def write_state(self, wanted=None, force=False):
        """Tell the proxy the way of all and the ways the open tabs want."""
        if not self.enabled:
            return
        if wanted is not None:
            wanted = sorted(set(wanted) - {DIRECT})
            if wanted == self.wanted and not force:
                return
            self.wanted = wanted
        data = {"all": self.all, "wanted": self.wanted or [], "pid": os.getpid()}
        _write_json(os.path.join(self._folder(), "state.json"), data)

    def user(self, container, private=False):
        """The proxy login's user name for a profile (see the module's doc)."""
        way = self.of(container)
        if way == TOR:
            return f"tor.{self.nonce}-{-container}"
        if way == DNS:
            return f"dns.c{container}"
        if way:
            return "vpn." + urllib.parse.quote(vpn_name(way), safe="")
        tag = f"c{container}" if container else ("private" if private else "default")
        return f"all.{tag}"

    def login(self, key, container, private=False):
        """(user, password) for a profile's login, or False when the proxy
        refused it again and again (a broken setup: no endless asking)."""
        now = time.monotonic()
        times = [t for t in self._attempts.get(key, []) if now - t < 30] + [now]
        self._attempts[key] = times
        if len(times) > 6:
            return False
        return self.user(container, private), self.secret()

    # --- what the proxy says ---------------------------------------------------------

    def status(self):
        path = os.path.join(self.run, "status.json")
        try:
            mtime = os.stat(path).st_mtime_ns
        except OSError:
            return {}
        if mtime != self._status[1]:
            try:
                with open(path, encoding="utf-8") as f:
                    data = json.load(f)
            except (OSError, ValueError):
                data = {}
            self._status = (data if isinstance(data, dict) else {}, mtime)
        return self._status[0]

    def state(self, way):
        """How a way is doing: (state, error, progress); state is up,
        starting, failed or stopped (not started yet: a sleeping tab's)."""
        if kind(way) in (DIRECT, DNS):
            return "up", "", None
        status = self.status()
        if way == TOR:
            info = status.get("tor") or {}
        else:
            info = (status.get("vpn") or {}).get(vpn_name(way)) or {}
        if not isinstance(info, dict):
            info = {}
        return (info.get("state") or "stopped", info.get("error") or "",
                info.get("progress"))
