"""End-to-end test of VPN and Tor per tab (modules/home-manager/apps/qutebrowser/
routes) in a real, hidden qutebrowser, with a VPN of its own.

How it works:
  1. Makes a VPN to test with, on this machine and without root: a CA and
     certificates (openssl), an OpenVPN server in a network namespace of its
     own (pasta), and in that namespace, on the tunnel's address 10.66.0.1, a
     page and a DNS server that knows vpnonly.test. Nothing reaches them but
     what goes through the VPN.
  2. Starts the proxy (routes/proxy.py) on a runtime folder of its own, with
     test.ovpn in its VPN folder, and a web server on this machine's network
     address (pages on 127.0.0.1 never go through a proxy). The test's
     .ovpn carries what the cleaning must take out (user/group, an up script,
     block-outside-dns).
  3. Runs qutebrowser offscreen with the plugin, driven by :commands on a
     timer, dumping what it did into JSON files: a tab direct; the tab sent
     through the VPN (vpnonly.test opens in it); a new tab, direct; all of
     qutebrowser through the VPN and back; openvpn killed: the VPN tab's
     page fails, and the web server here never hears from that tab.
  4. Runs it again (the proxy started again too): the VPN tab comes back
     through the VPN.
  5. --tor: then a tab through Tor, at check.torproject.org (needs the
     internet; about a minute).
  5b. Custom DNS (also alone: --dns, which needs no VPN tools): a name only
     the hosts file knows (dnsonly.test) does not open in a tab that goes
     direct, opens in the tab sent through custom DNS and, with all of
     qutebrowser sent that way, in every tab; the sidebar marks it with
     the globe, and the page keeps its WebRTC.
  6. Checks the dumps, the web server's log and qutebrowser's log; prints
     each check, exits 1 when one failed (the work folder is kept then).

Run it outside Claude's sandbox (namespaces, /dev/net/tun, qutebrowser's IPC):
    python3 tests/qutebrowser-routes/e2e.py [--keep] [--tor | --dns]
It needs qutebrowser, openvpn, openssl, ip and pasta (passt), and dnspython
for python3 (both are looked for in the Nix store too); about a minute.
"""

import glob
import http.server
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
QUTE = os.path.abspath(os.path.join(HERE, "..", "..", "modules", "home-manager",
                                    "apps", "qutebrowser"))
PLUGIN = os.path.join(QUTE, "workspaces", "plugin")
ROUTES = os.path.join(QUTE, "routes")

REQUESTS = []


class Pages(http.server.BaseHTTPRequestHandler):

    def do_GET(self):  # noqa: N802 - the http.server name
        REQUESTS.append(self.path)
        name = self.path.strip("/").replace("/", "-") or "root"
        body = f"<title>{name}</title><body>{name}</body>".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


CONFIG = r'''
config.load_autoconfig(False)
import sys, os, json
sys.path.insert(0, {pkgdir!r})
import workspaces
workspaces.setup(c, config, width=240, routes={{"port": {port}, "ovpn_folder": {ovpn!r}}})
c.content.proxy = "http://127.0.0.1:{port}/"
c.url.default_page = "about:blank"
c.url.start_pages = ["about:blank"]
c.tabs.background = False

from qutebrowser.api import cmdutils
from qutebrowser.misc import objects as _objects
from workspaces import sidebar as _sb

def ws_test_dump(label: str, win_id: int) -> None:
    """Write how the tabs go out now (tests only)."""
    app = getattr(_objects, "_matrix_workspaces").hooks
    man = app.manager
    man.save_now(wait=True)
    man.host.bar.flush()
    tree = man.host.bar.tree
    out = {{"label": label, "all": app.routes.all, "tabs": []}}
    current = man.current_id()
    for tab in man.tb.widgets():
        tid = man.id_of(tab)
        rec = man.store.tabs.get(tid)
        page = tab._widget.page()
        item = tree.items.get(tid)
        out["tabs"].append({{
            "id": tid, "current": tid == current,
            "title": man.title(tid) if rec else None,
            "url": man.url(tid) if rec else None,
            "route": rec.route if rec else None,
            "container": app.profiles.container_of(page.profile()),
            "info": man.route_info(tid),
            "mark": list(item.data(0, _sb.ROUTE_ROLE) or []) if item is not None else None,
            "no_webrtc": bool(page.profile().scripts().find("matrix-route-no-webrtc"))}})
    with open(os.path.join({outdir!r}, label + ".json"), "w") as f:
        json.dump(out, f, indent=1, default=str)

def ws_test_text(label: str, win_id: int) -> None:
    """Write the current page's text (tests only)."""
    app = getattr(_objects, "_matrix_workspaces").hooks
    tab = app.manager.tb.widget.currentWidget()
    def done(text):
        with open(os.path.join({outdir!r}, label + ".txt"), "w") as f:
            f.write(text)
    tab.dump_async(done, plain=True)

def ws_test_shot(label: str, win_id: int) -> None:
    """A picture of the sidebar (tests only: to look at with --keep)."""
    app = getattr(_objects, "_matrix_workspaces").hooks
    app.manager.host.bar.flush()
    app.manager.host.bar.grab().save(os.path.join({outdir!r}, label + ".png"))

if "ws-test-dump" not in _objects.commands:
    cmdutils.register(name="ws-test-shot")(
        cmdutils.argument("win_id", value=cmdutils.Value.win_id)(ws_test_shot))
    cmdutils.register(name="ws-test-dump")(
        cmdutils.argument("win_id", value=cmdutils.Value.win_id)(ws_test_dump))
    cmdutils.register(name="ws-test-text")(
        cmdutils.argument("win_id", value=cmdutils.Value.win_id)(ws_test_text))
'''

