"""Offline Home widget checks with Nextcloud's real iCalendar code."""

import asyncio
from hashlib import sha256
from pathlib import Path
import re
import socket
import sqlite3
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
import dial
previous_http = sys.modules.setdefault("aiohttp", Mock())
try:
    import nextcloud_api as dav
    from tasks import Tasks, Changed, key
    import bridge
    import calls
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
        self.style = self.root / "files/style/style.toml"
        self.style.parent.mkdir()
        self.style.write_text('version = 1\n[home]\nhome-page = 0\ncolumns = 6\n[bar]\nsize = 32\n')
        self.enterContext(patch.object(home.time, "sleep"))

    def install(self, tasks=b"tasks"):
        home.install(tasks, (app / home.APPS).read_bytes(), (app / home.SEARCH).read_bytes(),
                     (app / home.LAYOUT).read_bytes(),
                     (app / home.STYLE).read_bytes(), self.root)

    def test_install_and_restore(self):
        for name in home.STOCK:
            (self.widgets / name).write_text(name)
        stock = self.widgets / "drawer.owl"
        stock.write_bytes(b"drawer")
        widget = self.widgets / "logos.owl"
        self.install(b"first")
        self.assertEqual(widget.read_bytes(), b"first")
        self.assertEqual(widget.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.layout.read_bytes(), (app / home.LAYOUT).read_bytes())
        self.assertEqual((self.widgets / home.APPS).read_bytes(), (app / home.APPS).read_bytes())
        inode = self.layout.stat().st_ino
        self.install(b"second")
        self.assertEqual(inode, self.layout.stat().st_ino)
        self.assertEqual(widget.read_bytes(), b"second")
        self.assertEqual(sorted(p.name for p in self.widgets.glob("*.owl")),
                         ["drawer.owl", "logos-apps.owl", "logos-search.owl", "logos.owl"])
        home.restore(self.root)
        self.assertEqual(self.layout.read_bytes(), b"original")
        self.assertEqual(stock.read_bytes(), b"drawer")
        self.assertFalse(widget.exists())
        self.assertFalse((self.widgets / home.APPS).exists())
        self.assertFalse((self.widgets / home.SEARCH).exists())
        for name in home.STOCK:
            self.assertEqual((self.widgets / name).read_text(), name)

    def test_upgrade_from_tasks_only_and_preserve_other_style_changes(self):
        (self.layout.parent / home.BACKUP).write_bytes(b"before tasks")
        (self.widgets / home.TASKS).write_bytes(b"old tasks tile")
        self.install()
        style = tomllib.loads(self.style.read_text())
        self.assertEqual(style["home"], {"home-page": -1, "empty-page-left": False,
                                         "empty-page-right": False, "recent-apps": False, "columns": 6})
        self.style.write_text(self.style.read_text().replace("size = 32", "size = 40"))
        self.install()
        home.restore(self.root)
        self.assertEqual(self.layout.read_bytes(), b"before tasks")
        style = tomllib.loads(self.style.read_text())
        self.assertEqual(style["home"], {"home-page": 0, "columns": 6})
        self.assertEqual(style["bar"]["size"], 40)

    def test_original_style_without_home_section(self):
        original = b'version = 1\n# keep this comment\n[bar]\nsize = 22\n'
        self.style.write_bytes(original)
        self.install()
        self.assertEqual(tomllib.loads(self.style.read_text())["home"]["home-page"], -1)
        home.restore(self.root)
        self.assertEqual(self.style.read_bytes(), original)

    def test_upgrade_from_tiles_and_restore_swipe(self):
        (self.layout.parent / home.BACKUP).write_bytes(b"before tiles")
        (self.style.parent / home.STYLE_BACKUP).write_bytes(self.style.read_bytes())
        self.style.write_text(self.style.read_text() +
                              '[gestures]\nswipe-up = "OldDrawer.owl"\nswipe-down = "notifications"\n')
        (self.widgets / home.APPS).write_bytes(b"old tile")
        self.install()
        self.assertEqual(tomllib.loads(self.style.read_text())["gestures"],
                         {"swipe-up": "none", "swipe-down": "notifications"})
        self.style.write_text(self.style.read_text().replace("notifications", "quick-settings"))
        self.install()
        home.restore(self.root)
        self.assertEqual(tomllib.loads(self.style.read_text())["gestures"],
                         {"swipe-up": "OldDrawer.owl", "swipe-down": "quick-settings"})

    def test_upgrade_from_full_screen_preserves_the_original_gesture(self):
        original = self.style.read_bytes() + b'[gestures]\nswipe-up = "Before.owl"\n'
        (self.layout.parent / home.BACKUP).write_bytes(b"original layout")
        (self.style.parent / home.STYLE_BACKUP).write_bytes(original)
        (self.style.parent / home.FACE_BACKUP).write_bytes(original)
        self.style.write_bytes(b'[home]\nhome-page = -1\n[gestures]\nswipe-up = "none"\n')
        (self.widgets / home.APPS).write_text('face "Apps" {}')
        blank = self.widgets / "logos-blank.owl"
        blank.write_bytes(b"old wallpaper")
        self.install()
        self.install()
        self.assertFalse(blank.exists())
        self.assertEqual((self.widgets / ".removed/logos" / blank.name).read_bytes(), b"old wallpaper")
        self.assertTrue((self.widgets / home.APPS).read_text().startswith('face "Apps"'))
        self.assertEqual((self.widgets / home.SEARCH).read_bytes(), (app / home.SEARCH).read_bytes())
        self.assertEqual(tomllib.loads(self.style.read_text())["gestures"]["swipe-up"], "none")
        home.restore(self.root)
        self.assertEqual(tomllib.loads(self.style.read_text())["gestures"]["swipe-up"], "Before.owl")
        self.assertFalse((self.widgets / home.SEARCH).exists())
        self.assertFalse(blank.exists())

    def test_upgrade_from_swipe_up_search_and_restore_recents(self):
        original = self.style.read_bytes() + b'[gestures]\nswipe-up = "drawer.owl"\n'
        (self.layout.parent / home.BACKUP).write_bytes(b"original layout")
        (self.style.parent / home.STYLE_BACKUP).write_bytes(original)
        (self.style.parent / home.SEARCH_BACKUP).write_bytes(original)
        self.style.write_text('[home]\nhome-page = 1\nempty-page-right = true\nrecent-apps = true\n'
                              '[gestures]\nswipe-up = "logos-search.owl"\nswipe-down = "notifications"\n')
        (self.widgets / home.APPS).write_text('widget "Apps" {}')
        (self.widgets / home.SEARCH).write_text('panel "Logos search" {}')
        self.install()
        self.install()
        style = tomllib.loads(self.style.read_text())
        self.assertFalse(style["home"]["recent-apps"])
        self.assertEqual(style["gestures"]["swipe-up"], "none")
        for name in (home.APPS, home.SEARCH):
            self.assertTrue((self.widgets / name).read_text().startswith("face "))
        home.restore(self.root)
        style = tomllib.loads(self.style.read_text())
        self.assertEqual(style["home"], {"home-page": 0, "recent-apps": True})
        self.assertEqual(style["gestures"], {"swipe-up": "drawer.owl", "swipe-down": "notifications"})
        self.assertFalse((self.style.parent / home.RECENTS_BACKUP).exists())

    def test_leave_an_existing_search_file_alone(self):
        (self.widgets / home.SEARCH).write_bytes(b"mine")
        with self.assertRaises(FileExistsError):
            self.install()
        home.restore(self.root)
        self.assertEqual((self.widgets / home.SEARCH).read_bytes(), b"mine")

    def test_unmanaged_apps_widget_is_preserved_on_upgrade(self):
        (self.layout.parent / home.BACKUP).write_bytes(b"before tasks")
        (self.widgets / home.APPS).write_bytes(b"mine")
        with self.assertRaises(FileExistsError):
            self.install()
        home.restore(self.root)
        self.assertEqual((self.widgets / home.APPS).read_bytes(), b"mine")

    def test_tasks_face_left_of_apps(self):
        layout = tomllib.loads((app / "layout.toml").read_text())
        self.assertEqual(layout["page"], [{"face": f} for f in (home.TASKS, home.APPS, home.SEARCH)])
        style = tomllib.loads((app / home.STYLE).read_text())
        self.assertEqual(style["home"]["home-page"], -1)
        self.assertFalse(style["home"]["recent-apps"])
        self.assertEqual(style["gestures"]["swipe-up"], "none")
        tile = (app / home.APPS).read_text()
        self.assertTrue(tile.startswith('face "Apps"'))
        self.assertIn("page: -1", tile)
        self.assertIn("tileOpacity", tile)
        self.assertIn("4 / 6", tile)
        for action in ("Input", "android.calls", "post(", "@TOKEN@"):
            self.assertNotIn(action, tile)
        widget = (app / "logos.owl").read_bytes()
        self.assertTrue(widget.startswith(b'face "Nextcloud Tasks"'))
        self.assertIn(b"page: -2", widget)
        self.assertIn(b"screenInset", widget)
        self.assertNotIn(b"minSize:", widget)
        self.assertNotIn(b"cmd(", widget)
        self.assertNotIn(b"Terminal", widget)
        with self.assertRaises(ValueError):
            home.render(widget, b'bad "inject"')

    def test_right_page_focus_and_direct_call(self):
        panel = (app / home.SEARCH).read_text()
        self.assertTrue(panel.startswith('face "Search"'))
        self.assertIn("page: 0", panel)
        frame = panel.split("every frame {")[1].split("on reply")[0]
        self.assertIn("screen()", frame)
        self.assertNotIn("post(", frame)
        self.assertNotIn("focus:", panel.split("  screen {")[0])
        self.assertIn("focus: true", panel.split("  screen {")[1])
        for action in ('ask(', 'speech(', 'launcher(', 'run(', 'calls(', 'url(', ' persist', 'take(50)', 'chosen'):
            self.assertNotIn(action, panel)
        self.assertIn('startsWith(lower(queryText), "call ")', panel)
        self.assertIn("android.calls", panel)
        self.assertIn('needle == "" ? contacts', panel)
        for offset in range(1000, 5000, 1000):
            self.assertIn(f"drop(matches, {offset})", panel)
        self.assertIn("rank(contacts, needle)", panel)
        self.assertIn('let best = needle == "" ? null : matches[0]', panel)
        self.assertIn("rank(drawer.apps", panel)
        submit = panel.split("onSubmit:")[1]
        self.assertIn('value == queryText && needle != "" && !pending', submit)
        self.assertIn('"call ${tick} ${best.contact} ${number}"', submit)
        self.assertNotIn("check ", submit)
        self.assertIn('"call ${tick} ${person.contact} ${n}"', panel.split("onTap:")[1])
        check = panel.split('text: "Test only"')[1].split("onSubmit:")[0]
        self.assertIn('"check ${tick} ${best.contact} ${number}"', check)
        self.assertNotIn('"call ', check)
        self.assertIn('notice = "Ready. No call placed."', panel)

    def test_app_rows(self):
        widget = (app / home.APPS).read_text()
        self.assertIn("androidApp(entry.id)", widget)
        self.assertIn("columns: 6", widget)
        rows = re.findall(r'\[([^\[\]]*id:.*?)\]', widget, re.S)
        self.assertEqual([re.findall(r'id: "([^"]+)"', row) for row in rows], [
            ["com.aurora.store", "org.fdroid.fdroid", "com.machiav3lli.fdroid",
             "dev.nixup.manager", "io.github.muntashirakon.AppManager", "com.byarchitect.operator"],
            ["com.byarchitect.dejavu", "im.vector.app", "io.element.android.x"],
            ["com.onlyoffice.documents", "com.nextcloud.client", "app.rufin.rufin", "com.byarchitect.linkstow"],
        ])

    def test_no_symlink_writes(self):
        (self.widgets / "logos.owl").symlink_to(self.layout)
        with self.assertRaises(OSError):
            self.install()
        self.assertEqual(self.layout.read_bytes(), b"original")
        self.widgets.rename(self.root / "elsewhere")
        self.widgets.symlink_to(self.root / "elsewhere")
        with self.assertRaises(OSError):
            self.install()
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

    async def test_call_pair_is_separate_from_tasks(self):
        state = Path(self.enterContext(tempfile.TemporaryDirectory()))
        other = Path(self.enterContext(tempfile.TemporaryDirectory()))
        _, token = bridge.pairing(state)
        _, tasks = bridge.pairing(other)
        widget = home.render((app / home.SEARCH).read_bytes(), (state / "pair").read_bytes()).decode()
        self.assertNotIn(tasks, widget)
        self.assertIn("Bearer " + token, widget)
        self.assertEqual(widget.count((state / "pair").read_text().split()[0]), 3)


