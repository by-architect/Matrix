"""Tests for matrix-hosts (modules/home-manager/apps/qutebrowser/routes/hosts.py):
the custom DNS entries the runner adds, removes and lists.

Run: python3 -m unittest discover -s tests/qutebrowser-routes -p 'test_*.py'
"""

import importlib.util
import json
import os
import sys
import tempfile
import unittest

ROUTES = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "modules",
                                      "home-manager", "apps", "qutebrowser", "routes"))


def _load():
    spec = importlib.util.spec_from_file_location("hosts", os.path.join(ROUTES, "hosts.py"))
    module = importlib.util.module_from_spec(spec)
    sys.modules["hosts"] = module
    spec.loader.exec_module(module)
    return module


hosts = _load()
proxy_spec = importlib.util.spec_from_file_location("proxy_for_hosts", os.path.join(ROUTES, "proxy.py"))
proxy = importlib.util.module_from_spec(proxy_spec)
proxy_spec.loader.exec_module(proxy)


class NamesTest(unittest.TestCase):

    def test_names(self):
        self.assertEqual(hosts.name_of("Example.COM."), "example.com")
        self.assertEqual(hosts.name_of("*.Example.com"), "*.example.com")
        self.assertEqual(hosts.name_of("https://x.example:8443/path?q"), "x.example")
        self.assertEqual(hosts.name_of("bücher.de"), "xn--bcher-kva.de")
        self.assertEqual(hosts.name_of("localhost"), "localhost")
        for bad in ("203.0.113.7", "bad name", "-x.example", "x..example", "*.", "a" * 64 + ".example", ""):
            self.assertIsNone(hosts.name_of(bad), bad)

    def test_addresses(self):
        self.assertEqual(hosts.address_of("203.0.113.7"), "203.0.113.7")
        self.assertEqual(hosts.address_of("[2001:DB8::1]"), "2001:db8::1")
        self.assertIsNone(hosts.address_of("example.com"))
        self.assertIsNone(hosts.address_of("300.1.1.1"))

    def test_entry(self):
        self.assertEqual(hosts.parse_entry("203.0.113.7 a.example b.example"),
                         ("203.0.113.7", ["a.example", "b.example"]))
        self.assertEqual(hosts.parse_entry("a.example, 203.0.113.7"), ("203.0.113.7", ["a.example"]))
        self.assertEqual(hosts.parse_entry("203.0.113.7", "site.example"), ("203.0.113.7", ["site.example"]))
        self.assertEqual(hosts.parse_entry("[2001:db8::1] v6.example v6.example"),
                         ("2001:db8::1", ["v6.example"]))
        for bad, here in (("203.0.113.7", ""), ("a.example", ""), ("1.1.1.1 2.2.2.2 a.example", ""),
                          ("203.0.113.7 bad!name", "x.example"), ("", "x.example")):
            with self.assertRaises(ValueError, msg=bad):
                hosts.parse_entry(bad, here)


class FileTest(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        hosts.HOSTS = os.path.join(self.tmp.name, "data", "matrix-hosts")
        self.fifo = os.path.join(self.tmp.name, "fifo")
        os.environ["QUTE_FIFO"] = self.fifo
        os.environ["QUTE_URL"] = "https://shown.example/page"

    def tearDown(self):
        self.tmp.cleanup()
        os.environ.pop("QUTE_FIFO", None)
        os.environ.pop("QUTE_URL", None)

    def said(self):
        with open(self.fifo) as f:
            line = f.read().strip()
        kind, _, text = line.partition(" ")
        return kind, json.loads(text)

    def text(self):
        with open(hosts.HOSTS) as f:
            return f.read()

    def test_add_and_replace(self):
        self.assertEqual(hosts.add("203.0.113.7 a.example b.example"), 0)
        self.assertEqual(self.said()[0], "message-info")
        self.assertIn("a.example b.example → 203.0.113.7", self.said()[1])
        self.assertEqual(hosts.add("203.0.113.8"), 0)        # an address alone: the tab's site
        self.assertEqual(hosts.add("198.51.100.1 b.example"), 0)   # b moves, a stays
        found = [(address, name) for _, address, name in hosts.entries(self.text().splitlines())]
        self.assertEqual(found, [("203.0.113.7", "a.example"), ("203.0.113.8", "shown.example"),
                                 ("198.51.100.1", "b.example")])
        # proxy.py reads the file the same way.
        self.assertEqual(proxy.parse_hosts(self.text()), {
            "a.example": "203.0.113.7", "shown.example": "203.0.113.8", "b.example": "198.51.100.1"})
        self.assertEqual(oct(os.stat(hosts.HOSTS).st_mode & 0o777), "0o644")

    def test_bad_entry(self):
        self.assertEqual(hosts.add("nonsense"), 1)
        self.assertEqual(self.said()[0], "message-error")
        self.assertFalse(os.path.exists(hosts.HOSTS))

    def test_remove_keeps_the_rest(self):
        os.makedirs(os.path.dirname(hosts.HOSTS))
        with open(hosts.HOSTS, "w") as f:
            f.write("# mine\n10.0.0.1 a.example b.example  # two\nnot an entry\n10.0.0.2 c.example\n")
        self.assertEqual(hosts.remove(1), 0)          # b.example
        self.assertIn("b.example → 10.0.0.1 is gone", self.said()[1])
        self.assertEqual(self.text(), "# mine\n10.0.0.1\ta.example  # two\nnot an entry\n10.0.0.2 c.example\n")
        self.assertEqual(hosts.remove(1), 0)          # c.example: its line goes
        self.assertEqual(self.text(), "# mine\n10.0.0.1\ta.example  # two\nnot an entry\n")

    def test_list(self):
        self.assertEqual(hosts.show(), 0)
        self.assertIn("no entry yet", self.said()[1])
        hosts.add("10.0.0.1 a.example")
        self.assertEqual(hosts.show(), 0)
        self.assertEqual(self.said()[1], "Custom DNS: a.example → 10.0.0.1")


if __name__ == "__main__":
    unittest.main()
