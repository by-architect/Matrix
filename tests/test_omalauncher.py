"""Offline Home widget checks with Nextcloud's real iCalendar code."""

import asyncio
from hashlib import sha256
from pathlib import Path
import socket
import ssl
from types import SimpleNamespace
import tomllib
import sys
import tempfile
import unittest
from unittest.mock import AsyncMock, Mock, patch

modules = Path(__file__).resolve().parents[1] / "modules"
sys.path[:0] = [str(modules / "android/apps/omalauncher"), str(modules / "server/nextcloud")]
import home
previous_http = sys.modules.setdefault("aiohttp", Mock())
try:
    import nextcloud_api as dav
    from tasks import Tasks, Changed, key
    import bridge
    import shell
finally:
    if isinstance(previous_http, Mock):
        del sys.modules["aiohttp"]

HOME = "/remote.php/dav/calendars/example/"
FIRST = HOME + "one/"
SECOND = HOME + "two/"


app = modules / "android/apps/omalauncher"


class HomeTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.layout = self.root / "files/home/layout.toml"
        self.layout.parent.mkdir(parents=True)
        self.widgets = self.root / "files/widgets"
        self.widgets.mkdir()
        self.layout.write_bytes(b"original")

    def test_install_and_restore(self):
        for name in home.STOCK:
            (self.widgets / name).write_text(name)
        stock = self.widgets / "drawer.owl"
        stock.write_bytes(b"drawer")
        widget = self.widgets / "logos.owl"
        home.install(b"first", b"tasks", self.root)
        self.assertEqual(widget.read_bytes(), b"first")
        self.assertEqual(widget.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.layout.read_bytes(), b"tasks")
        inode = self.layout.stat().st_ino
        home.install(b"second", b"tasks", self.root)
        self.assertEqual(inode, self.layout.stat().st_ino)
        self.assertEqual(widget.read_bytes(), b"second")
        self.assertEqual(sorted(p.name for p in self.widgets.glob("*.owl")), ["drawer.owl", "logos.owl"])
        home.restore(self.root)
        self.assertEqual(self.layout.read_bytes(), b"original")
        self.assertEqual(stock.read_bytes(), b"drawer")
        self.assertFalse(widget.exists())
        for name in home.STOCK:
            self.assertEqual((self.widgets / name).read_text(), name)

    def test_one_tile(self):
        layout = tomllib.loads((app / "layout.toml").read_text())
        page, = layout["page"]
        tile, = page["tiles"]
        self.assertEqual(tile["widget"], "logos.owl")
        self.assertEqual(tile["w"], layout["columns"])
        widget = (app / "logos.owl").read_bytes()
        self.assertNotIn(b"cmd(", widget)
        self.assertNotIn(b"Terminal", widget)
        with self.assertRaises(ValueError):
            home.render(widget, b'bad "inject"')

    def test_no_symlink_writes(self):
        (self.widgets / "logos.owl").symlink_to(self.layout)
        with self.assertRaises(OSError):
            home.install(b"widget", b"tasks", self.root)
        self.assertEqual(self.layout.read_bytes(), b"original")
        self.widgets.rename(self.root / "elsewhere")
        self.widgets.symlink_to(self.root / "elsewhere")
        with self.assertRaises(OSError):
            home.install(b"widget", b"tasks", self.root)
        self.assertEqual(self.layout.read_bytes(), b"original")


class PairingTest(unittest.IsolatedAsyncioTestCase):
    async def test_pinned_certificate_and_pair_survive_restart(self):
        state = Path(self.enterContext(tempfile.TemporaryDirectory()))
        server, token = bridge.pairing(state)
        self.assertEqual(bridge.pairing(state)[1], token)
        client = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        client.load_verify_locations(cafile=str(state / "local.pem"))
        left, right = socket.socketpair()
        with server.wrap_socket(left, server_side=True, do_handshake_on_connect=False) as a, \
                client.wrap_socket(right, server_hostname="127.0.0.1", do_handshake_on_connect=False) as b:
            a.settimeout(3)
            b.settimeout(3)
            await asyncio.gather(asyncio.to_thread(a.do_handshake), asyncio.to_thread(b.do_handshake))
            fingerprint = sha256(b.getpeercert(binary_form=True)).hexdigest()
        widget = home.render((app / "logos.owl").read_bytes(), (state / "pair").read_bytes()).decode()
        self.assertNotIn("@PIN@", widget)
        self.assertEqual(widget.count(fingerprint), widget.count("https://127.0.0.1:18761/tasks"))
        self.assertIn("Bearer " + token, widget)


class WidgetTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.cloud = dav.Nextcloud(None, "https://example.invalid", "example", "")
        self.lists = [
            dict(href=FIRST, name="Work", components=["VTODO"], writable=True, ctag="1"),
            dict(href=SECOND, name="Work", components=["VTODO"], writable=False, ctag="1"),
            dict(href=HOME + "events/", name="Events", components=["VEVENT"], writable=True),
        ]
        self.cloud.calendars = AsyncMock(return_value=self.lists)
        self.items = {}
        self.cloud.calendar_query = AsyncMock(side_effect=self.query)
        self.cloud.request = AsyncMock(side_effect=self.write)
        self.tasks = Tasks(self.cloud)
        self.first = key(FIRST)
        await self.tasks.view()

    def query(self, folder, kind):
        self.assertEqual(kind, "VTODO")
        return [obj.copy() for href, obj in self.items.items() if href.startswith(folder)]

    def write(self, method, href, *, headers, body=None):
        self.assertTrue(href.startswith(FIRST))
        if href in self.items:
            if headers["If-Match"] != self.items[href]["etag"]:
                raise dav.NextcloudError("Concurrent change", 412)
        else:
            self.assertEqual(headers["If-None-Match"], "*")
        if method == "DELETE":
            del self.items[href]
        else:
            self.assertEqual(method, "PUT")
            self.items[href] = dict(href=href, ics=body, etag='"v1"')
        return 204, {}, ""

    async def item(self):
        task, = (await self.tasks.view(self.first))["tasks"]
        return task

    async def test_lifecycle(self):
        await self.tasks.change(self.first, "add", title="Bring milk, tea; 🍵")
        task = await self.item()
        self.assertEqual(task["title"], "Bring milk, tea; 🍵")
        self.assertFalse(task["done"])
        obj, = self.items.values()
        obj["ics"] = obj["ics"].replace("END:VTODO", "X-TEST:keep\r\nDUE;VALUE=DATE:20270201\r\nEND:VTODO")
        obj["etag"] = '"v2"'
        self.lists[0]["ctag"] = "2"
        updated = await self.item()
        with self.assertRaises(Changed):
            await self.tasks.change(self.first, "edit", task["id"], "Stale")
        await self.tasks.change(self.first, "edit", updated["id"], "Deliver tea")
        task = await self.item()
        self.assertEqual(task["title"], "Deliver tea")
        await self.tasks.change(self.first, "complete", task["id"])
        task = await self.item()
        self.assertTrue(task["done"])
        await self.tasks.change(self.first, "reopen", task["id"])
        task = await self.item()
        self.assertFalse(task["done"])
        data = next(iter(self.items.values()))["ics"]
        self.assertIn("X-TEST:keep", data)
        self.assertIn("DUE;VALUE=DATE:20270201", data)
        await self.tasks.change(self.first, "delete", task["id"])
        self.assertFalse(self.items)

    async def test_switch_lists_and_poll(self):
        view = await self.tasks.view()
        self.assertEqual([c["id"] for c in view["lists"]], [self.first, key(SECOND)])
        self.cloud.calendar_query.assert_awaited_once()
        view = await self.tasks.view(key(SECOND))
        self.cloud.calendar_query.assert_awaited_with(SECOND, "VTODO")
        self.assertFalse(view["writable"])
        with self.assertRaises(PermissionError):
            await self.tasks.change(key(SECOND), "add", title="new")
        with self.assertRaises(Changed):
            await self.tasks.change(self.first, "add", title="wrong list")
        self.lists.clear()
        self.assertFalse((await self.tasks.view())["lists"])
        self.cloud.request.assert_not_awaited()

    async def test_concurrent_change_and_invalid_input(self):
        for title in ("", "  ", "line\rSTATUS:COMPLETED", "x" * 1025):
            with self.assertRaises(ValueError):
                await self.tasks.change(self.first, "add", title=title)
        await self.tasks.change(self.first, "add", title="Testing")
        task = await self.item()
        obj, = self.items.values()
        obj["etag"] = '"server"'
        for action in ("complete", "delete"):
            with self.assertRaises(dav.NextcloudError):
                await self.tasks.change(self.first, action, task["id"])
        obj["etag"] = None
        task = await self.item()
        self.assertFalse(task["editable"])
        with self.assertRaises(PermissionError):
            await self.tasks.change(self.first, "delete", task["id"])

    async def test_shell_and_http_share_permissions(self):
        web = SimpleNamespace(HTTPForbidden=PermissionError, HTTPBadRequest=ValueError,
                              HTTPConflict=Changed, json_response=lambda data, headers: data)
        self.enterContext(patch.object(bridge, "web", web))
        handle = bridge.endpoint(self.tasks, "local")
        request = SimpleNamespace(method="GET", headers={}, query={})
        with self.assertRaises(PermissionError):
            await handle(request)
        request.headers["Authorization"] = "Bearer local"
        view = await handle(request)
        self.assertEqual(view["selected"], self.first)
        request.method = "POST"
        request.json = AsyncMock(return_value=dict(list=self.first, action="add", title="Sample"))
        self.assertTrue((await handle(request))["saved"])
        args = SimpleNamespace(action="list", list=self.first)
        item, = (await shell.run(Tasks(self.cloud), args))["tasks"]
        self.assertEqual(item["title"], "Sample")
        request.json.return_value = dict(list=self.first, action="delete", id="stale")
        with self.assertRaises(Changed):
            await handle(request)
        request.json.return_value = dict(list=self.first, action="delete", id=[])
        with self.assertRaises(ValueError):
            await handle(request)

    async def test_no_arbitrary_targets(self):
        for href in ("https://example.invalid/", HOME + "%2e%2e/", HOME + "a%2Fb/", HOME + "a/b/"):
            self.lists.append(dict(href=href, name="Invalid", components=["VTODO"], writable=True))
        self.assertEqual(len(await self.tasks.lists()), 2)
        for href in (FIRST + "../file.ics", FIRST + "%2Ffile.ics", "https://example.invalid/task.ics"):
            with self.assertRaises(Changed):
                await self.tasks.change(self.first, "delete", href)
        self.cloud.request.assert_not_awaited()


if __name__ == "__main__":
    unittest.main()
