"""Tests for matrix-qute-route (routes/proxy.py) and matrix-qute-vpn
(routes/netns.py): their parsing, and the proxy at work on this machine
(logins, plain and CONNECT requests, a way that changes). No VPN, no Tor, no
Qt: tests/qutebrowser-routes/e2e.py does those.

Run: python3 -m unittest discover -s tests/qutebrowser-routes -p 'test_*.py'
"""

import asyncio
import base64
import importlib.util
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import unittest

ROUTES = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "modules",
                                      "home-manager", "apps", "qutebrowser", "routes"))


def _load(name):
    spec = importlib.util.spec_from_file_location(name, os.path.join(ROUTES, name + ".py"))
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


proxy = _load("proxy")
netns = _load("netns")


class ParseTest(unittest.TestCase):

    def test_logins(self):
        self.assertEqual(proxy.parse_login("all.c-3"), ("all", "c-3"))
        self.assertEqual(proxy.parse_login("vpn.my%20vpn"), ("vpn", "my vpn"))
        self.assertEqual(proxy.parse_login("tor.ab12-3"), ("tor", "ab12-3"))
        self.assertEqual(proxy.parse_login("dns.c-4"), ("dns", "c-4"))
        for bad in ("", "all", "all.", "vpn.%2Fetc", "vpn..hidden", "socks.x", "x.y"):
            self.assertIsNone(proxy.parse_login(bad), bad)

    def test_ways(self):
        self.assertEqual(proxy.parse_way("tor"), ("tor",))
        self.assertEqual(proxy.parse_way("vpn:se"), ("vpn", "se"))
        self.assertEqual(proxy.parse_way("dns"), ("dns",))
        for other in ("direct", "vpn:", "vpn:a/b", None, 3, "socks"):
            self.assertEqual(proxy.parse_way(other), ("direct",), other)

    def test_host_port(self):
        self.assertEqual(proxy.split_host_port("example.org:443", 80), ("example.org", 443))
        self.assertEqual(proxy.split_host_port("example.org", 80), ("example.org", 80))
        self.assertEqual(proxy.split_host_port("[2001:db8::1]:8443", 80), ("2001:db8::1", 8443))
        for bad in ("a:b", "a:0", "a:70000", "[x]:1", "a b:1", ""):
            self.assertEqual(proxy.split_host_port(bad, 80), (None, None), bad)

    def test_head(self):
        head = (b"GET http://a.example/x?y HTTP/1.1\r\nHost: a.example\r\n"
                b"Proxy-Authorization: Basic Zm9vOmJhcg==\r\nConnection: keep-alive, X-Hop\r\n"
                b"X-Hop: 1\r\nAccept: */*\r\n\r\n")
        method, target, version, headers, lines = proxy.parse_head(head)
        self.assertEqual((method, target, version), ("GET", "http://a.example/x?y", "HTTP/1.1"))
        self.assertEqual(headers["proxy-authorization"], "Basic Zm9vOmJhcg==")
        self.assertEqual(proxy.without_hop(lines), ["Host: a.example", "Accept: */*"])
        self.assertIsNone(proxy.parse_head(b"nonsense\r\n\r\n")[0])
        self.assertIsNone(proxy.parse_head(b"GET / HTTP/1.1\r\n folded\r\n\r\n")[0])


class HostsTest(unittest.TestCase):

    def test_parse(self):
        text = ("# custom DNS\n203.0.113.7 a.example WWW.A.Example.  # both\n"
                "2001:db8::5 v6.example\n[2001:db8::6] bracket.example\n"
                "10.0.0.1 *.wild.example\n10.0.0.2 a.example\n"
                "not-an-address x.example\n10.0.0.3\n10.0.0.4 bad_name! -x.example\n")
        self.assertEqual(proxy.parse_hosts(text), {
            "a.example": "203.0.113.7", "www.a.example": "203.0.113.7",
            "v6.example": "2001:db8::5", "bracket.example": "2001:db8::6",
            "*.wild.example": "10.0.0.1"})

    def test_lookup(self):
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "hosts")
            hosts = proxy.Hosts(path)
            self.assertFalse(hosts.reload())           # no file: no entries
            self.assertIsNone(hosts.lookup("a.example"))
            with open(path, "w") as f:
                f.write("10.0.0.1 *.example\n10.0.0.2 *.b.example\n10.0.0.3 a.b.example\n")
            self.assertTrue(hosts.reload())
            self.assertFalse(hosts.reload())           # unchanged
            self.assertEqual(hosts.lookup("A.B.Example."), "10.0.0.3")   # its own
            self.assertEqual(hosts.lookup("x.b.example"), "10.0.0.2")    # the nearest *.
            self.assertEqual(hosts.lookup("y.example"), "10.0.0.1")
            self.assertIsNone(hosts.lookup("example"))
            self.assertIsNone(hosts.lookup("other.test"))
            os.remove(path)
            self.assertTrue(hosts.reload())
            self.assertEqual(hosts.entries, {})


