"""Offline Home widget checks with Nextcloud's real iCalendar code."""

import asyncio
from datetime import datetime, timedelta
import json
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
import threading
import unittest
from unittest.mock import AsyncMock, Mock, patch
from zoneinfo import ZoneInfo

modules = Path(__file__).resolve().parents[1] / "modules"
sys.path[:0] = [str(modules / "android/apps/omalauncher"), str(modules / "server/nextcloud")]
import home
import dial
import control
import fleet
import launch
import local
previous_http = sys.modules.setdefault("aiohttp", Mock())
try:
    import nextcloud_api as dav
    from tasks import Tasks, Changed, key
    import bridge
    import calls
    import agenda
    import catalog
    import hub
    import today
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
                     (app / home.ENTRY).read_bytes(), (app / home.MATRIX).read_bytes(),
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
                         ["drawer.owl", "logos-apps.owl", "logos-entry.owl", "logos-matrix.owl", "logos-search.owl", "logos.owl"])
        home.restore(self.root)
        self.assertEqual(self.layout.read_bytes(), b"original")
        self.assertEqual(stock.read_bytes(), b"drawer")
        self.assertFalse(widget.exists())
        self.assertFalse((self.widgets / home.APPS).exists())
        self.assertFalse((self.widgets / home.MATRIX).exists())
        self.assertFalse((self.widgets / home.SEARCH).exists())
        self.assertFalse((self.widgets / home.ENTRY).exists())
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
                         {"swipe-up": "none", "swipe-down": "notifications",
                          "swipe-down-left": "same", "swipe-down-right": "same"})
        self.style.write_text(self.style.read_text().replace("notifications", "quick-settings"))
        self.install()
        self.assertEqual(tomllib.loads(self.style.read_text())["gestures"]["swipe-down"], "notifications")
        home.restore(self.root)
        self.assertEqual(tomllib.loads(self.style.read_text())["gestures"],
                         {"swipe-up": "OldDrawer.owl", "swipe-down": "notifications"})

    def test_upgrade_from_four_faces_restores_downward_gestures_and_leaves_double_tap(self):
        original = self.style.read_bytes() + b'[gestures]\nswipe-up = "drawer.owl"\n'
        for name in (home.STYLE_BACKUP, home.SEARCH_BACKUP, home.RECENTS_BACKUP):
            (self.style.parent / name).write_bytes(original)
        (self.layout.parent / home.BACKUP).write_bytes(b"original")
        (self.widgets / home.SEARCH).write_text('face "Search" {}')
        self.style.write_text('[gestures]\nswipe-up = "none"\nswipe-down = "controls.owl"\n'
                              'swipe-down-right = "quick-settings"\ndouble-tap = "lock"\n')
        self.install()
        self.assertTrue((self.widgets / home.SEARCH).read_text().startswith('app "Search"'))
        self.assertEqual(tomllib.loads(self.style.read_text())["gestures"]["swipe-down-right"], "same")
        self.style.write_text(self.style.read_text().replace('double-tap = "lock"', 'double-tap = "none"'))
        self.install()
        home.restore(self.root)
        self.assertEqual(tomllib.loads(self.style.read_text())["gestures"], {
            "swipe-up": "drawer.owl", "swipe-down": "controls.owl",
            "swipe-down-right": "quick-settings", "double-tap": "none"})
        self.assertFalse((self.style.parent / home.DOWN_BACKUP).exists())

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
        for name in (home.APPS, home.ENTRY):
            self.assertTrue((self.widgets / name).read_text().startswith("face "))
        home.restore(self.root)
        style = tomllib.loads(self.style.read_text())
        self.assertEqual(style["home"], {"home-page": 0, "recent-apps": True})
        self.assertEqual(style["gestures"], {"swipe-up": "drawer.owl", "swipe-down": "notifications"})
        self.assertFalse((self.style.parent / home.RECENTS_BACKUP).exists())

    def test_leave_an_existing_search_file_alone(self):
        for name in (home.SEARCH, home.ENTRY):
            (self.widgets / name).write_bytes(b"mine")
            with self.assertRaises(FileExistsError):
                self.install()
            home.restore(self.root)
            self.assertEqual((self.widgets / name).read_bytes(), b"mine")
            (self.widgets / name).unlink()

    def test_unmanaged_apps_widget_is_preserved_on_upgrade(self):
        (self.layout.parent / home.BACKUP).write_bytes(b"before tasks")
        (self.widgets / home.APPS).write_bytes(b"mine")
        with self.assertRaises(FileExistsError):
            self.install()
        home.restore(self.root)
        self.assertEqual((self.widgets / home.APPS).read_bytes(), b"mine")

    def test_tasks_face_left_of_apps(self):
        layout = tomllib.loads((app / "layout.toml").read_text())
        self.assertEqual(layout["page"], [{"face": f} for f in (home.MATRIX, home.TASKS, home.APPS, home.ENTRY)])
        style = tomllib.loads((app / home.STYLE).read_text())
        self.assertEqual(style["home"]["home-page"], -1)
        self.assertFalse(style["home"]["recent-apps"])
        self.assertEqual(style["gestures"]["swipe-up"], "none")
        tile = (app / home.APPS).read_text()
        self.assertTrue(tile.startswith('face "Apps"'))
        self.assertIn("page: -1", tile)
        self.assertIn("let card = alpha(surface, 0.88)", tile)
        self.assertEqual(tile.count("background: card"), 5)
        for action in ("Input", "android.calls", "18762", "@TOKEN@", "18761/agenda"):
            self.assertNotIn(action, tile)
        for part in ("android.media", "scroll: true", "18763/players", "18763/media", "selected = p.id"):
            self.assertIn(part, tile)
        widget = (app / "logos.owl").read_bytes()
        self.assertTrue(widget.startswith(b'face "Nextcloud"'))
        self.assertIn(b"18761/agenda", widget)
        self.assertIn(b"state hiddenCalendars = {} persist", widget)
        self.assertIn(b"hide=${enc(hiddenIds)}", widget)
        self.assertIn(b'Show all', widget)
        self.assertIn(b"columns: 7", widget)
        self.assertIn(b"page: -2", widget)
        self.assertIn(b"screenInset", widget)
        self.assertNotIn(b"minSize:", widget)
        self.assertNotIn(b"cmd(", widget)
        self.assertNotIn(b"Terminal", widget)
        with self.assertRaises(ValueError):
            home.render(widget, b'bad "inject"')

    def test_notifications_only_on_top_pull_in_each_list(self):
        style = tomllib.loads((app / home.STYLE).read_text())
        self.assertEqual(style["gestures"]["swipe-down"], "notifications")
        for name in (home.MATRIX, home.APPS, home.TASKS, home.SEARCH):
            widget = (app / name).read_text()
            self.assertIn("meta { owl: 36 }", widget)
            lists = re.findall(r"(?:scroll|lazy): true", widget)
            self.assertTrue(lists)
            self.assertEqual(len(lists), widget.count('onPull: launcher("notifications")'))
        self.assertIn('Sync"; color: accent; padding: 8; onTap: refresh()', (app / home.TASKS).read_text())

    def test_right_page_focus_and_direct_call(self):
        entry = (app / home.ENTRY).read_text()
        self.assertIn("page: 0", entry)
        frame = entry.split("every frame {")[1].split("component FindButton")[0]
        self.assertLess(frame.index("screen()"), frame.index('open("o:logos-search.owl")'))
        self.assertLess(frame.index("open("), frame.index('launcher("page:-1")'))
        self.assertNotIn("post(", entry)
        panel = (app / home.SEARCH).read_text()
        self.assertTrue(panel.startswith('app "Search"'))
        self.assertIn('title: ""', panel)
        self.assertRegex(panel, r"onBack: .*close\(\)")
        self.assertIn("focus: true", panel)
        self.assertNotIn("screen {", panel)
        for action in ('ask(', 'speech(', 'launcher("drawer")', 'run(', 'calls(', ' persist', 'take(50)', 'chosen'):
            self.assertNotIn(action, panel)
        self.assertIn('startsWith(lower(queryText), "call ")', panel)
        self.assertIn("android.calls", panel)
        self.assertIn('needle == "" ? contacts', panel)
        for offset in range(1000, 5000, 1000):
            self.assertIn(f"drop(matches, {offset})", panel)
        self.assertIn("rank(contacts, needle)", panel)
        self.assertIn('let best = needle == "" ? null : matches[0]', panel)
        self.assertIn('entry.key != "o:logos-search.owl"', panel)
        self.assertIn("rank(installed, needle)", panel)
        submit = panel.split("onSubmit:")[1].split('text: "Clear"')[0]
        self.assertIn('value == queryText && needle != "" && !pending', submit)
        self.assertIn('"call ${tick} ${best.contact} ${number}"', submit)
        self.assertNotIn("check ", submit)
        self.assertIn('"call ${tick} ${person.contact} ${n}"', panel.split("onTap:")[1])
        check = panel.split('text: "Test only"')[1]
        self.assertIn('"check ${tick} ${best.contact} ${number}"', check)
        self.assertNotIn('"call ', check)
        self.assertIn('notice = "Ready. No call placed."', panel)

    def test_app_rows(self):
        widget = (app / home.APPS).read_text()
        self.assertIn('["Lock", "Caffeine", "Airplane", "WhatsApp"]', widget)
        self.assertIn('entry == "Lock" ? "lock"', widget)
        self.assertNotIn('launcher("lock")', widget)
        self.assertIn('androidApp("com.whatsapp")', widget)
        self.assertIn("confirmUntil = tick + 6", widget)
        self.assertIn("18763/quick", widget)
        self.assertIn("androidApp(entry.id)", widget)
        self.assertIn("columns: 6", widget)
        rows = re.findall(r'\[([^\[\]]*id:.*?)\]', widget, re.S)
        self.assertEqual([re.findall(r'id: "([^"]+)"', row) for row in rows], [
            ["com.aurora.store", "org.fdroid.fdroid", "com.machiav3lli.fdroid",
             "dev.nixup.manager", "io.github.muntashirakon.AppManager", "com.byarchitect.operator"],
            ["com.byarchitect.dejavu", "im.vector.app", "io.element.android.x"],
            ["com.onlyoffice.documents", "com.nextcloud.client", "app.rufin.rufin", "com.byarchitect.linkstow",
             "deckers.thibault.aves.libre"],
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
        self.assertEqual(widget.count(fingerprint), widget.count("https://127.0.0.1:18761/"))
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
        self.activity = ("  topResumedActivity=ActivityRecord{abc u0 dev.omalauncher/.OwlAppActivity t25}\n"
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

    def test_search_intent_belongs_to_resumed_activity(self):
        self.activity += ("  * Hist  #0: ActivityRecord{abc u0 dev.omalauncher/.OwlAppActivity t25}\n"
                          "    Intent { dat=owl:logos-search.owl cmp=dev.omalauncher/.OwlAppActivity }\n"
                          "  * Hist  #1: ActivityRecord{def u0 dev.omalauncher/.OwlAppActivity t26}\n"
                          "    Intent { dat=owl:other.owl }\n")
        self.assertEqual(dial.foreground(), b"focus")
        self.assertEqual(dial.foreground(search=True), b"ready")
        self.activity = self.activity.replace("logos-search.owl", "notes.owl")
        self.assertEqual(self.dialer.handle(self.request), b"focus")
        self.activity = self.activity.replace(".OwlAppActivity", ".MainActivity")
        self.assertEqual(dial.foreground(), b"ready")
        self.assertEqual(self.dialer.handle(self.request), b"focus")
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


class DashboardTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.config = dict(ssh="/example/ssh", key="/home/test/.ssh/id_rsa", user="test", peers={
            "desk": dict(trusted=True, system="nixos", description="Test PC", ip="192.0.2.1",
                         user="example", sshPort=22)})
        self.group = fleet.Fleet(self.config)
        self.device = self.group.devices["desk"]

    def test_ssh_only_uses_known_hosts_and_tmux_ids(self):
        argv = fleet.terminal(self.config, "desk", "$12")
        self.assertIn("HostKeyAlias=desk", argv)
        self.assertIn("StrictHostKeyChecking=yes", argv)
        self.assertIn("IdentitiesOnly=yes", argv)
        self.assertEqual(argv[-1], "exec tmux attach-session -t '$12'")
        self.assertEqual(fleet.terminal(self.config, "desk", "")[-1], "192.0.2.1")
        for host, session in [("unknown", ""), ("-oProxyCommand=echo", ""), ("desk", "0;reboot"),
                              ("desk", "$3\n"), ("desk", "workspace")]:
            with self.assertRaises((ValueError, KeyError)):
                fleet.terminal(self.config, host, session)
        self.config["peers"]["desk"]["trusted"] = False
        with self.assertRaises(ValueError):
            fleet.ssh(self.config, "desk")

    async def test_tmux_names_are_labels_only(self):
        self.device.read = AsyncMock(return_value="$3 work space\n$9 name;echo\njunk\n")
        result = await self.group.handle(dict(op="sessions", host="desk"))
        self.assertEqual(result, dict(host="desk", items=[dict(id="$3", name="work space"),
                                                        dict(id="$9", name="name;echo")]))
        self.device.read.assert_awaited_once_with(fleet.SESSIONS)
        self.device.read.side_effect = OSError
        self.assertIn("error", await self.group.handle(dict(op="sessions", host="desk")))

    def test_only_nixup_terminal_can_take_one_selection(self):
        report = ("  KeyguardShowing=false AodShowing=false at display=0\n"
                  "  topResumedActivity=ActivityRecord{abc u0 dev.nixup.manager/.terminal.TerminalActivity t12}\n")
        with patch.object(launch, "_pending", None), patch.object(launch, "android") as android:
            with self.assertRaises(ValueError):
                launch.launch(self.config, "desk", "echo bad")
            android.assert_not_called()
            android.return_value = "Starting: Intent"
            self.assertTrue(launch.launch(self.config, "desk", "$2")["opened"])
            android.assert_called_once_with("/system/bin/cmd", "activity", "start-activity", "--user", "0",
                                            "-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER",
                                            "-n", "dev.nixup.manager/.terminal.TerminalActivity")
            for denied in (report.replace("Showing=false", "Showing=true"),
                           report.replace(".terminal.TerminalActivity", ".MainActivity"),
                           report.replace("u0", "u1"), report.replace("dev.nixup.manager", "other"), report * 2):
                android.return_value = denied
                self.assertNotIn("host", launch.claim({}))
            android.return_value = report
            self.assertEqual(launch.claim({}), dict(host="desk", session="$2"))
            self.assertEqual(launch.claim({}), {})

    def test_terminal_abandoned_or_failed_launch_cannot_be_consumed(self):
        with patch.object(launch, "_pending", None), patch.object(launch, "android") as android:
            android.return_value = "Starting: Intent"
            with patch.object(launch, "time") as clock:
                clock.monotonic.return_value = 1
                launch.launch(self.config, "desk", "")
                clock.monotonic.return_value = 32
                self.assertEqual(launch.claim({}), {})
                self.assertIsNone(launch._pending)
            android.side_effect = OSError
            self.assertIn("error", launch.launch(self.config, "desk", ""))
            self.assertIsNone(launch._pending)
            android.side_effect = None
            android.return_value = "Starting: Intent\nError: Unable to resolve"
            self.assertIn("error", launch.launch(self.config, "desk", ""))
            self.assertIsNone(launch._pending)

    def test_connect_rejects_remote_shells_and_drops_root_before_ssh(self):
        user = SimpleNamespace(pw_uid=10111, pw_gid=10111, pw_dir="/home/test", pw_name="test")
        with patch.object(launch, "account", return_value=user), patch.object(launch, "os") as os, \
                patch.object(launch, "CONFIG") as config, patch.object(launch, "ask") as ask:
            config.read_text.return_value = json.dumps(self.config)
            os.getuid.return_value = 0
            os.environ = {}
            os.isatty.return_value = False
            launch.connect()
            os.isatty.return_value = True
            for name in ("SSH_CONNECTION", "SSH_TTY", "SSH_CLIENT"):
                os.environ = {name: "remote"}
                self.assertIn("local terminal", launch.connect())
            ask.assert_not_called()
            os.execv.assert_not_called()
            os.environ = {}
            ask.return_value = dict(host="desk", session="$42")
            launch.connect()
            os.initgroups.assert_called_once_with(user.pw_name, user.pw_gid)
            os.setgid.assert_called_once_with(user.pw_gid)
            os.setuid.assert_called_once_with(user.pw_uid)
            ask.assert_called_once_with(launch.ADDRESS, 0, {})
            os.execv.assert_called_once_with("/example/ssh", fleet.terminal(self.config, "desk", "$42"))
            os.getuid.return_value = user.pw_uid
            ask.return_value = {}
            self.assertIn("30 seconds", launch.connect())
            self.assertIsNone(launch.connect(auto=True))
            os.execv.assert_called_once()
            with patch.object(launch.time, "sleep") as sleep:
                ask.side_effect = [dict(waiting=True), dict(host="desk", session="")]
                launch.connect()
                sleep.assert_called_once_with(0.2)
                os.execv.assert_called_with("/example/ssh", fleet.terminal(self.config, "desk", ""))
            ask.side_effect = OSError()
            self.assertIn("unavailable", launch.connect(auto=True))

    async def test_bounded_ssh_replies(self):
        proc = Mock(returncode=0)
        proc.wait = AsyncMock(return_value=0)
        proc.communicate = AsyncMock()
        self.device.connect = AsyncMock(return_value=proc)
        proc.stdout.read = AsyncMock(side_effect=[b"first ", b"second", b""])
        self.assertEqual(await self.device.read(fleet.SESSIONS), "first second")
        proc.stdout.read = AsyncMock(return_value=b"x" * 8192)
        with self.assertRaises(OSError):
            await self.device.read(fleet.SESSIONS)
        self.assertEqual(proc.stdout.read.await_count, 9)
        self.assertEqual(proc.communicate.await_count, 2)

    async def test_short_lived_monitor_returns_only_summary_fields(self):
        self.sample()
        self.device.accept(dict(t="tailscale", state="Running", peers=[dict(ip="192.0.2.8")]))
        self.device.accept(dict(t="docker", ok=True, containers=[dict(state="running"), dict(state="exited")]))
        self.device.accept(dict(t="syncthing", ok=True, folders=[
            dict(need_files=2, errors=0, path="/private"), dict(need_files=1, errors=1)]))
        self.device.accept(dict(t="reply", id=8, cmd="actions", ok=False))
        item = self.device.show()
        self.assertEqual(item["tailnet"], "Running")
        self.assertEqual(item["containers"], "1 / 2 running")
        self.assertEqual(item["sync"], dict(folders=2, pending=3, errors=1))
        self.assertEqual({a["id"] for a in item["actions"]}, set(fleet.JOBS))
        self.assertNotIn("/private", json.dumps(item))
        self.assertNotIn("192.0.2.8", json.dumps(item))

    def sample(self):
        self.device.watch = Mock()
        self.device.watch.done.return_value = False
        self.device.accept(dict(t="hello", host="desk", kind="full", os="NixOS", generation="123", kernel="6.1"))
        self.device.accept(dict(t="sys", cpu=55.0, temp=50, uptime=108, mem_total=1000, mem_used=750,
                                disks=[dict(mount="/", used=850, total=1000)], battery=dict(pct=81.0),
                                privacy=dict(vpn="Work", tor="on", tor_order="first"),
                                nets=[dict(kind="wifi", rx_bps=1024, tx_bps=512),
                                      dict(kind="vpn", rx_bps=1024, tx_bps=512)]))
        self.device.accept(dict(t="units", failed=[dict(unit="test.service")]))
        self.device.accept(dict(t="reply", id=1, cmd="actions", ok=True, data=dict(actions=[
            dict(id="lock"), dict(id="hibernate"), dict(id="tor-off", now="on", sets="off"),
            dict(id="tor-on", now="on", sets="on"), dict(id="vpn-up"), dict(id="arbitrary")])))

    async def test_sample_privacy_commands_and_stale_hosts(self):
        self.sample()
        item, = (await self.group.handle(dict(op="status")))["hosts"]
        self.assertEqual((item["ram"], item["disk"], item["free"], item["down"]), (75, 85, 150, 1024))
        self.assertEqual((item["tor"], item["order"], item["vpn"]), ("on", "first", "Work"))
        self.assertEqual(item["failed"], ["test.service"])
        self.assertEqual({a["id"] for a in item["actions"]},
                         {*fleet.JOBS, "lock", "hibernate", "tor-off", "vpn-up"})
        self.device.seen -= 15
        stale = self.device.show()
        self.assertFalse(stale["online"])
        self.assertEqual(stale["actions"], [])
        self.assertEqual(stale["state"], "Stale")
        with self.assertRaises(ValueError):
            self.device.accept(dict(t="hello", host="other", kind="full"))

    async def test_confirm_is_single_use_and_bound_to_host_and_action(self):
        self.sample()
        self.device.run = AsyncMock()
        req = dict(op="prepare", host="desk", action="sleep")
        self.assertIn("error", await self.group.handle(req))
        req["action"] = "build"
        answer = await self.group.handle(req)
        self.device.run.assert_not_called()
        self.assertIn("ticket", answer)
        confirm = dict(op="confirm", host="other", action="clean", ticket=answer["ticket"])
        self.assertIn("message", await self.group.handle(confirm))
        self.assertIn("error", await self.group.handle(confirm))
        await self.device.job
        self.device.run.assert_awaited_once_with("build", "Build")
        answer = await self.group.handle(req)
        self.group.ticket = (answer["ticket"], 0, "desk", "build")
        self.assertIn("error", await self.group.handle(dict(op="confirm", ticket=answer["ticket"])))
        self.device.run.assert_awaited_once()

    async def test_monitor_wire_and_worker(self):
        self.sample()
        self.device.agent = Mock(returncode=None)
        self.device.agent.stdin.drain = AsyncMock()
        pending = asyncio.create_task(self.device.send("act lock", wait=True))
        await asyncio.sleep(0)
        packet = json.loads(self.device.agent.stdin.write.call_args.args[0])
        self.assertEqual(packet, {"id": 1, "cmd": "act lock"})
        self.device.accept(dict(t="reply", id=1, cmd="act lock", ok=True))
        self.assertTrue(await pending)
        self.assertIn("running", fleet.worker("security-update desk running"))
        self.assertIn("failed", fleet.worker("build desk 1"))
        self.assertEqual(fleet.worker("build desk 0\nextra"), "")
        phone = fleet.basic("125.1 0\nMemTotal: 2000 kB\nMemAvailable: 1000 kB\n/dev/d 200 70 130 35% /data\n65\n"
                            "kernel=6.1\nandroid=16\ntemp=302\nstatus=Charging\ntailnet=up\n")
        self.assertEqual((phone["ram"], phone["disk"], phone["battery"]), (50, 35, 65))
        self.assertEqual((phone["os"], phone["kernel"], phone["batteryTemp"]), ("Android 16", "6.1", 30.2))
        self.assertEqual((phone["charging"], phone["tailnet"]), (True, "up"))

    async def test_local_standin_monitor_starts_acts_and_disconnects(self):
        # Exercise both directions over real pipes. No SSH or Matrix programs run.
        stub = """
import json, sys
def write(**msg):
    print(json.dumps(msg), flush=True)
write(t="hello", host="desk", kind="full", os="NixOS", generation="1", kernel="6")
write(t="sys", cpu=12, mem_total=100, mem_used=47, uptime=10)
for line in sys.stdin:
    request = json.loads(line)
    assert request["cmd"] in ("actions", "act lock")
    write(t="reply", ok=True, data={"actions": [{"id":"lock"}]}, **request)
"""
        async def connect(command):
            self.assertEqual(command, "exec matrix monitor --agent")
            return await asyncio.create_subprocess_exec(
                sys.executable, "-I", "-B", "-c", stub,
                stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE)

        self.device.connect = connect
        self.device.read = AsyncMock(return_value="build desk 0")
        self.device.show()
        async with asyncio.timeout(4):
            while not self.device.controls and not self.device.watch.done():
                await asyncio.sleep(0.01)
            self.assertTrue(self.device.show()["online"])
            self.assertIn("lock", self.device.controls)
            self.assertEqual(self.device.data["ram"], 47)
            await self.device.run("lock", "Lock")
            self.assertEqual(self.device.report, "Lock · finished")
            self.device.until = 0
            await self.device.send("actions")
            await self.device.watch
        self.assertIsNone(self.device.agent)
        self.assertEqual(self.device.state, "Checking")
        self.assertEqual(self.device.controls, {})

    async def test_job_uses_host_worker_and_marks_disconnect_unconfirmed(self):
        proc = Mock(returncode=255)
        proc.wait = AsyncMock(return_value=255)
        proc.communicate = AsyncMock()
        self.device.connect = AsyncMock(return_value=proc)
        proc.stdout.readline = AsyncMock(side_effect=[b"Following log", b""])
        await self.device.run("security-update", "Security update")
        self.device.connect.assert_awaited_once_with("matrix --on-host desk security-update")
        self.assertIn("unknown", self.device.report)

    async def test_distinct_clients_do_not_authorize_each_other(self):
        secret = "a" * 64
        pair = (("b" * 64) + " " + secret).encode()
        daily = AsyncMock()
        with patch.object(hub, "CONFIG") as config:
            config.read_text.return_value = json.dumps(self.config)
            handle = hub.endpoint(secret, daily)
        with patch.object(hub, "web") as web, patch.object(hub, "ask", return_value={}) as ask:
            web.HTTPForbidden = PermissionError
            web.HTTPBadRequest = ValueError
            for role, file in (("search", home.SEARCH), ("matrix", home.MATRIX), ("apps", home.APPS)):
                widget = home.client((app / file).read_bytes(), pair, role).decode()
                self.assertNotIn("@HUB_", widget)
                self.assertNotIn(secret, widget)
                self.assertEqual(widget.count("b" * 64), widget.count("127.0.0.1:18763"))
                token = home.client(b"@HUB_TOKEN@", pair, role).decode()
                request = SimpleNamespace(method="GET", query={}, headers={"Authorization": "Bearer " + token},
                                          match_info={"op": "status"})
                if role != "matrix":
                    with self.assertRaises(PermissionError):
                        await handle(request)
                else:
                    await handle(request)
                request.match_info["op"] = "today"
                if role == "apps":
                    await handle(request)
                    request.method = "POST"
                    with self.assertRaises(ValueError):
                        await handle(request)
                    request.method = "GET"
                else:
                    with self.assertRaises(PermissionError):
                        await handle(request)
                request.match_info["op"] = "confirm"
                with self.assertRaises((PermissionError, ValueError)):
                    await handle(request)
            ask.assert_called_once_with(local.CONTROL, 0, {"op": "status"})
            daily.read.assert_awaited_once_with()

    async def test_paired_search_hands_one_selection_to_the_foreground_terminal(self):
        worker = control.Control()
        secret = "a" * 64
        pair = ("b" * 64 + " " + secret).encode()
        web = SimpleNamespace(HTTPForbidden=PermissionError, HTTPBadRequest=ValueError,
                              json_response=lambda data, **kw: data)
        self.enterContext(patch.object(hub, "web", web))
        config = self.enterContext(patch.object(hub, "CONFIG"))
        config.read_text.return_value = json.dumps(self.config)
        self.enterContext(patch.object(control, "CONFIG", config))
        self.enterContext(patch.object(launch, "_pending", None))
        self.enterContext(patch.object(local.time, "time", return_value=1700000001))
        top = "  topResumedActivity=ActivityRecord{123 u0 %s t25}\n  KeyguardShowing=false AodShowing=false at display=0\n"
        self.enterContext(patch.object(dial, "android", return_value=top % "dev.omalauncher/.OwlAppActivity"))
        start = self.enterContext(patch.object(launch, "android"))
        self.enterContext(patch.object(hub, "ask", side_effect=lambda addr, uid, data: worker.handle(data)))
        handle = hub.endpoint(secret, Mock())
        for op, role in (("terminal", "search"), ("quick", "apps")):
            req = SimpleNamespace(method="POST", headers={}, match_info={"op": op}, json=AsyncMock())
            for other in {"apps", "matrix", "search"} - {role}:
                req.headers["Authorization"] = "Bearer " + home.client(b"@HUB_TOKEN@", pair, other).decode()
                with self.assertRaises(PermissionError):
                    await handle(req)
            req.json.assert_not_awaited()
        start.assert_not_called()
        token = home.client(b"@HUB_TOKEN@", pair, "search").decode()
        req = SimpleNamespace(method="POST", headers={"Authorization": "Bearer " + token},
                              match_info={"op": "terminal"}, json=AsyncMock())
        for session in ("", "$8"):
            req.json.return_value = dict(host="desk", session=session, at="1700000001")
            start.side_effect = ["Starting: Intent", top % launch.TERMINAL]
            self.assertTrue((await handle(req))["opened"])
            self.assertEqual(launch.claim({}), dict(host="desk", session=session))
            self.assertEqual(launch.claim({}), {})
            self.assertIn("error", await handle(req))

    def test_slow_sessions_do_not_block_another_local_request(self):
        clients = [socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET) for _ in range(2)]
        for a, b in clients:
            self.enterContext(a)
            self.enterContext(b)
            b.settimeout(2)
        started, release = threading.Event(), threading.Event()

        def dispatch(data):
            if data["op"] == "sessions":
                started.set()
                release.wait(3)
            return data

        clients[0][1].sendall(b'{"op":"sessions"}')
        clients[1][1].sendall(b'{"op":"status"}')

        def accept():
            yield clients[0][0], None
            self.assertTrue(started.wait(1))
            yield clients[1][0], None
        try:
            with patch.object(local.socket, "socket") as server:
                server.return_value.__enter__.return_value.accept.side_effect = accept()
                uid = dial.peer_uid(clients[0][0])
                with self.assertRaises(StopIteration):
                    local.serve(b"test", lambda: uid, dispatch)
                self.assertEqual(json.loads(clients[1][1].recv(128)), {"op": "status"})
        finally:
            release.set()
        self.assertEqual(json.loads(clients[0][1].recv(128)), {"op": "sessions"})

    def test_store_and_actions_require_fresh_foreground_taps(self):
        worker = control.Control()
        packet = dict(op="store", at="1700000000", id="org.example.store", store="play")
        with patch.object(local.time, "time", return_value=1700000001), \
                patch.object(control, "foreground", return_value=b"locked") as focus, \
                patch.object(control, "android", return_value="Starting: Intent") as start:
            self.assertIn("error", worker.handle(packet))
            focus.return_value = b"ready"
            self.assertIn("error", worker.handle(packet))
            self.assertIn("error", worker.handle(dict(packet, at="1")))
            start.assert_not_called()
            self.assertTrue(worker.handle(dict(packet, at="1700000001"))["opened"])
            self.assertEqual(start.call_args.args[-3:], ("com.aurora.store", "-d", "market://details?id=org.example.store"))
            self.assertTrue(worker.handle(dict(packet, store="fdroid"))["opened"])
            self.assertEqual(start.call_args.args[-3:], ("org.fdroid.fdroid", "-d", "https://f-droid.org/packages/org.example.store"))
            with self.assertRaises(ValueError):
                worker.handle(dict(packet, id="org.test?extra"))
            self.assertEqual(start.call_count, 2)

    def test_quick_actions_require_new_home_taps_and_fixed_arguments(self):
        worker = control.Control()
        tap = dict(op="quick", action="airplane-on", at="1700000000")
        with patch.object(local.time, "time", return_value=1700000001), \
                patch.object(control, "foreground", return_value=b"locked") as focus, \
                patch.object(control, "android") as cmd:
            self.assertIn("error", worker.handle(tap))
            focus.return_value = b"ready"
            self.assertIn("error", worker.handle(tap))
            self.assertIn("error", worker.handle(dict(tap, at="1")))
            with self.assertRaises(ValueError):
                worker.handle(dict(tap, action="airplane-on;reboot"))
            cmd.assert_not_called()
            self.assertTrue(worker.handle(dict(tap, at="1700000001"))["ok"])
            focus.assert_called_with()
            cmd.assert_called_once_with("/system/bin/cmd", "connectivity", "airplane-mode", "enable")
            worker.handle(dict(tap, action="airplane-off"))
            cmd.assert_called_with("/system/bin/cmd", "connectivity", "airplane-mode", "disable")
            worker.handle(dict(tap, action="lock"))
            cmd.assert_called_with("/system/bin/input", "keyevent", "KEYCODE_SLEEP")

    def test_caffeine_restores_timeout_across_failures_and_restarts(self):
        timeout = "45000"
        saved = Path(self.enterContext(tempfile.TemporaryDirectory())) / "timeout"
        self.enterContext(patch.object(control, "TIMEOUT", saved))

        def settings(*args):
            nonlocal timeout
            self.assertEqual(args[:3], ("/system/bin/settings", "--user", "0"))
            self.assertEqual(args[4:6], ("system", "screen_off_timeout"))
            if args[3] == "get":
                return timeout + "\n"
            self.assertEqual(args[3], "put")
            timeout = args[6]

        cmd = self.enterContext(patch.object(control, "android", side_effect=settings))
        worker = control.Control()
        self.assertFalse(worker.handle(dict(op="awake"))["enabled"])
        control.quick("caffeine-on")
        self.assertEqual(saved.read_text(), "45000")
        self.assertEqual(timeout, "2147483647")
        control.quick("caffeine-on")
        self.assertTrue(control.Control().handle(dict(op="awake"))["enabled"])
        cmd.side_effect = [timeout, OSError()]
        with self.assertRaises(OSError):
            control.quick("caffeine-off")
        self.assertEqual(saved.read_text(), "45000")
        cmd.side_effect = settings
        control.quick("caffeine-off")
        self.assertEqual(timeout, "45000")
        self.assertFalse(saved.exists())
        timeout = "2147483647"
        self.assertIn("error", control.quick("caffeine-off"))
        saved.write_text("1;not-a-number")
        self.assertIn("error", control.quick("caffeine-off"))
        self.assertEqual(timeout, "2147483647")

    def test_switch_between_players_by_current_unique_tag(self):
        listing = "Sessions:\n  tag=Player A package=org.music\n  tag=Player B, package=org.podcast\n"
        info = "package=org.music\nstate=PlaybackState {state=3, position=2}\nmetadata: size=4, description=Sample"
        a, b = control.players(listing, info)
        self.assertTrue(a["playing"])
        self.assertEqual(a["description"], "Sample")
        self.assertEqual([b], control.players(listing + " tag=Player A package=org.test\n", info))
        same = control.players(listing.replace("org.podcast", "org.music"), info + "\ntag=Player A\n")
        self.assertEqual([p["label"] for p in same], ["music 1", "music 2"])
        self.assertEqual([p["playing"] for p in same], [True, False])
        with patch.object(control, "android", side_effect=[listing, info] * 3), \
                patch.object(control.subprocess, "run") as cmd:
            cmd.return_value = SimpleNamespace(stderr="", stdout="")
            self.assertNotIn("tag", control.media(dict(op="players"))["items"][0])
            self.assertIn("error", control.media(dict(op="media", id="gone", action="pause")))
            cmd.assert_not_called()
            control.media(dict(op="media", id=b["id"], action="play"))
            self.assertEqual(cmd.call_args.args[0][-1], "Player B")
            self.assertEqual(cmd.call_args.kwargs["input"], "play\nq\n")


class CatalogTest(unittest.IsolatedAsyncioTestCase):
    def test_catalog_separates_empty_results_from_blocked_pages(self):
        with self.assertRaises(OSError):
            catalog.parse("play", "<html>Consent required</html>")
        self.assertEqual(catalog.parse("fdroid", "<p>No results</p>"), [])
        card, = catalog.parse("fdroid", '<a href="/packages/org.example.notes/"><span>Free</span>'
                              '<img data-src="https://wrong.invalid/" src="https://f-droid.org/repo/icon.png">'
                              '<h4>My <b>Notes</b></h4></a>')
        self.assertEqual(card["name"], "My Notes")
        self.assertEqual(card["icon"], "https://f-droid.org/repo/icon.png")

    def test_store_results_keep_only_app_links_and_trusted_icons(self):
        play = catalog.Cards("play")
        play.feed('<a href="/store/apps/details?id=org.example.music&amp;hl=en">'
                  '<img src="https://play-lh.googleusercontent.com/icon=w64"><span>Music &amp; more</span></a>'
                  '<a href="https://example.invalid/store/apps/details?id=unsafe.app">Invalid</a>')
        item, = play.items.values()
        self.assertEqual(item["name"], "Music & more")
        self.assertEqual(item["icon"], "https://play-lh.googleusercontent.com/icon=w128-h128")
        fdroid = catalog.Cards("fdroid")
        fdroid.feed('<a href="https://f-droid.org/en/packages/org.example.music/">'
                    '<img src="https://f-droid.org/repo/icons-640/music.png"><h4>Music</h4></a>')
        item, = fdroid.items.values()
        self.assertEqual((item["name"], item["store"]), ("Music", "fdroid"))
        self.assertEqual(catalog.icon_url("play", "https://127.0.0.1/icon"), "")
        self.assertFalse(catalog.package_id("play", "/store/apps/details?id=org.foo%26x=1"))

    async def test_independent_catalog_failure_and_query_identity(self):
        async def fetch(session, store, query):
            if store == "play":
                raise OSError
            return [dict(id="org.example.podcast", name="Podcast Player"), dict(id="org.example.app", name="Podcast")]
        with patch.object(catalog, "aiohttp") as http, patch.object(catalog, "fetch", fetch):
            http.ClientSession.return_value.__aenter__ = AsyncMock()
            http.ClientSession.return_value.__aexit__ = AsyncMock(return_value=False)
            search = catalog.Catalog()
            result = await search.search("Podcast")
            self.assertEqual(result["unavailable"], ["play"])
            self.assertEqual(result["apps"][0]["name"], "Podcast")
            self.assertEqual(result["query"], "Podcast")
            with self.assertRaises(ValueError):
                await search.search("x")
        widget = (app / home.SEARCH).read_text()
        self.assertIn("catalog.out.query == needle", widget)
        self.assertIn("let results = current ? catalog.out.apps : []", widget)
        self.assertIn('mode == "app" && len(found) > 0', widget)
        self.assertIn("sessions.out.host == target.name", widget)
        self.assertIn("https://www.youtube.com/results?search_query=${enc(needle)}", widget)


class TodayTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.path = Path(self.enterContext(tempfile.TemporaryDirectory())) / "today.json"
        self.zone = ZoneInfo("Europe/Istanbul")
        self.now = datetime(2027, 1, 31, 23, 46, tzinfo=self.zone)
        self.location = dict(name="Istanbul", latitude=41.01, longitude=28.98, timeZone=self.zone.key)
        self.feed = today.Today(self.location, self.path)

    def prayers(self, day):
        return {"date": {"gregorian": {"date": day.strftime("%d-%m-%Y")}},
                "meta": {"timezone": self.zone.key, "method": {"id": 13}},
                "timings": dict(Fajr="06:00", Sunrise="07:31", Dhuhr="13:05", Asr="15:36",
                                Maghrib="18:20", Isha="19:55 (TRT)", Imsak="05:50")}

    def weather(self):
        return {"current": dict(time="2027-01-31T23:45", weather_code=2, is_day=0, temperature_2m=4.2,
                                apparent_temperature=-0.9, relative_humidity_2m=68, wind_speed_10m=15.2),
                "daily": dict(time=["2027-01-31"], temperature_2m_max=[10.1], temperature_2m_min=[2.3],
                              precipitation_probability_max=[0])}

    async def test_public_requests_only_contain_the_configured_city_and_forecast_fields(self):
        responses = iter([self.weather(), dict(data=self.prayers(self.now.date()))])

        async def chunks(size):
            raw = json.dumps(next(responses)).encode()
            yield raw[:10]
            yield raw[10:]

        with patch.object(today, "aiohttp") as http:
            client = Mock()
            http.ClientSession.return_value.__aenter__ = AsyncMock(return_value=client)
            http.ClientSession.return_value.__aexit__ = AsyncMock(return_value=False)
            response = SimpleNamespace(status=200, content=SimpleNamespace(iter_chunked=chunks))
            client.get.return_value.__aenter__ = AsyncMock(return_value=response)
            client.get.return_value.__aexit__ = AsyncMock(return_value=False)
            weather = await today.fetch(self.location, self.zone, self.now.date(), True)
            prayers = await today.fetch(self.location, self.zone, self.now.date(), False)
        self.assertEqual((weather["temperature"], weather["feels"], weather["rain"]), (4, -1, 0))
        self.assertEqual(weather["icon"], "partly-night")
        self.assertEqual(len(prayers["times"]), 6)
        forecast, times = client.get.call_args_list
        self.assertEqual(forecast.args[0], "https://api.open-meteo.com/v1/forecast")
        self.assertEqual(forecast.kwargs["params"]["timezone"], self.zone.key)
        self.assertEqual(times.args[0], "https://api.aladhan.com/v1/timings/31-01-2027")
        self.assertEqual(times.kwargs["params"], dict(latitude=41.01, longitude=28.98, method=13,
                                                     timezonestring=self.zone.key))
        for call in (forecast, times):
            self.assertFalse(call.kwargs["allow_redirects"])
            self.assertNotIn("headers", call.kwargs)

    def test_unverified_schedule_and_wrong_day_weather_are_rejected(self):
        day = self.now.date()
        for section, field, value in (("date", "gregorian", {"date": "01-02-2027"}),
                                      ("meta", "method", {"id": 1}), ("meta", "timezone", "UTC"),
                                      ("timings", "Fajr", "24:00"), ("timings", "Asr", "10:00"),
                                      ("timings", "Isha", "missing")):
            data = self.prayers(day)
            data[section][field] = value
            with self.assertRaises(ValueError):
                today.schedule(data, day, self.zone)
        with self.assertRaises(ValueError):
            today.forecast(self.weather(), day + timedelta(days=1), self.zone)
        shifted = self.weather()
        shifted["current"]["time"] = "2027-01-31T23:45Z"  # already February in Istanbul
        with self.assertRaises(ValueError):
            today.forecast(shifted, day, self.zone)

    async def test_next_prayer_excludes_sunrise_and_rolls_over_offline(self):
        async def sample(location, zone, day, weather):
            if weather:
                raise OSError()
            return today.schedule(self.prayers(day), day, zone)

        with patch.object(today, "fetch", side_effect=sample) as fetch:
            data = await self.feed.read(self.now)
            self.assertIsNone(data["weather"])
            self.assertEqual(fetch.await_count, 3)
            self.assertEqual(await self.feed.read(self.now), data)
            self.assertEqual(fetch.await_count, 3)
        first, second = data["days"]
        self.assertEqual(first["end"], second["start"])
        self.assertEqual([t["name"] for t in first["times"] if t["prayer"]],
                         ["Fajr", "Dhuhr", "Asr", "Maghrib", "Isha"])
        self.assertEqual(first["times"][0]["at"], self.now.replace(hour=6, minute=0).timestamp())
        self.assertEqual(second["times"][0]["at"] - self.now.timestamp(), 6 * 3600 + 14 * 60)
        with patch.object(today, "fetch", side_effect=OSError()):
            fresh = today.Today(self.location, self.path)
            result = await fresh.read(self.now + timedelta(minutes=15))
            self.assertEqual(result["days"], [second])
            self.assertEqual((await fresh.read(self.now + timedelta(days=2)))["days"], [])
        face = (app / home.APPS).read_text()
        self.assertIn("t.prayer && t.at > tick", face)
        self.assertIn("?? nextDay.times[0]", face)
        self.assertIn("d.start <= tick && tick < d.end", face)
        self.assertNotIn("android.location", face)
        self.assertIn("18763/today", face)
        self.assertLess(face.index("Prayers {}"), face.index("Weather {}"))
        self.assertLess(face.index("Weather {}"), face.index("activeMedia.art"))

    async def test_weather_cache_is_bounded_and_scoped_to_location(self):
        now = self.now.replace(hour=9, minute=0)
        data = self.weather()
        data["current"]["time"] = "2027-01-31T09:00"
        data["daily"]["precipitation_probability_max"] = [None]
        good = today.forecast(data, now.date(), self.zone)
        self.assertIsNone(good["rain"])
        with patch.object(today, "fetch", side_effect=[OSError(), OSError(), good]):
            result = await self.feed.read(now)
        self.assertEqual(result["days"], [])
        self.assertEqual(result["weather"], good)
        with patch.object(today, "fetch", side_effect=OSError()) as fetch:
            restarted = today.Today(self.location, self.path)
            self.assertEqual((await restarted.read(now + timedelta(minutes=29)))["weather"], good)
            self.assertEqual(fetch.await_count, 2)  # only the two missing schedules
            self.assertEqual((await restarted.read(now + timedelta(minutes=30)))["weather"], good)
            self.assertTrue(fetch.await_args.args[-1])
            other = today.Today(dict(self.location, latitude=40.0), self.path)
            self.assertIsNone((await other.read(now + timedelta(minutes=30)))["weather"])
            self.assertIsNone((await restarted.read(now + timedelta(hours=6)))["weather"])

    async def test_bad_weather_cannot_replace_a_valid_reading_or_survive_midnight(self):
        now = self.now.replace(hour=22, minute=45)
        data = self.weather()
        data["current"]["time"] = now.strftime("%Y-%m-%dT%H:%M")
        good = today.forecast(data, now.date(), self.zone)
        self.path.write_text(json.dumps(dict(location=self.location, cache={"weather": {"at": "invalid"}})))
        feed = today.Today(self.location, self.path)
        with patch.object(today, "fetch", side_effect=[OSError(), OSError(), good]):
            self.assertEqual((await feed.read(now))["weather"], good)
        for elapsed, offset in ((30, -900), (45, 3600)):
            invalid = dict(good, at=good["at"] + offset)
            with patch.object(today, "fetch", side_effect=[OSError(), OSError(), invalid]) as fetch:
                self.assertEqual((await feed.read(now + timedelta(minutes=elapsed)))["weather"], good)
                self.assertEqual(fetch.await_count, 3)
        with patch.object(today, "fetch", side_effect=OSError()):
            self.assertIsNone((await feed.read(now + timedelta(minutes=75)))["weather"])


class AgendaTest(unittest.IsolatedAsyncioTestCase):
    async def test_calendar_picker_filters_before_queries_and_keeps_opaque_ids(self):
        cloud = dav.Nextcloud(None, "https://example.invalid", "example", "")
        cloud.calendars = AsyncMock(return_value=[
            dict(href=FIRST, components=["VEVENT"], name="Work"),
            dict(href=SECOND, components=["VEVENT"], name="Work"),
            dict(href=HOME + "todo/", components=["VTODO"], name="Tasks"),
            dict(href=HOME + "bad%2Fpath/", components=["VEVENT"], name="Bad")])

        def query(href, *args, **kwargs):
            day = "01" if href == FIRST else "02"
            return [{"ics": "BEGIN:VCALENDAR\nBEGIN:VEVENT\nDTSTART;VALUE=DATE:202702" + day
                     + "\nSUMMARY:Day " + day + "\nEND:VEVENT\nEND:VCALENDAR"}]

        cloud.calendar_query = AsyncMock(side_effect=query)
        calendar = agenda.Agenda(cloud)
        handle = bridge.endpoint(None, "test", calendar)
        request = SimpleNamespace(headers={"Authorization": "Bearer test"}, path="/agenda",
                                  query=dict(day="2027-02-01", shift="0", tz="UTC"))
        web = SimpleNamespace(HTTPBadRequest=ValueError, json_response=lambda result, **kw: result)
        self.enterContext(patch.object(bridge, "web", web))
        result = await handle(request)
        self.assertEqual(result["busy"], ["2027-02-01", "2027-02-02"])
        self.assertEqual(result["choices"], [dict(id=key(href), name="Work") for href in (FIRST, SECOND)])
        self.assertNotIn(HOME, json.dumps(result))
        cloud.calendar_query.reset_mock()
        cloud.calendars.return_value[0]["name"] = "Renamed"
        request.query["hide"] = key(FIRST)
        result = await handle(request)
        self.assertEqual(result["hide"], key(FIRST))
        self.assertEqual(result["calendars"], 1)
        self.assertEqual(result["busy"], ["2027-02-02"])
        self.assertEqual([e["name"] for e in result["events"]], ["Day 02"])
        cloud.calendar_query.assert_awaited_once()
        self.assertEqual(cloud.calendar_query.await_args.args[0], SECOND)
        request.query["hide"] += "," + key(SECOND)
        result = await handle(request)
        self.assertEqual((result["events"], result["busy"], result["calendars"]), ([], [], 0))
        self.assertFalse(result["unavailable"])
        self.assertEqual(len(result["choices"]), 2)
        cloud.calendar_query.assert_awaited_once()
        request.query["hide"] = ""
        self.assertEqual(len((await handle(request))["events"]), 2)
        cloud.calendar_query.side_effect = OSError()
        result = await handle(request)
        self.assertTrue(result["unavailable"])
        self.assertEqual(len(result["choices"]), 2)
        for invalid in (FIRST, "A" * 32, "../test", key(FIRST) + ",", ",".join([key(FIRST)] * 201)):
            request.query["hide"] = invalid
            with self.assertRaises(ValueError):
                await handle(request)

    async def test_month_expansion_exclusive_end_and_ctag(self):
        cloud = dav.Nextcloud(None, "https://example.invalid", "example", "")
        cloud.calendars = AsyncMock(return_value=[
            dict(href=FIRST, components=["VEVENT"], name="Test", ctag="1"),
            dict(href="https://example.invalid/", components=["VEVENT"], name="Bad", ctag="1")])
        content = ("BEGIN:VCALENDAR\nBEGIN:VEVENT\nDTSTART;VALUE=DATE:20270203\nDTEND;VALUE=DATE:20270205\n"
                   "SUMMARY:Trip\nEND:VEVENT\nBEGIN:VEVENT\nDTSTART:20270211T223000Z\nDTEND:20270212T000000Z\n"
                   "SUMMARY:Series\nRECURRENCE-ID:20270211T223000Z\nEND:VEVENT\nBEGIN:VEVENT\n"
                   "STATUS:CANCELLED\nDTSTART:20270212T193000Z\nSUMMARY:Cancelled\nEND:VEVENT\nEND:VCALENDAR")
        cloud.calendar_query = AsyncMock(return_value=[{"ics": content}])
        calendar = agenda.Agenda(cloud)
        info = await calendar.month("2027-01-31", 1, "UTC")
        self.assertEqual((info["offset"], len(info["days"])), (0, 28))
        trip, event = info["events"]
        self.assertEqual(trip["last"], "2027-02-04")
        self.assertEqual(info["busy"], ["2027-02-03", "2027-02-04", "2027-02-11"])
        self.assertEqual((event["clock"], event["last"]), ("22:30", "2027-02-11"))
        self.assertTrue(cloud.calendar_query.call_args.kwargs["expand"])
        await calendar.month("2027-01-31", 1, "UTC")
        cloud.calendar_query.assert_awaited_once()
        cloud.calendars.return_value[0]["ctag"] = "2"
        await calendar.month("2027-01-31", 1, "UTC")
        self.assertEqual(cloud.calendar_query.await_count, 2)
        with self.assertRaises(ValueError):
            await calendar.month("2027-01-31", 200, "UTC")

    async def test_partial_month_in_local_time(self):
        cloud = dav.Nextcloud(None, "https://example.invalid", "example", "")
        cloud.calendars = AsyncMock(return_value=[
            dict(href=href, components=["VEVENT"], name="Test") for href in (FIRST, SECOND)])
        content = ("BEGIN:VCALENDAR\nBEGIN:VEVENT\nDTSTART:20270131T223000Z\nDURATION:PT1H\n"
                   "SUMMARY:Night shift\nEND:VEVENT\nEND:VCALENDAR")
        calendar = agenda.Agenda(cloud)
        for zone in ("Europe/Istanbul", "GMT+03:00"):
            cloud.calendar_query = AsyncMock(side_effect=[[{"ics": content}], OSError()])
            result = await calendar.month("2027-02-01", 0, zone)
            self.assertTrue(result["partial"])
            event, = result["events"]
            self.assertEqual((event["start"], event["clock"], event["until"]), ("2027-02-01", "01:30", "02:30"))
        with self.assertRaises(ValueError):
            await calendar.month("2027-01-31", 1, "../etc/passwd")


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