SERVER = r'''#!/usr/bin/env bash
# Inside the test server's namespace: the OpenVPN server, then a page and DNS on its tunnel address.
set -u
"$OPENVPN" --dev tun --proto udp --port 1194 --server 10.66.0.0 255.255.255.0 --topology subnet \
  --ca "$WORK/pki/ca.crt" --cert "$WORK/pki/server.crt" --key "$WORK/pki/server.key" --dh none \
  --push "dhcp-option DNS 10.66.0.1" --keepalive 5 20 --verb 3 --suppress-timestamps --disable-dco \
  > "$WORK/server-openvpn.log" 2>&1 &
for _ in $(seq 1 100); do ip -br addr show tun0 2>/dev/null | grep -q 10.66.0.1 && break; sleep 0.1; done
python3 "$WORK/vpn_pages.py" 10.66.0.1 > "$WORK/server-pages.log" 2>&1 &
wait
'''

# The VPN's own page and DNS (vpnonly.test is 10.66.0.1; no other name exists).
VPN_PAGES = r'''
import socket, sys, threading
import dns.message, dns.rcode, dns.rrset
address = sys.argv[1]
body = b"<title>only-in-vpn</title>reached through the test VPN"

def web():
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind((address, 8080))
    s.listen(16)
    def serve(c):
        with c:
            data = b""
            while b"\r\n\r\n" not in data:
                chunk = c.recv(4096)
                if not chunk:
                    return
                data += chunk
            c.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\n"
                      b"Connection: close\r\n\r\n" % len(body) + body)
    while True:
        c, _ = s.accept()
        threading.Thread(target=serve, args=(c,), daemon=True).start()

def dns_server():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind((address, 53))
    while True:
        data, peer = s.recvfrom(4096)
        q = dns.message.from_wire(data)
        r = dns.message.make_response(q)
        name = q.question[0].name.to_text().lower()
        if name == "vpnonly.test." and q.question[0].rdtype == 1:
            r.answer.append(dns.rrset.from_text(name, 60, "IN", "A", address))
        elif name != "vpnonly.test.":
            r.set_rcode(dns.rcode.NXDOMAIN)
        s.sendto(r.to_wire(), peer)

threading.Thread(target=web, daemon=True).start()
dns_server()
'''


class Checks:

    def __init__(self):
        self.failed = 0
        self.passed = 0

    def __call__(self, ok, what, detail=""):
        if ok:
            self.passed += 1
            print(f"  ok    {what}")
        else:
            self.failed += 1
            print(f"  FAIL  {what}" + (f"\n        {detail}" if detail else ""))


def find(name, pattern):
    """A program on PATH, or the newest one in the Nix store."""
    found = shutil.which(name)
    if found:
        return found
    matches = sorted(glob.glob(pattern), key=os.path.getmtime)
    return matches[-1] if matches else None