class CleanConfigTest(unittest.TestCase):

    OVPN = """client
dev tun
remote vpn.example 1194
user nobody
group nogroup
up /etc/openvpn/update-resolv-conf
down /etc/openvpn/update-resolv-conf
script-security 2
block-outside-dns
auth-user-pass
management 127.0.0.1 7505
<ca>
user inside-a-block-stays
</ca>
# a comment
"""

    def test_cleaned(self):
        with tempfile.TemporaryDirectory() as folder:
            text, lacks = netns.clean_config(self.OVPN, folder, "se")
            self.assertEqual(lacks, ["auth"])
            kept = [line for line in text.splitlines() if not line.startswith("#")]
            self.assertIn("auth-user-pass", kept)
            for gone in ("user nobody", "group nogroup", "script-security 2",
                         "block-outside-dns", "management 127.0.0.1 7505"):
                self.assertNotIn(gone, kept)
            self.assertFalse(any(line.startswith(("up ", "down ")) for line in kept))
            self.assertIn("user inside-a-block-stays", kept)
            self.assertIn("remote vpn.example 1194", kept)
            with open(os.path.join(folder, "se.auth"), "w") as f:
                f.write("me\nsecret\n")
            text, lacks = netns.clean_config(self.OVPN, folder, "se")
            self.assertEqual(lacks, [])
            self.assertIn("auth-user-pass " + os.path.join(folder, "se.auth"), text.splitlines())

    def test_quoted_path(self):
        with tempfile.TemporaryDirectory() as parent:
            folder = os.path.join(parent, "with space")
            os.mkdir(folder)
            with open(os.path.join(folder, "x.auth"), "w") as f:
                f.write("a\nb\n")
            text, _ = netns.clean_config("auth-user-pass\n", folder, "x")
            self.assertEqual(text.strip(), f'auth-user-pass "{folder}/x.auth"')

    def test_tap_refused(self):
        with self.assertRaises(ValueError):
            netns.clean_config("dev tap0\n", "/nonexistent", "x")

    def test_hook(self):
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "up.json")
            env = {"dev": "tun3", "ifconfig_local": "10.8.0.6",
                   "foreign_option_2": "dhcp-option DNS 10.8.0.2",
                   "foreign_option_1": "dhcp-option DNS 10.8.0.1",
                   "foreign_option_3": "dhcp-option DOMAIN example"}
            old = dict(os.environ)
            os.environ.update(env)
            try:
                netns.hook("up", path)
            finally:
                os.environ.clear()
                os.environ.update(old)
            with open(path) as f:
                data = json.load(f)
            self.assertEqual((data["dev"], data["local"]), ("tun3", "10.8.0.6"))
            self.assertEqual(data["dns"], ["10.8.0.1", "10.8.0.2"])
            netns.hook("down", path)
            self.assertFalse(os.path.exists(path))
            netns.hook("down", path)          # gone already: fine


def ended_pid():
    """The pid of a process that has ended."""
    proc = subprocess.Popen(["true"])
    proc.wait()
    return proc.pid


