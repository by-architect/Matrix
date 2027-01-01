# network-login-hook — the part of qutebrowser's config.py that warns when the
# network this machine joined wants a sign-in first (a captive portal: hotels,
# cafes, trains), as Firefox and Zen do. It lives in qutebrowser: a thread of
# its own while qutebrowser runs, none when it is closed.
#
# Returns Python text; network-login.nix adds it to config.py
# (programs.qutebrowser.extraConfig). How it works:
#   1. When qutebrowser makes its first window, a thread starts following
#      NetworkManager (nmcli monitor). When a network comes up, it asks for
#      Firefox's check page (the one Zen asked for too): that page means the
#      internet is there; a redirect, or another page, means the network
#      shows its login page instead.
#   2. Names are looked up with the network's own DNS server first (from
#      NetworkManager), then with the system's: Tailscale's DNS goes over
#      HTTPS to Google and Quad9, which such a network blocks until the
#      sign-in, so neither the check nor the login page would load.
#   3. The warning: a notification that stays, with an "Open login page"
#      button, and a message in qutebrowser. The button opens the login page
#      in a new tab. When the system cannot look its name up, qutebrowser's
#      proxy (content.proxy, not saved) is a proxy of this thread on
#      127.0.0.1 that looks names up the same way, until the sign-in.
#   4. While a network waits for its sign-in, the thread looks again every
#      recheck seconds (5 while the proxy is on): once the internet is there,
#      the proxy setting is put back, the warning goes and "Signed in" shows.
#      A network warns once each time it is joined. When qutebrowser quits,
#      the warning goes and nmcli stops.
# qutebrowser reads config.py before it has a window, and drops what config.py
# imported, so the thread starts when the first window is made. Written
# without the two sequences a Nix '' string treats specially, so nothing here
# is escaped.
#
# nmcli, notify (notify-send), gdbus: the programs it runs. checkUrl and
# expected: the page it asks for, and what that page says when the internet
# is there. dnsPort and recheck (seconds): 53 and 20, other values for tests.
{ nmcli
, notify
, gdbus
, checkUrl ? "http://detectportal.firefox.com/canonical.html"
, expected ? ''<meta http-equiv="refresh" content="0;url=https://support.mozilla.org/kb/captive-portal"/>''
, dnsPort ? 53
, recheck ? 20
}:

''
# Matrix network login (modules/home-manager/apps/qutebrowser/network-login-hook.nix):
# warns, while qutebrowser runs, when the network wants a sign-in first.
def _matrix_network_login():
    from qutebrowser.mainwindow import mainwindow
    from qutebrowser.misc import objects

    nmcli_program = "${nmcli}"
    notify_program = "${notify}"
    gdbus_program = "${gdbus}"
    check_url = "${checkUrl}"
    expected = ${builtins.toJSON expected}
    dns_port = ${toString dnsPort}
    recheck = ${toString recheck}
    app = "Network login"
    # Only this thread's proxy answers it: .invalid names never resolve.
    ready_host = "ready.matrix-network-login.invalid"

    def start():
        """The watch thread, once per qutebrowser (modules are imported now:
        qutebrowser drops the ones config.py imported)."""
        if getattr(objects, "matrix_network_login", None) is not None:
            return
        import http.client
        import ipaddress
        import json
        import random
        import select
        import socket
        import struct
        import subprocess
        import threading
        import time
        import urllib.parse
        from qutebrowser.config import config
        from qutebrowser.qt.core import QObject, QTimer, QUrl, pyqtSignal
        from qutebrowser.utils import log, message, objreg

        def nmcli(*args):
            try:
                return subprocess.run([nmcli_program, *args], capture_output=True, text=True, timeout=10).stdout
            except (OSError, subprocess.SubprocessError):
                return ""

        def fields(line):
            """The fields of a line of nmcli -t, where a : in a field is written \\:."""
            out, field, escaped = [], "", False
            for char in line:
                if escaped:
                    field, escaped = field + char, False
                elif char == "\\":
                    escaped = True
                elif char == ":":
                    out.append(field)
                    field = ""
                else:
                    field += char
            return out + [field]

        def route_device():
            """The interface of the default route (IPv4), or None."""
            try:
                with open("/proc/net/route") as f:
                    routes = [line.split() for line in f.readlines()[1:]]
            except OSError:
                return None
            routes = [r for r in routes if len(r) > 6 and r[1] == "00000000"]
            return min(routes, key=lambda r: int(r[6]))[0] if routes else None

        def network():
            """The Wi-Fi or wired network in use: its name, the key of this joining
            (NetworkManager's active connection, new each time) and its DNS servers."""
            found = []
            for line in nmcli("-t", "-f", "NAME,TYPE,DEVICE,ACTIVE-PATH", "connection", "show", "--active").splitlines():
                parts = fields(line)
                if len(parts) == 4 and parts[1] in ("802-11-wireless", "802-3-ethernet") and parts[2]:
                    found.append(parts)
            if not found:
                return None
            device = route_device()
            name, _kind, device, key = next((p for p in found if p[2] == device), found[0])
            dns = []
            for value in nmcli("-t", "-g", "IP4.DNS", "device", "show", device).replace("|", " ").split():
                try:
                    dns.append(str(ipaddress.IPv4Address(value)))
                except ValueError:
                    pass
            return {"name": name, "key": key, "dns": dns}

        def skip_name(data, offset):
            """Past a name in a DNS message (labels, or a pointer to them)."""
            while data[offset]:
                if data[offset] & 0xC0 == 0xC0:
                    return offset + 2
                offset += 1 + data[offset]
            return offset + 1

        def ask_dns(server, name):
            """The IPv4 addresses a DNS server gives for a name ([] without an answer)."""
            try:
                question = b"".join(bytes([len(label)]) + label for label in name.encode("idna").split(b".") if label)
            except UnicodeError:
                return []
            ident = random.randrange(65536)
            query = struct.pack(">HHHHHH", ident, 0x0100, 1, 0, 0, 0) + question + b"\0" + struct.pack(">HH", 1, 1)
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
                sock.settimeout(2)
                try:
                    sock.sendto(query, (server, dns_port))
                    data = sock.recv(4096)
                except OSError:
                    return []
            found = []
            try:
                if struct.unpack(">H", data[:2])[0] != ident:
                    return []
                offset = skip_name(data, 12) + 4
                for _ in range(struct.unpack(">H", data[6:8])[0]):
                    offset = skip_name(data, offset)
                    kind, _klass, _ttl, length = struct.unpack(">HHIH", data[offset:offset + 10])
                    offset += 10
                    if kind == 1 and length == 4:
                        found.append(socket.inet_ntoa(data[offset:offset + 4]))
                    offset += length
            except (struct.error, IndexError):
                pass
            return found

        def system_lookup(host, timeout=5):
            """The system's lookup (Tailscale's here), given up after a few seconds."""
            found = []

            def lookup():
                try:
                    found.extend(sorted({info[4][0] for info in socket.getaddrinfo(host, 80, socket.AF_INET, socket.SOCK_STREAM)}))
                except OSError:
                    pass

            worker = threading.Thread(target=lookup, daemon=True)
            worker.start()
            worker.join(timeout)
            return list(found)

        def resolve(host, dns):
            """Addresses for a host: an address as it is, else the network's DNS, else the system's."""
            try:
                return [str(ipaddress.ip_address(host.strip("[]")))]
            except ValueError:
                pass
            for server in dns:
                found = ask_dns(server, host)
                if found:
                    return found
            return system_lookup(host)

        def probe(dns):
            """("online" | "portal" | "offline", the login page): what the check page says."""
            url = urllib.parse.urlsplit(check_url)
            for ip in resolve(url.hostname, dns)[:2]:
                try:
                    conn = http.client.HTTPConnection(ip, url.port or 80, timeout=6)
                    conn.request("GET", url.path or "/", headers={
                        "Host": url.netloc, "Cache-Control": "no-cache", "Connection": "close",
                        "User-Agent": "Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0"})
                    answer = conn.getresponse()
                    body = answer.read(65536).decode("utf-8", "replace")
                    location = answer.getheader("Location")
                    conn.close()
                except (OSError, http.client.HTTPException):
                    continue
                if answer.status == 200 and body.strip() == expected:
                    return "online", None
                if 300 <= answer.status < 400 and location:
                    return "portal", urllib.parse.urljoin(check_url, location)
                if answer.status in (200, 511):  # 511: Network Authentication Required
                    return "portal", check_url
                return "offline", None  # the check page itself is down
            return "offline", None

        def waiting_page(login):
            """A tab that waits until qutebrowser uses the proxy, then opens the login page."""
            colors = objects.matrix_colors
            page = (
                "<!doctype html><meta charset=utf-8><title>Opening the login page</title>"
                f"<body style='font: 18px sans-serif; padding: 3em; background: {colors['bg']}; color: {colors['fg']}'>"
                "Opening the network's login page...<script>"
                "const login = " + json.dumps(login).replace("<", "\\u003c") + ", start = Date.now();"
                "async function ready() {"
                " try { await fetch('http://" + ready_host + "/' + Date.now(), { mode: 'no-cors', cache: 'no-store' }); location.replace(login); }"
                " catch (e) { if (Date.now() - start < 30000) setTimeout(ready, 500); else location.replace(login); } }"
                "ready();</script>")
            return "data:text/html;charset=utf-8," + urllib.parse.quote(page)

        def pipe(one, other):
            """Copy both ways until a side closes, or nothing moves for 5 minutes."""
            while True:
                readable, _, _ = select.select([one, other], [], [], 300)
                if not readable:
                    return
                for sock in readable:
                    data = sock.recv(65536)
                    if not data:
                        return
                    (other if sock is one else one).sendall(data)

        class Proxy:
            """A web proxy on 127.0.0.1 that looks names up with the network's DNS
            first: CONNECT (https) as a tunnel, plain http as one request each."""

            def __init__(self, dns):
                self.dns = dns
                self.server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                self.server.bind(("127.0.0.1", 0))
                self.server.listen(64)
                self.address = "http://127.0.0.1:%d/" % self.server.getsockname()[1]
                threading.Thread(target=self.serve, name="matrix-network-login-proxy", daemon=True).start()

            def stop(self):
                """Stop taking connections: shutdown wakes the accept() in serve()."""
                try:
                    self.server.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass
                self.server.close()

            def serve(self):
                while True:
                    try:
                        client, _ = self.server.accept()
                    except OSError:
                        return  # stopped
                    threading.Thread(target=self.relay, args=(client,), daemon=True).start()

            def connect(self, host, port):
                for ip in resolve(host, self.dns):
                    try:
                        return socket.create_connection((ip, port), timeout=15)
                    except OSError:
                        continue
                raise OSError("cannot reach " + host)

            def relay(self, client):
                upstream = None
                try:
                    client.settimeout(60)
                    head = b""
                    while b"\r\n\r\n" not in head:
                        chunk = client.recv(65536)
                        if not chunk or len(head) > 65536:
                            return
                        head += chunk
                    head, rest = head.split(b"\r\n\r\n", 1)
                    lines = head.decode("latin-1").split("\r\n")
                    method, target, version = lines[0].split(" ", 2)
                    if method == "CONNECT":
                        host, _, port = target.rpartition(":")
                        upstream = self.connect(host.strip("[]"), int(port))
                        client.sendall(b"HTTP/1.1 200 Connection established\r\n\r\n")
                    else:
                        url = urllib.parse.urlsplit(target)
                        if url.scheme != "http" or not url.hostname:
                            client.sendall(b"HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n")
                            return
                        if url.hostname == ready_host:  # the waiting tab: qutebrowser uses the proxy now
                            client.sendall(b"HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n")
                            return
                        upstream = self.connect(url.hostname, url.port or 80)
                        path = urllib.parse.urlunsplit(("", "", url.path or "/", url.query, ""))
                        dropped = ("proxy-connection", "proxy-authorization", "connection", "keep-alive")
                        headers = [line for line in lines[1:] if line.split(":", 1)[0].strip().lower() not in dropped]
                        request = "\r\n".join([f"{method} {path} {version}"] + headers + ["Connection: close", "", ""])
                        upstream.sendall(request.encode("latin-1"))
                    if rest:
                        upstream.sendall(rest)
                    pipe(client, upstream)
                except (OSError, ValueError):
                    pass
                finally:
                    for sock in (client, upstream):
                        if sock is not None:
                            sock.close()

        class Bridge(QObject):
            """Runs a function in qutebrowser's main thread (a queued signal)."""
            call = pyqtSignal(object)

        class Watcher:
            def __init__(self):
                self.wake = threading.Event()
                self.warned = set()  # the joinings warned about
                self.joining = None  # the one waiting for its sign-in
                self.proxy = None  # while the login page goes through it
                self.old_proxy = None  # content.proxy before
                self.monitor = None
                self.bridge = Bridge()
                self.bridge.call.connect(lambda function: function())

            def ui(self, function):
                """Run this in qutebrowser's main thread."""
                self.bridge.call.emit(function)

            def follow(self):
                """Wake the watch at every change NetworkManager reports."""
                self.wake.set()  # the network there is now
                try:
                    self.monitor = subprocess.Popen([nmcli_program, "monitor"], stdout=subprocess.PIPE,
                                                    stderr=subprocess.DEVNULL, text=True)
                except OSError:
                    return
                for line in self.monitor.stdout:
                    if "connected" in line or "primary connection" in line or "Connectivity" in line:
                        self.wake.set()

            def loop(self):
                """Look when the network changes, and every so often while a
                network waits for its sign-in. A network can take a few seconds
                to answer after it came up: it is asked again then."""
                while True:
                    every = None if self.joining is None else (5 if self.proxy else recheck)
                    changed = self.wake.wait(every)
                    self.wake.clear()
                    for delay in ((2, 6, 15) if changed else (0,)):
                        time.sleep(delay)
                        try:
                            state = self.check()
                        except Exception:
                            log.misc.exception("matrix network login: a check failed")
                            state = "offline"
                        if state != "offline" or self.wake.is_set():
                            break

            def check(self):
                net = network()
                state, login = probe(net["dns"]) if net else ("offline", None)
                joining = self.joining
                if joining and (net is None or net["key"] != joining["key"]):
                    self.done(joining)
                elif joining and state == "online":
                    self.done(joining)
                    name = joining["name"]
                    self.ui(lambda: message.info("Signed in to " + name))
                    self.notify("Signed in to " + name, "The network lets you on the internet now.")
                elif joining and state == "portal":
                    joining.update(login=login, dns=net["dns"])
                if state == "portal" and net["key"] not in self.warned and self.joining is None:
                    self.warn(net, login)
                return state

            def warn(self, net, login):
                try:
                    warning = subprocess.Popen([
                        notify_program, "--app-name=" + app, "--urgency=critical", "--icon=network-wireless",
                        "--print-id", "--action=open=Open login page", net["name"] + " wants you to sign in",
                        "This network shows a login page before it lets you on the internet."],
                        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
                except OSError:
                    return
                self.warned.add(net["key"])
                self.joining = {"key": net["key"], "name": net["name"], "dns": net["dns"], "login": login,
                                "warning": warning, "id": None}
                text = net["name"] + " wants you to sign in: the notification's button opens its login page"
                self.ui(lambda: message.warning(text))
                threading.Thread(target=self.answer, args=(self.joining,), daemon=True).start()

            def answer(self, joining):
                """Wait for the warning's button, or for the warning to go."""
                warning = joining["warning"]
                joining["id"] = warning.stdout.readline().strip()
                action = warning.stdout.readline().strip()
                warning.wait()
                if not joining["id"]:  # no notification server yet: try again
                    self.warned.discard(joining["key"])
                    if self.joining is joining:
                        self.joining = None
                    time.sleep(recheck)
                    self.wake.set()
                elif action == "open" and self.joining is joining:
                    self.open(joining)

            def open(self, joining):
                """The login page in a new tab; through the proxy when the system
                cannot look its name up."""
                login = joining["login"]
                host = urllib.parse.urlsplit(login).hostname or ""
                if not host or system_lookup(host, timeout=3):
                    self.ui(lambda: self.tab(login))
                    return
                if self.proxy is None:
                    self.proxy = Proxy(joining["dns"])
                proxy = self.proxy
                self.ui(lambda: self.through(proxy, login))

            def through(self, proxy, login):
                if self.joining is None or proxy is not self.proxy:
                    # Signed in (or gone) while the button was pressed.
                    proxy.stop()
                    if self.proxy is proxy:
                        self.proxy = None
                    self.tab(login)
                    return
                if self.old_proxy is None:
                    self.old_proxy = config.instance.get_str("content.proxy")
                config.instance.set_str("content.proxy", proxy.address)
                # QtWebEngine takes a new proxy some seconds after it is set
                # (3 to 8 here; qutebrowser's content.proxy says so). The tab
                # waits for it: it asks the proxy's own address until that
                # answers, then goes to the login page.
                self.tab(waiting_page(login))
                message.info("Until you are signed in, qutebrowser looks names up with this network's DNS")
                self.wake.set()  # look again every 5 seconds

            def tab(self, url):
                try:
                    browser = objreg.get("tabbed-browser", scope="window", window="last-focused")
                    browser.tabopen(QUrl(url), background=False)
                except Exception:
                    log.misc.exception("matrix network login: could not open the login page")

            def done(self, joining):
                """The joining is signed in, or gone: no warning, no proxy."""
                self.joining = None
                self.close(joining)
                if self.proxy is not None:
                    proxy, self.proxy = self.proxy, None
                    self.ui(lambda: self.direct(proxy))

            def direct(self, proxy, wait=30000):
                if self.old_proxy is not None:
                    config.instance.set_str("content.proxy", self.old_proxy)
                    self.old_proxy = None
                # QtWebEngine keeps the proxy some seconds more: it stays up
                # meanwhile (the page after the sign-in loads through it).
                if wait:
                    QTimer.singleShot(wait, proxy.stop)
                else:
                    proxy.stop()

            def close(self, joining):
                """Take the warning away, if it is still up."""
                if joining["warning"].poll() is None and joining["id"]:
                    subprocess.run([gdbus_program, "call", "--session", "--dest", "org.freedesktop.Notifications",
                                    "--object-path", "/org/freedesktop/Notifications",
                                    "--method", "org.freedesktop.Notifications.CloseNotification", joining["id"]],
                                   capture_output=True, timeout=10)

            def notify(self, title, body):
                try:
                    subprocess.run([notify_program, "--app-name=" + app, "--icon=network-wireless", title, body],
                                   capture_output=True, timeout=10)
                except (OSError, subprocess.SubprocessError):
                    pass

            def quit(self):
                """qutebrowser quits: the warning goes, nmcli stops."""
                if self.joining is not None:
                    self.close(self.joining)
                    if self.joining["warning"].poll() is None:
                        self.joining["warning"].terminate()
                if self.monitor is not None:
                    self.monitor.terminate()
                if self.proxy is not None:
                    self.direct(self.proxy, wait=0)

        watcher = Watcher()
        objects.matrix_network_login = watcher
        objects.qapp.aboutToQuit.connect(watcher.quit)
        threading.Thread(target=watcher.follow, name="matrix-network-login-nm", daemon=True).start()
        threading.Thread(target=watcher.loop, name="matrix-network-login", daemon=True).start()

    original_init = mainwindow.MainWindow.__init__

    def init(self, *args, **kwargs):
        original_init(self, *args, **kwargs)
        try:
            start()
        except Exception:
            from qutebrowser.utils import log
            log.misc.exception("matrix network login: could not start")

    if not getattr(objects, "matrix_network_login_waiting", False):  # not again on :config-source
        mainwindow.MainWindow.__init__ = init
        objects.matrix_network_login_waiting = True


_matrix_network_login()
''
