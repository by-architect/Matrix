"""Tests for the ways out of the workspaces (plugin/route.py) and a tab's way
in the data model: no Qt needed.

Run: python3 -m unittest discover -s tests/qutebrowser-workspaces -p 'test_*.py'
"""

import json
import os
import stat
import sys
import tempfile
import unittest

PLUGIN = os.path.join(os.path.dirname(__file__), "..", "..", "modules",
                      "home-manager", "apps", "qutebrowser", "workspaces",
                      "plugin")
sys.path.insert(0, os.path.abspath(PLUGIN))

import route  # noqa: E402
from model import Store  # noqa: E402


class ParseTest(unittest.TestCase):

    def test_ways(self):
        self.assertEqual(route.parse("tor"), "tor")
        self.assertEqual(route.parse(" Tor "), "tor")
        self.assertEqual(route.parse("vpn:se-1"), "vpn:se-1")
        self.assertEqual(route.parse("vpn se 1"), "vpn:se 1")
        self.assertEqual(route.parse("VPN:Home"), "vpn:Home")
        for off in ("off", "", "direct", "none"):
            self.assertEqual(route.parse(off), "direct")

    def test_bad(self):
        for bad in ("vpn:", "vpn:../x", "vpn:.hidden", "vpn:a;;b", "socks", "vpn:a/b"):
            with self.assertRaises(route.RouteError, msg=bad):
                route.parse(bad)

    def test_words(self):
        self.assertEqual(route.kind("vpn:x"), "vpn")
        self.assertEqual(route.kind("tor"), "tor")
        self.assertEqual(route.kind("direct"), "direct")
        self.assertEqual(route.vpn_name("vpn:x y"), "x y")
        self.assertIsNone(route.vpn_name("tor"))
        self.assertEqual(route.describe("vpn:x"), "the VPN x")
        self.assertEqual(route.short("vpn:x"), "VPN x")
        self.assertEqual(route.describe("tor"), "Tor")

    def test_dns(self):
        self.assertEqual(route.parse("dns"), "dns")
        self.assertEqual(route.parse(" DNS "), "dns")
        self.assertEqual(route.kind("dns"), "dns")
        self.assertEqual(route.describe("dns"), "custom DNS")
        self.assertEqual(route.short("dns"), "Custom DNS")
        for way in ("tor", "vpn:x"):
            self.assertTrue(route.hides(way), way)
        for way in ("dns", "direct", None):
            self.assertFalse(route.hides(way), way)   # custom DNS keeps WebRTC

    def test_vpn_names(self):
        with tempfile.TemporaryDirectory() as folder:
            for name in ("b.ovpn", "A.ovpn", "a.auth", ".hidden.ovpn", "c;d.ovpn", "notes.txt"):
                with open(os.path.join(folder, name), "w") as f:
                    f.write("x")
            os.mkdir(os.path.join(folder, "dir.ovpn"))
            self.assertEqual(route.vpn_names(folder), ["A", "b"])
        self.assertEqual(route.vpn_names("/nonexistent/folder"), [])