def dnspython_path():
    """A site-packages with dnspython for this python, or "" when it imports already."""
    try:
        import dns  # noqa: F401
        return ""
    except ImportError:
        pass
    version = f"{sys.version_info.major}.{sys.version_info.minor}"
    matches = glob.glob(f"/nix/store/*-python{version}-dnspython-*/lib/python{version}/site-packages")
    return matches[0] if matches else None


def lan_address():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("192.0.2.1", 9))     # no packet is sent
        address = s.getsockname()[0]
    except OSError:
        return None
    finally:
        s.close()
    return None if address.startswith("127.") else address


def gateway():
    out = subprocess.run(["ip", "route", "show", "default"], capture_output=True, text=True).stdout
    words = out.split()
    return words[words.index("via") + 1] if "via" in words else None


def free_port(kind=socket.SOCK_STREAM):
    s = socket.socket(socket.AF_INET, kind)
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def make_pki(folder):
    os.makedirs(folder)

    def run(*args):
        subprocess.run(["openssl", *args], check=True, capture_output=True)
    run("req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes",
        "-keyout", f"{folder}/ca.key", "-out", f"{folder}/ca.crt", "-days", "2", "-subj", "/CN=test-ca")
    for who, usage in (("server", "serverAuth"), ("client", "clientAuth")):
        run("req", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes",
            "-keyout", f"{folder}/{who}.key", "-out", f"{folder}/{who}.csr", "-subj", f"/CN={who}")
        with open(f"{folder}/{who}.ext", "w") as f:
            f.write(f"basicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyAgreement\n"
                    f"extendedKeyUsage={usage}\n")
        run("x509", "-req", "-in", f"{folder}/{who}.csr", "-CA", f"{folder}/ca.crt",
            "-CAkey", f"{folder}/ca.key", "-CAcreateserial", "-out", f"{folder}/{who}.crt",
            "-days", "2", "-extfile", f"{folder}/{who}.ext")


def client_ovpn(pki, remote, port):
    def read(name):
        with open(os.path.join(pki, name)) as f:
            return f.read().strip()
    return "\n".join([
        "client", "dev tun", "proto udp", f"remote {remote} {port}", "nobind",
        "remote-cert-tls server",
        # What the cleaning takes out (it can't work in the namespace):
        "user nobody", "group nogroup", "up /etc/openvpn/update-resolv-conf",
        "script-security 2", "block-outside-dns",
        f"<ca>\n{read('ca.crt')}\n</ca>", f"<cert>\n{read('client.crt')}\n</cert>",
        f"<key>\n{read('client.key')}\n</key>", ""])


class Proxy:

    """routes/proxy.py, as systemd would run it (but listening itself)."""

    def __init__(self, work, config, env):
        self.work, self.config, self.env = work, config, env
        self.proc = None
        self.runs = 0

    def start(self):
        self.runs += 1
        log = open(os.path.join(self.work, f"proxy-{self.runs}.log"), "w")
        self.proc = subprocess.Popen([sys.executable, os.path.join(ROUTES, "proxy.py"), self.config],
                                     stdout=log, stderr=subprocess.STDOUT, env=self.env,
                                     start_new_session=True)
        port = json.load(open(self.config))["listen"].rsplit(":", 1)[1]
        for _ in range(50):
            try:
                socket.create_connection(("127.0.0.1", int(port)), 0.2).close()
                return
            except OSError:
                time.sleep(0.1)
        raise RuntimeError("the proxy did not start")

    def stop(self):
        if self.proc is not None and self.proc.poll() is None:
            self.proc.send_signal(signal.SIGTERM)
            try:
                self.proc.wait(10)
            except subprocess.TimeoutExpired:
                os.killpg(self.proc.pid, signal.SIGKILL)
        self.proc = None

    def log(self):
        text = ""
        for n in range(1, self.runs + 1):
            with open(os.path.join(self.work, f"proxy-{n}.log"), errors="replace") as f:
                text += f.read()
        return text