class ProxyAtWorkTest(unittest.TestCase):

    """The proxy on a port of its own, with a site on another one."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.run = os.path.join(self.tmp.name, "run")
        os.makedirs(self.run, mode=0o700)
        with open(os.path.join(self.run, "secret"), "w") as f:
            f.write("s3cret\n")
        self.site = socket.create_server(("127.0.0.1", 0))
        self.site_port = self.site.getsockname()[1]
        self.seen = []
        threading.Thread(target=self._site, daemon=True).start()
        os.environ["MATRIX_ROUTE_DIR"] = self.run
        os.environ["MATRIX_ROUTE_STATE"] = os.path.join(self.tmp.name, "state")
        self.loop = asyncio.new_event_loop()
        self.hosts = os.path.join(self.tmp.name, "matrix-hosts")
        self.daemon = proxy.Daemon({"ovpnFolder": os.path.join(self.tmp.name, "ovpn"),
                                    "pasta": "/bin/false", "netns": "/bin/false",
                                    "openvpn": "/bin/false", "tor": "",
                                    "hostsFile": self.hosts})
        self.server = self.loop.run_until_complete(asyncio.start_server(
            self.daemon.handle, "127.0.0.1", 0, limit=proxy.HEAD))
        self.port = self.server.sockets[0].getsockname()[1]

    def tearDown(self):
        self.server.close()
        self.loop.run_until_complete(asyncio.sleep(0.05))
        self.loop.close()
        self.site.close()
        self.tmp.cleanup()
        os.environ.pop("MATRIX_ROUTE_DIR", None)
        os.environ.pop("MATRIX_ROUTE_STATE", None)

    def _site(self):
        while True:
            try:
                conn, _ = self.site.accept()
            except OSError:
                return
            with conn:
                data = b""
                while b"\r\n\r\n" not in data:
                    chunk = conn.recv(4096)
                    if not chunk:
                        break
                    data += chunk
                self.seen.append(data.decode("latin-1"))
                if data.startswith(b"PING"):
                    conn.sendall(b"PONG")
                    continue
                conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nhi")

    def ask(self, request):
        async def go():
            reader, writer = await asyncio.open_connection("127.0.0.1", self.port)
            writer.write(request)
            await writer.drain()
            data = await asyncio.wait_for(reader.read(65536), 5)
            if data.startswith(b"HTTP/1.1 200 Connection established"):
                writer.write(b"PING\r\n\r\n")
                await writer.drain()
                data += await asyncio.wait_for(reader.read(65536), 5)
            writer.close()
            return data.decode("latin-1")
        return self.loop.run_until_complete(go())

    @staticmethod
    def login(user, password="s3cret"):
        token = base64.b64encode(f"{user}:{password}".encode()).decode()
        return f"Proxy-Authorization: Basic {token}\r\n"

    def test_login_needed(self):
        url = f"http://127.0.0.1:{self.site_port}/"
        for extra in ("", self.login("all.c1", "wrong"), self.login("nobody.x")):
            answer = self.ask(f"GET {url} HTTP/1.1\r\nHost: x\r\n{extra}\r\n".encode())
            self.assertTrue(answer.startswith("HTTP/1.1 407"), answer)
            self.assertIn('Proxy-Authenticate: Basic realm="matrix-qute-route"', answer)
        self.assertEqual(self.seen, [])

    def test_plain_request(self):
        url = f"http://127.0.0.1:{self.site_port}/page?q=1"
        answer = self.ask(f"GET {url} HTTP/1.1\r\nHost: x\r\n{self.login('all.c1')}"
                          f"Proxy-Connection: keep-alive\r\n\r\n".encode())
        self.assertTrue(answer.startswith("HTTP/1.1 200 OK"), answer)
        self.assertIn("Connection: close", answer)
        self.assertTrue(answer.endswith("hi"))
        sent = self.seen[0]
        self.assertTrue(sent.startswith("GET /page?q=1 HTTP/1.1\r\n"), sent)
        self.assertNotIn("Proxy-", sent)
        self.assertIn("Connection: close", sent)

    def test_connect(self):
        answer = self.ask(f"CONNECT 127.0.0.1:{self.site_port} HTTP/1.1\r\n"
                          f"{self.login('all.c1')}\r\n".encode())
        self.assertTrue(answer.startswith("HTTP/1.1 200 Connection established"), answer)
        self.assertTrue(answer.endswith("PONG"), answer)

    def test_unusable_ways_fail_closed(self):
        url = f"http://127.0.0.1:{self.site_port}/"
        for user, why in (("vpn.none", "there is no none.ovpn"), ("tor.t", "tor is not installed")):
            answer = self.ask(f"GET {url} HTTP/1.1\r\nHost: x\r\n{self.login(user)}\r\n".encode())
            self.assertTrue(answer.startswith("HTTP/1.1 502"), answer)
            self.assertIn(why, answer)
        with open(os.path.join(self.run, "state.json"), "w") as f:
            json.dump({"all": "vpn:none"}, f)
        answer = self.ask(f"GET {url} HTTP/1.1\r\nHost: x\r\n{self.login('all.c1')}\r\n".encode())
        self.assertTrue(answer.startswith("HTTP/1.1 502"), answer)
        answer = self.ask(f"GET http://x.onion/ HTTP/1.1\r\nHost: x\r\n"
                          f"{self.login('vpn.none')}\r\n".encode())
        self.assertIn(".onion addresses open only through Tor", answer)
        self.assertEqual(self.seen, [])   # nothing went direct

    def test_custom_dns(self):
        """A dns login connects a name with an entry to its address; the rest as usual."""
        with open(self.hosts, "w") as f:
            f.write("127.0.0.1 site.test *.wild.test\n")
        answer = self.ask(f"GET http://site.test:{self.site_port}/x HTTP/1.1\r\nHost: site.test\r\n"
                          f"{self.login('dns.c-2')}\r\n".encode())
        self.assertTrue(answer.startswith("HTTP/1.1 200 OK"), answer)
        self.assertTrue(self.seen[-1].startswith("GET /x HTTP/1.1\r\n"), self.seen[-1])
        self.assertIn("Host: site.test", self.seen[-1])
        answer = self.ask(f"CONNECT a.b.wild.test:{self.site_port} HTTP/1.1\r\n"
                          f"{self.login('dns.c-2')}\r\n".encode())
        self.assertTrue(answer.endswith("PONG"), answer)
        # A name without an entry goes as usual (an address here: no lookup).
        answer = self.ask(f"CONNECT 127.0.0.1:{self.site_port} HTTP/1.1\r\n"
                          f"{self.login('dns.c-2')}\r\n".encode())
        self.assertTrue(answer.endswith("PONG"), answer)
        # All of qutebrowser with custom DNS: its logins use the entries too.
        self.read_state({"all": "dns"})
        answer = self.ask(f"CONNECT site.test:{self.site_port} HTTP/1.1\r\n"
                          f"{self.login('all.c1')}\r\n".encode())
        self.assertTrue(answer.endswith("PONG"), answer)
        self.assertEqual(self.daemon._way(("all", "c1")), ("dns",))

    def test_custom_dns_unreachable(self):
        with open(self.hosts, "w") as f:
            f.write("127.0.0.1 site.test\n")
        free = socket.create_server(("127.0.0.1", 0))
        port = free.getsockname()[1]
        free.close()                                    # nothing listens there now
        answer = self.ask(f"GET http://site.test:{port}/ HTTP/1.1\r\nHost: x\r\n"
                          f"{self.login('dns.c-2')}\r\n".encode())
        self.assertTrue(answer.startswith("HTTP/1.1 502"), answer)
        self.assertIn("127.0.0.1 (its custom DNS entry)", answer)
        self.assertIn("with custom DNS", answer)

    def test_hosts_change_closes(self):
        """The connections with custom DNS are closed when the entries change."""
        with open(self.hosts, "w") as f:
            f.write("127.0.0.1 site.test\n")

        async def go():
            reader, writer = await asyncio.open_connection("127.0.0.1", self.port)
            writer.write(f"CONNECT site.test:{self.site_port} HTTP/1.1\r\n"
                         f"{self.login('dns.c-2')}\r\n".encode())
            await writer.drain()
            first = await asyncio.wait_for(reader.read(100), 5)
            with open(self.hosts, "w") as f:
                f.write("127.0.0.2 site.test\n")
            os.utime(self.hosts, ns=(1, 1))             # a new mtime, whatever the clock
            self.daemon.check_hosts()
            rest = await asyncio.wait_for(reader.read(100), 5)
            writer.close()
            return first, rest
        first, rest = self.loop.run_until_complete(go())
        self.assertTrue(first.startswith(b"HTTP/1.1 200"))
        self.assertEqual(rest, b"")
        self.assertEqual(self.daemon.hosts.lookup("site.test"), "127.0.0.2")

    def read_state(self, data):
        """state.json as qutebrowser writes it, read as inotify would have it read."""
        with open(os.path.join(self.run, "state.json"), "w") as f:
            json.dump(data, f)

        async def go():
            self.daemon.read_state(force=True)
            for tunnel in self.daemon.tunnels.values():   # started for "wanted": not here
                tunnel.stop()
            self.daemon.tor.stop()
        self.loop.run_until_complete(go())

    def test_wanted_only_while_qutebrowser_runs(self):
        self.read_state({"all": "vpn:a", "wanted": ["tor", "vpn:b"], "pid": os.getpid()})
        self.assertEqual(self.daemon._wanted_ways(), {("vpn", "a"), ("tor",), ("vpn", "b")})
        self.read_state({"all": "vpn:a", "wanted": ["tor"], "pid": ended_pid()})
        self.assertEqual(self.daemon._wanted_ways(), set())
        self.assertEqual(self.daemon.all, ("vpn", "a"))     # still the way all goes

    def test_all_changes(self):
        """A connection of all's way is closed when that way changes."""
        async def go():
            reader, writer = await asyncio.open_connection("127.0.0.1", self.port)
            writer.write(f"CONNECT 127.0.0.1:{self.site_port} HTTP/1.1\r\n"
                         f"{self.login('all.c1')}\r\n".encode())
            await writer.drain()
            first = await asyncio.wait_for(reader.read(100), 5)
            with open(os.path.join(self.run, "state.json"), "w") as f:
                json.dump({"all": "tor"}, f)
            self.daemon.read_state()
            rest = await asyncio.wait_for(reader.read(100), 5)
            writer.close()
            return first, rest
        first, rest = self.loop.run_until_complete(go())
        self.assertTrue(first.startswith(b"HTTP/1.1 200"))
        self.assertEqual(rest, b"")       # closed: it would go another way now


if __name__ == "__main__":
    unittest.main()