class RoutesTest(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.data = os.path.join(self.tmp.name, "data")
        self.run = os.path.join(self.tmp.name, "run")
        self.ovpn = os.path.join(self.tmp.name, "ovpn")
        for folder in (self.data, self.ovpn):
            os.mkdir(folder)
        with open(os.path.join(self.ovpn, "se.ovpn"), "w") as f:
            f.write("client\n")

    def tearDown(self):
        self.tmp.cleanup()

    def routes(self):
        return route.Routes({"port": 9911, "ovpn_folder": self.ovpn,
                             "runtime_dir": self.run}, self.data)

    def state(self):
        with open(os.path.join(self.run, "state.json")) as f:
            return json.load(f)

    def test_off(self):
        routes = route.Routes(None, self.data)
        self.assertFalse(routes.enabled)
        self.assertEqual(routes.all, "direct")
        with self.assertRaises(route.RouteError):
            routes.check("tor")

    def test_all_is_kept(self):
        routes = self.routes()
        self.assertEqual(routes.all, "direct")
        routes.set_all("vpn:se")
        self.assertEqual(self.state()["all"], "vpn:se")
        self.assertEqual(self.routes().all, "vpn:se")       # the next start
        with open(os.path.join(self.data, "matrix-route.json"), "w") as f:
            f.write("{broken")
        self.assertEqual(self.routes().all, "direct")

    def test_check(self):
        routes = self.routes()
        routes.check("vpn:se")
        routes.check("tor")
        with self.assertRaises(route.RouteError):
            routes.check("vpn:nope")

    def test_containers(self):
        routes = self.routes()
        routes.claim(-3, "tor")
        routes.claim(-4, "vpn:se")
        self.assertEqual(routes.of(-3), "tor")
        self.assertIsNone(routes.of(-5))
        self.assertIsNone(routes.of(2))
        self.assertIsNone(routes.of(0))
        self.assertEqual(routes.reserved(), {3, 4})
        routes.set_all("tor")
        self.assertEqual(routes.effective(-4), "vpn:se")
        self.assertEqual(routes.effective(-5), "tor")
        with self.assertRaises(route.RouteError):
            routes.claim(2, "tor")
        with self.assertRaises(route.RouteError):
            routes.claim(-6, "direct")

    def test_users(self):
        routes = self.routes()
        routes.claim(-2, "tor")
        routes.claim(-3, "vpn:my vpn")
        self.assertEqual(routes.user(-2), f"tor.{routes.nonce}-2")
        self.assertEqual(routes.user(-3), "vpn.my%20vpn")
        self.assertEqual(routes.user(-7), "all.c-7")
        self.assertEqual(routes.user(4), "all.c4")
        self.assertEqual(routes.user(0), "all.default")
        self.assertEqual(routes.user(0, private=True), "all.private")
        self.assertNotIn(":", routes.user(-3))

    def test_dns(self):
        routes = self.routes()
        routes.check("dns")
        routes.claim(-4, "dns")
        self.assertEqual(routes.user(-4), "dns.c-4")
        self.assertEqual(routes.state("dns"), ("up", "", None))   # nothing to start
        self.assertEqual(routes.hosts_file, os.path.join(self.data, "matrix-hosts"))
        self.assertEqual(route.hosts_entries(routes.hosts_file), 0)
        with open(routes.hosts_file, "w") as f:
            f.write("# mine\n203.0.113.7 a.example www.a.example\n::1 b.example  # v6\nnonsense\n")
        self.assertEqual(route.hosts_entries(routes.hosts_file), 3)
        given = route.Routes({"port": 9911, "hosts_file": "~/elsewhere"}, self.data)
        self.assertEqual(given.hosts_file, os.path.expanduser("~/elsewhere"))

    def test_secret(self):
        routes = self.routes()
        first = routes.secret()
        self.assertGreater(len(first), 20)
        self.assertEqual(routes.secret(), first)
        self.assertEqual(self.routes().secret(), first)
        mode = stat.S_IMODE(os.stat(os.path.join(self.run, "secret")).st_mode)
        self.assertEqual(mode, 0o600)
        self.assertEqual(stat.S_IMODE(os.stat(self.run).st_mode), 0o700)

    def test_login_gives_up(self):
        routes = self.routes()
        answers = [routes.login("p", 0) for _ in range(8)]
        self.assertEqual(answers[0], ("all.default", routes.secret()))
        self.assertIs(answers[-1], False)
        self.assertEqual(routes.login("other", -1)[0], "all.c-1")

    def test_state(self):
        routes = self.routes()
        routes.write_state(wanted=["tor", "direct", "vpn:se", "tor"])
        self.assertEqual(self.state()["wanted"], ["tor", "vpn:se"])
        mtime = os.stat(os.path.join(self.run, "state.json")).st_mtime_ns
        routes.write_state(wanted=["vpn:se", "tor"])        # the same: not written
        self.assertEqual(os.stat(os.path.join(self.run, "state.json")).st_mtime_ns, mtime)
        routes.set_all("tor")
        self.assertEqual(self.state(), {"all": "tor", "wanted": ["tor", "vpn:se"],
                                        "pid": os.getpid()})

    def test_status(self):
        routes = self.routes()
        self.assertEqual(routes.state("vpn:se")[0], "stopped")
        self.assertEqual(routes.state("direct")[0], "up")
        os.makedirs(self.run, exist_ok=True)       # the proxy makes it
        with open(os.path.join(self.run, "status.json"), "w") as f:
            json.dump({"tor": {"state": "starting", "progress": 45, "error": ""},
                       "vpn": {"se": {"state": "failed", "error": "AUTH_FAILED"}}}, f)
        self.assertEqual(routes.state("tor"), ("starting", "", 45))
        self.assertEqual(routes.state("vpn:se"), ("failed", "AUTH_FAILED", None))
        self.assertEqual(routes.state("vpn:other")[0], "stopped")


class ModelRouteTest(unittest.TestCase):

    def test_kept_in_the_file(self):
        store = Store.new()
        space = store.spaces[0].uuid
        tor = store.add_tab(space, entries=[{"url": "https://a.example", "title": "a"}],
                            container=-2)
        tor.route = "tor"
        vpn = store.add_tab(space, entries=[{"url": "https://b.example", "title": "b"}],
                            container=-3)
        vpn.route = "vpn:se 1"
        plain = store.add_tab(space, entries=[{"url": "https://c.example", "title": "c"}])
        dns = store.add_tab(space, entries=[{"url": "https://d.example", "title": "d"}],
                            container=-4)
        dns.route = "dns"
        data = store.to_json()
        again = Store.from_json(json.loads(json.dumps(data)))
        self.assertEqual(again.tabs[dns.id].route, "dns")
        self.assertEqual(again.tabs[tor.id].route, "tor")
        self.assertEqual(again.tabs[tor.id].container, -2)
        self.assertEqual(again.tabs[vpn.id].route, "vpn:se 1")
        self.assertIsNone(again.tabs[plain.id].route)
        self.assertNotIn("qutebrowserRoute", again.tabs[plain.id].extra)

    def test_broken_route_dropped(self):
        store = Store.new()
        tab = store.add_tab(store.spaces[0].uuid,
                            entries=[{"url": "https://a.example", "title": "a"}])
        data = store.to_json()
        for bad in ("socks", "vpn:", "vpn:a/b", 3, None):
            data["tabs"][0]["qutebrowserRoute"] = bad
            self.assertIsNone(Store.from_json(data).tabs[tab.id].route, bad)


if __name__ == "__main__":
    unittest.main()