def run_qutebrowser(work, basedir, env, commands, label, seconds):
    args = ["qutebrowser", "--basedir", basedir, "--no-err-windows",
            "--config-py", os.path.join(work, "config.py"),
            "-s", "qt.chromium.sandboxing", "disable-all",
            "-s", "content.notifications.enabled", "false"]
    t = 0
    for delay, cmd in commands:
        t += delay
        args.append(f":later {t} {cmd}")
    args.append(f":later {t + 1500} quit")
    log = os.path.join(work, f"{label}.log")
    with open(log, "w") as f:
        proc = subprocess.run(args, stdout=f, stderr=subprocess.STDOUT, env=env,
                              timeout=seconds, check=False)
    return proc.returncode, log


def load(outdir, label, ext="json"):
    try:
        with open(os.path.join(outdir, f"{label}.{ext}")) as f:
            return json.load(f) if ext == "json" else f.read()
    except OSError:
        return None


def errors_in(log):
    bad = []
    with open(log, errors="replace") as f:
        for line in f:
            if "Traceback" in line or "Uncaught exception" in line or "workspaces:" in line:
                bad.append(line.rstrip())
    return bad


def tabs_of(dump):
    return (dump or {}).get("tabs") or []


def current(dump):
    return next((t for t in tabs_of(dump) if t["current"]), {})


def custom_dns(check):
    """Custom DNS: the proxy and a hidden qutebrowser, a web server on 127.0.0.1 and a name only
    the hosts file knows (pages of 127.0.0.1 itself never go through a proxy; this name does)."""
    print("Custom DNS: a name only the hosts file knows")
    work = tempfile.mkdtemp(prefix="qb-routes-dns-")
    outdir = os.path.join(work, "out")
    pkgdir = os.path.join(work, "pkg")
    run_dir = os.path.join(work, "run")
    for folder in (outdir, pkgdir):
        os.makedirs(folder)
    os.makedirs(run_dir, mode=0o700)
    os.symlink(PLUGIN, os.path.join(pkgdir, "workspaces"))
    pages = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
    threading.Thread(target=pages.serve_forever, daemon=True).start()
    site = f"http://dnsonly.test:{pages.server_address[1]}"
    hosts = os.path.join(work, "matrix-hosts")
    with open(hosts, "w") as f:
        f.write("# test\n127.0.0.1 dnsonly.test\n")
    port = free_port()
    config = os.path.join(work, "proxy.json")
    with open(config, "w") as f:
        json.dump({"listen": f"127.0.0.1:{port}", "ovpnFolder": os.path.join(work, "ovpn"),
                   "hostsFile": hosts, "pasta": "/bin/false", "netns": "/bin/false",
                   "openvpn": "/bin/false", "tor": "", "fallbackDns": []}, f)
    proxy = Proxy(work, config, dict(os.environ, MATRIX_ROUTE_DIR=run_dir,
                                     MATRIX_ROUTE_STATE=os.path.join(work, "proxy-state")))
    proxy.start()
    with open(os.path.join(work, "config.py"), "w") as f:
        f.write(CONFIG.format(pkgdir=pkgdir, port=port, ovpn=os.path.join(work, "ovpn"), outdir=outdir)
                .replace('"ovpn_folder": ', f'"hosts_file": {hosts!r}, "ovpn_folder": ', 1))
    env_qb = dict(os.environ, QT_QPA_PLATFORM="offscreen", MATRIX_ROUTE_DIR=run_dir)
    env_qb.pop("LD_LIBRARY_PATH", None)
    try:
        code, log = run_qutebrowser(work, os.path.join(work, "qb"), env_qb, [
            (2000, f"open {site}/dns-direct"),
            (2500, "ws-test-text n-direct"),
            (300, "ws-tab-route dns"),
            (3000, "ws-test-dump n-tab"),
            (300, "ws-test-text n-tab"),
            (300, f"open -t {site}/dns-new"),
            (2500, "ws-test-text n-new"),
            (300, "ws-route dns"),
            (500, "reload"),
            (2500, "ws-test-text n-all"),
            (300, "ws-test-dump n-all"),
            (300, "ws-route --only dns off"),
        ], "dns", 90)
        check(code == 0, "qutebrowser ran and quit (custom DNS)", f"exit {code}")
        text = load(outdir, "n-direct", "txt") or ""
        tried = [line for line in proxy.log().splitlines() if line.startswith("direct: dnsonly.test:")]
        check("dns-direct" not in text and tried,
              "a tab that goes direct can't open a name only the hosts file knows "
              "(the proxy looked it up as usual, and found nothing)", text[:200])
        tab = current(load(outdir, "n-tab"))
        check(tab.get("route") == "dns" and tab.get("mark") == ["dns", "up"] and not tab.get("no_webrtc"),
              "the tab sent through custom DNS: its way, the globe, WebRTC kept", tab)
        text = load(outdir, "n-tab", "txt") or ""
        check("dns-direct" in text and "/dns-direct" in REQUESTS,
              "and the name opens in it (to the entry's address)", text[:200])
        text = load(outdir, "n-new", "txt") or ""
        check("dns-new" not in text, "a new tab of my own goes direct: the name does not open", text[:200])
        text = load(outdir, "n-all", "txt") or ""
        check("dns-new" in text and "/dns-new" in REQUESTS,
              "with all of qutebrowser sent through custom DNS it opens there too", text[:200])
        check(load(outdir, "n-all").get("all") == "dns", "all of qutebrowser: custom DNS",
              load(outdir, "n-all"))
        bad = errors_in(log)
        check(not bad, "no errors in qutebrowser's log (custom DNS)", "\n        ".join(bad[:8]))
    finally:
        proxy.stop()
        pages.shutdown()
    return work