class DialTest(unittest.TestCase):
    request = b"call 1700000000 12 +12025550123"

    def setUp(self):
        path = Path(self.enterContext(tempfile.TemporaryDirectory())) / "contacts2.db"
        self.enterContext(patch.object(dial, "CONTACTS", path))
        db = sqlite3.connect(path)
        db.executescript("""
            CREATE TABLE raw_contacts (_id, contact_id INTEGER, deleted);
            CREATE TABLE data (raw_contact_id, mimetype_id, data1);
            CREATE TABLE mimetypes (_id, mimetype);
            INSERT INTO mimetypes VALUES (1, 'vnd.android.cursor.item/phone_v2'), (2, 'email');
            INSERT INTO raw_contacts VALUES (1, 12, 0), (2, 13, 1);
            INSERT INTO data VALUES (1, 1, '+1 (202) 555-0123'), (1, 1, '00 44 7700 900123'),
              (1, 1, '*21*2025550123#'), (2, 1, '+12025550123'), (1, 2, '2025550123');
        """)
        db.close()
        self.activity = ("  topResumedActivity=ActivityRecord{abc u0 dev.omalauncher/.MainActivity t25}\n"
                         "  KeyguardShowing=false AodShowing=false at display=0\n")
        self.policy = ""
        self.package = ("    User 0: installed=true\n"
                        "      android.permission.READ_CONTACTS: granted=true\n"
                        "      android.permission.CALL_PHONE: granted=true\n")
        clock = self.enterContext(patch.object(dial, "time"))
        clock.time.return_value = 1699999990
        clock.monotonic.return_value = 100
        self.dialer = dial.Dialer()
        clock.time.return_value = 1700000001
        self.commands = []
        self.enterContext(patch.object(dial.subprocess, "run", self.run_command))

    def run_command(self, args, **options):
        self.assertNotIn("shell", options)
        self.assertTrue(options["capture_output"])
        if args == ("/system/bin/dumpsys", "activity", "activities"):
            output = self.activity
        elif args == ("/system/bin/dumpsys", "window", "policy"):
            output = self.policy
        elif args == ("/system/bin/dumpsys", "package", "dev.omalauncher"):
            output = self.package
        else:
            self.commands.append(args)
            output = "example/.Call" if "resolve-activity" in args else "Starting: Intent"
        return SimpleNamespace(stdout=output, stderr="")

    def test_check_only_resolves_then_enter_calls_once(self):
        self.assertEqual(self.dialer.handle(self.request.replace(b"call", b"check")), b"ready")
        intent = ("--user", "0", "-a", "android.intent.action.CALL", "-d")
        self.assertEqual(self.commands, [("/system/bin/cmd", "package", "resolve-activity", "--brief", *intent, "tel:")])
        self.assertEqual(self.dialer.handle(self.request), b"started")
        self.assertEqual(self.commands[-1], ("/system/bin/cmd", "activity", "start-activity", *intent, "tel:+12025550123"))
        self.assertEqual(self.dialer.handle(self.request), b"busy")
        dial.time.monotonic.return_value += 9
        dial.time.time.return_value += 9
        self.assertEqual(self.dialer.handle(self.request), b"expired")
        self.assertEqual(len(self.commands), 2)

    def test_invalid_stale_and_unsaved_numbers_never_dial(self):
        for number in (b"112", b"*21*2025550123#", b"2025550123;99", b"2025550123\n",
                       b"2025550123 -a", b"1234567890123456", b"tel:123456789"):
            self.assertEqual(self.dialer.handle(self.request.replace(b"+12025550123", number)), b"invalid")
        for packet in (b"call 1700000000 12 2025550123", b"call 1700000000 12 +12025550124",
                       b"call 1700000000 13 +12025550123"):
            self.assertEqual(self.dialer.handle(packet), b"contact")
        self.assertTrue(dial.saved_number("12", "+447700900123"))
        for stamp in (b"1699999980", b"1699999995", b"1700000002"):
            self.assertEqual(self.dialer.handle(self.request.replace(b"1700000000", stamp)), b"expired")
        self.assertEqual(dial.Dialer().handle(self.request), b"expired")
        self.assertEqual(self.commands, [])

    def test_unlocked_launcher_and_both_permissions_required(self):
        activity = self.activity
        for self.activity, status in [
            ("", b"unknown"),
            (activity.replace("Showing=false", "Showing=true"), b"locked"),
            (activity.replace("AodShowing=false", "AodShowing=true"), b"locked"),
            (activity.replace("display=0", "display=1"), b"unknown"),
            (activity.replace("u0", "u10"), b"focus"),
            (activity.replace("omalauncher", "other"), b"focus"),
            (activity + "mShowingLockscreen=true", b"locked"),
            (activity.replace("topResumedActivity", "lastPausedActivity"), b"unknown"),
        ]:
            with self.subTest(report=self.activity):
                self.assertEqual(self.dialer.handle(self.request), status)
        self.activity = activity
        package = self.package
        for self.package in ("", package.replace("granted=true", "granted=false"),
                             package.replace("READ_CONTACTS", "READ_CALL_LOG"),
                             package.replace("User 0:", "User 1:")):
            self.assertEqual(self.dialer.handle(self.request), b"permissions")
        self.assertEqual(self.commands, [])

    def test_activity_and_window_policy_formats(self):
        self.activity = "  mResumedActivity: ActivityRecord{abc u0 dev.omalauncher/dev.omalauncher.MainActivity t32}\n"
        self.policy = "  KeyguardServiceDelegate:\n    enabled=true\n    showing=false\n"
        self.assertEqual(dial.foreground(), b"ready")
        self.policy = self.policy.replace("showing=false", "showing=true")
        self.assertEqual(dial.foreground(), b"locked")
        self.activity += "  mKeyguardShowing=true\n  mAodShowing=false\n"
        self.policy = "  KeyguardServiceDelegate\n    showing=false\n"
        self.assertEqual(dial.foreground(), b"locked")
        self.assertEqual(self.commands, [])

    def test_logos_keyguard_and_top_resumed_activity(self):
        display = ("   KeyguardShowing=false AodShowing=false KeyguardGoingAway=false "
                   "DismissalRequested=false  Occluded=false DismissingKeyguardActivity=null "
                   "TurnScreenOnActivity=null at display=")
        report = ("    isKeyguardShowing=false\n    isKeyguardShowing=false\n    mKeyguardShowing=false\n"
                  + display + "0\n" + display + "2\n"
                  "      topResumedActivity=ActivityRecord{123456789 u0 dev.omalauncher/.MainActivity t1234}\n")
        self.activity = report
        self.assertEqual(dial.foreground(), b"ready")
        self.activity = report.replace(display + "2", display.replace("Showing=false", "Showing=true") + "2")
        self.assertEqual(dial.foreground(), b"ready")
        for flag in ("KeyguardShowing", "AodShowing", "KeyguardGoingAway"):
            self.activity = report.replace(display + "0", display.replace(flag + "=false", flag + "=true") + "0")
            self.assertEqual(self.dialer.handle(self.request), b"locked")
        self.activity = report + "  topResumedActivity=ActivityRecord{abc u0 other/.MainActivity t25}\n"
        self.assertEqual(self.dialer.handle(self.request), b"unknown")
        self.assertEqual(self.commands, [])

    def test_socket_check_and_missing_database(self):
        left, right = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        with left, right, patch.object(dial, "STATE") as state:
            right.settimeout(1)
            state.stat.return_value.st_uid = dial.peer_uid(left)
            if state.stat.return_value.st_uid == 0:
                self.skipTest("The worker rejects root clients")
            right.sendall(self.request.replace(b"call", b"check"))
            dial.respond(left, self.dialer)
            self.assertEqual(right.recv(32), b"ready")
            with patch.object(dial, "CONTACTS", dial.CONTACTS.with_name("missing.db")):
                right.sendall(self.request)
                dial.respond(left, self.dialer)
                self.assertEqual(right.recv(32), b"database")
            self.assertEqual(len(self.commands), 1)

    def test_unauthorized_peers_never_receive_a_number(self):
        with patch.object(dial, "STATE") as state, patch.object(dial, "peer_uid", return_value=123):
            state.stat.return_value.st_uid = 456
            conn = Mock()
            dial.respond(conn, self.dialer)
            conn.recv.assert_not_called()
        with patch.object(calls, "peer_uid", return_value=123), patch.object(socket, "socket") as sock:
            with self.assertRaises(PermissionError):
                calls.submit(self.request)
            sock.return_value.__enter__.return_value.sendall.assert_not_called()


class CallEndpointTest(unittest.IsolatedAsyncioTestCase):
    async def test_authentication_and_input_are_checked_before_forwarding(self):
        endpoint = calls.endpoint("test")
        request = SimpleNamespace(headers={}, read=AsyncMock(return_value=b"bad"))
        with patch.object(calls, "web") as web, patch.object(calls, "submit", return_value="ready") as submit:
            web.HTTPForbidden = PermissionError
            web.HTTPBadRequest = ValueError
            with self.assertRaises(PermissionError):
                await endpoint(request)
            request.read.assert_not_awaited()
            request.headers["Authorization"] = "Bearer test"
            with self.assertRaises(ValueError):
                await endpoint(request)
            submit.assert_not_called()
            request.read.return_value = b"check 1700000000 12 +12025550123"
            await endpoint(request)
            submit.assert_called_once_with(request.read.return_value)
            web.json_response.assert_called_once_with({"result": "ready"}, headers={"Cache-Control": "no-store"})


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