def dns_main():
    """--dns: only the custom DNS part (no VPN tools needed)."""
    check = Checks()
    work = custom_dns(check)
    print(f"\n{check.passed} passed, {check.failed} failed")
    if check.failed or "--keep" in sys.argv:
        print(f"Kept: {work}")
    else:
        shutil.rmtree(work, ignore_errors=True)
    return 1 if check.failed else 0


def main():  # noqa: C901 - one test, step by step
    keep = "--keep" in sys.argv
    check = Checks()
    needed = {
        "qutebrowser": shutil.which("qutebrowser"),
        "openvpn": find("openvpn", "/nix/store/*-openvpn-2*/bin/openvpn"),
        "pasta": find("pasta", "/nix/store/*-passt-*/bin/pasta"),
        "openssl": shutil.which("openssl"),
        "ip": shutil.which("ip"),
    }
    pythonpath = dnspython_path()
    missing = [k for k, v in needed.items() if not v] + (["dnspython"] if pythonpath is None else [])
    address, via = lan_address(), gateway()
    if missing or not address or not via:
        print("Can't test: missing " + ", ".join(missing + ([] if address and via else
                                                           ["a network address and a default gateway"])))
        return 1
    run_dir = os.path.join(os.environ.get("XDG_RUNTIME_DIR") or tempfile.gettempdir(),
                           f"mqr-e2e-{os.getpid()}")
    os.makedirs(run_dir, mode=0o700)
    work = tempfile.mkdtemp(prefix="qb-routes-e2e-")
    outdir = os.path.join(work, "out")
    ovpn = os.path.join(work, "ovpn")
    pkgdir = os.path.join(work, "pkg")
    for folder in (outdir, ovpn, pkgdir):
        os.makedirs(folder)
    os.symlink(PLUGIN, os.path.join(pkgdir, "workspaces"))

    # 1. The test VPN.
    make_pki(os.path.join(work, "pki"))
    vpn_port = free_port(socket.SOCK_DGRAM)
    with open(os.path.join(ovpn, "test.ovpn"), "w") as f:
        f.write(client_ovpn(os.path.join(work, "pki"), via, vpn_port))
    with open(os.path.join(work, "vpn_pages.py"), "w") as f:
        f.write(VPN_PAGES)
    with open(os.path.join(work, "server.sh"), "w") as f:
        f.write(SERVER)
    os.chmod(os.path.join(work, "server.sh"), 0o755)
    env = dict(os.environ, WORK=work, OPENVPN=needed["openvpn"])
    if pythonpath:
        env["PYTHONPATH"] = pythonpath
    server = subprocess.Popen(
        [needed["pasta"], "--config-net", "--quiet", "--foreground", "-t", "none",
         "-u", f"{vpn_port}:1194", "-T", "none", "-U", "none", "--", os.path.join(work, "server.sh")],
        stdout=open(os.path.join(work, "server-pasta.log"), "w"), stderr=subprocess.STDOUT,
        env=env, start_new_session=True)

    # 2. The proxy, and a web server here.
    netns = os.path.join(work, "matrix-qute-vpn")
    with open(netns, "w") as f:
        f.write("#!/bin/sh\n" + (f"export PYTHONPATH={pythonpath}\n" if pythonpath else "")
                + f"exec {sys.executable} {os.path.join(ROUTES, 'netns.py')} \"$@\"\n")
    os.chmod(netns, 0o755)
    port = free_port()
    config = os.path.join(work, "proxy.json")
    with open(config, "w") as f:
        json.dump({"listen": f"127.0.0.1:{port}", "ovpnFolder": ovpn, "pasta": needed["pasta"],
                   # As routes/default.nix, but the gateway reaches this machine:
                   # the test VPN's server is here.
                   "pastaArgs": ["--config-net", "--quiet", "--foreground",
                                 "-t", "none", "-u", "none", "-T", "none", "-U", "none"],
                   "netns": netns, "openvpn": needed["openvpn"],
                   "tor": find("tor", "/nix/store/*-tor-0*/bin/tor") or "",
                   "fallbackDns": ["10.66.0.1"]}, f)
    env_proxy = dict(os.environ, MATRIX_ROUTE_DIR=run_dir,
                     MATRIX_ROUTE_STATE=os.path.join(work, "proxy-state"))
    proxy = Proxy(work, config, env_proxy)
    proxy.start()
    pages = http.server.ThreadingHTTPServer((address, 0), Pages)
    threading.Thread(target=pages.serve_forever, daemon=True).start()
    here = f"http://{address}:{pages.server_address[1]}"
    vpn_page = "http://vpnonly.test:8080/"
    with open(os.path.join(work, "config.py"), "w") as f:
        f.write(CONFIG.format(pkgdir=pkgdir, port=port, ovpn=ovpn, outdir=outdir))
    env_qb = dict(os.environ, QT_QPA_PLATFORM="offscreen", MATRIX_ROUTE_DIR=run_dir)
    env_qb.pop("LD_LIBRARY_PATH", None)
    basedir = os.path.join(work, "qb")
    pkill = shutil.which("pkill") or "pkill"

    try:
        print("Run 1: a tab through the VPN, all of qutebrowser through it, openvpn killed")
        code, log = run_qutebrowser(work, basedir, env_qb, [
            (2000, f"open {here}/direct-1"),
            (2500, "ws-test-dump a-direct"),
            (300, "ws-tab-route vpn:test"),
            (500, f"open {vpn_page}"),
            (9000, "ws-test-dump b-vpn-tab"),
            (100, "ws-test-shot b-vpn-tab"),
            (300, f"open -t {here}/direct-2"),
            (2500, "ws-test-dump c-new-tab"),
            (300, f"open {vpn_page}"),
            (4000, "ws-test-dump d-new-tab-vpnonly"),
            (300, "ws-route vpn:test"),
            (500, "reload"),
            (5000, "ws-test-dump e-all-vpn"),
            (100, "ws-test-shot e-all-vpn"),
            (300, "ws-route --only tor off"),
            (300, "ws-route --only vpn off"),
            (300, f"open {here}/direct-3"),
            (3000, "ws-test-dump f-all-off"),
            (300, "tab-focus 1"),
            # [o]: the pattern must not match qutebrowser's own command line,
            # which holds this text.
            (300, f"spawn {pkill} -f '[o]penvpn --cd {ovpn}'"),
            (2500, f"open {here}/leak-check"),
            (5000, "ws-test-dump g-killed"),
            (100, "ws-test-shot g-killed"),
        ], "run1", 150)
        check(code == 0, "run 1: qutebrowser quit cleanly", f"exit {code}")
        check(not errors_in(log), "run 1: no errors in the log", "\n".join(errors_in(log)[:5]))

        a = load(outdir, "a-direct")
        check(a and current(a).get("title") == "direct-1" and current(a).get("route") is None
              and not current(a).get("mark"), "a direct tab: loaded, not marked", a)
        b = load(outdir, "b-vpn-tab")
        tab = current(b)
        check(tab.get("route") == "vpn:test" and (tab.get("container") or 0) < 0,
              "the tab goes through the VPN, in a temporary container", tab)
        check(tab.get("title") == "only-in-vpn", "vpnonly.test opened in it (DNS and page through the tunnel)", tab)
        check(tab.get("mark") == ["vpn", "up"], "the sidebar marks it: VPN, connected", tab.get("mark"))
        check(tab.get("no_webrtc") is True, "its pages get no WebRTC", tab)
        check(REQUESTS.count("/direct-1") == 1,
              "its page did not load again directly when it went through the VPN", REQUESTS)
        c = load(outdir, "c-new-tab")
        new = current(c)
        check(new.get("title") == "direct-2" and new.get("route") is None and not new.get("mark")
              and new.get("container") != tab.get("container") and new.get("no_webrtc") is False,
              "a new tab opened from it (:open -t) is direct", new)
        d = load(outdir, "d-new-tab-vpnonly")
        check(current(d).get("title") != "only-in-vpn", "a direct tab can't reach the VPN's page", current(d))
        e = load(outdir, "e-all-vpn")
        check(e and e.get("all") == "vpn:test", "all of qutebrowser goes through the VPN", e and e.get("all"))
        check(current(e).get("title") == "only-in-vpn" and current(e).get("mark") == ["vpn", "up"]
              and current(e).get("no_webrtc") is True,
              "the direct tab reached the VPN's page then, marked, without WebRTC", current(e))
        f_ = load(outdir, "f-all-off")
        check(f_ and f_.get("all") == "direct" and current(f_).get("title") == "direct-3"
              and not current(f_).get("mark") and current(f_).get("no_webrtc") is False,
              "all of qutebrowser direct again (--only tor off did nothing)", current(f_))
        g = load(outdir, "g-killed")
        killed = current(g)
        check(killed.get("route") == "vpn:test", "the VPN tab is selected again", killed)
        check("/leak-check" not in REQUESTS, "openvpn killed: the VPN tab's page did not go direct", REQUESTS)
        check(killed.get("mark") in (["vpn", "failed"], ["vpn", "starting"]),
              "its mark says the VPN is down", killed.get("mark"))

        print("Run 2: qutebrowser and the proxy started again")
        proxy.stop()
        proxy.start()
        code, log = run_qutebrowser(work, basedir, env_qb, [
            (2500, "ws-test-dump h-restored"),
            (300, f"open {vpn_page}"),
            (9000, "ws-test-dump i-restored-vpn"),
        ], "run2", 90)
        check(code == 0, "run 2: qutebrowser quit cleanly", f"exit {code}")
        check(not errors_in(log), "run 2: no errors in the log", "\n".join(errors_in(log)[:5]))
        h = load(outdir, "h-restored")
        routed = [t for t in tabs_of(h) if t.get("route") == "vpn:test"]
        check(len(routed) == 1 and (routed[0].get("container") or 0) < 0,
              "the VPN tab came back with its VPN", tabs_of(h))
        i = load(outdir, "i-restored-vpn")
        check(current(i).get("route") == "vpn:test" and current(i).get("title") == "only-in-vpn",
              "and reaches the VPN's page", current(i))
        check("/leak-check" not in REQUESTS, "still nothing of it went direct", REQUESTS)

        if "--tor" in sys.argv:
            print("Run 3: a tab through Tor (the internet)")
            code, log = run_qutebrowser(work, basedir, env_qb, [
                (2000, "open -t https://check.torproject.org/api/ip"),
                (4000, "ws-tab-route tor"),
                (60000, "ws-test-text tor"),
                (1000, "ws-test-dump j-tor"),
            ], "run3", 150)
            text = load(outdir, "tor", "txt") or ""
            check('"IsTor":true' in text.replace(" ", ""), "the Tor tab goes through Tor", text[:200])
            check(current(load(outdir, "j-tor")).get("mark") == ["tor", "up"],
                  "the sidebar marks it: Tor, connected", current(load(outdir, "j-tor")))

        log_text = proxy.log()
        check("vpn test: up" in log_text, "the proxy brought the VPN up", log_text[-500:])
        dns_work = custom_dns(check)
        if not check.failed and not keep:
            shutil.rmtree(dns_work, ignore_errors=True)
    finally:
        proxy.stop()
        try:
            os.killpg(server.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        pages.shutdown()
    print(f"\n{check.passed} passed, {check.failed} failed")
    if check.failed or keep:
        print(f"Kept: {work}")
    else:
        shutil.rmtree(work, ignore_errors=True)
    shutil.rmtree(run_dir, ignore_errors=True)
    return 1 if check.failed else 0


if __name__ == "__main__":
    sys.exit(dns_main() if "--dns" in sys.argv else main())
