"""Offline checks for the reply tracker, using fictional users and real calendar data."""

import asyncio
from contextlib import asynccontextmanager, suppress
from email.message import EmailMessage
import json
import os
from pathlib import Path
import socket
import sqlite3
import re
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock, Mock, patch
import xml.etree.ElementTree as ET
from xml.sax.saxutils import escape

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "modules/server" / name) for name in ("nextcloud", "social")]
try:
    import aiohttp
except ImportError:
    aiohttp = Mock()
    aiohttp.ClientResponseError = RuntimeError
    aiohttp.ClientError = ConnectionError
with patch.dict(sys.modules, aiohttp=aiohttp):
    import nextcloud_api as dav
    import chat
    import coffee
    import mail
    import projects
    import social


HTTP_ERROR = aiohttp.ClientResponseError
NOW = 1800000000
ME = {"id": 1, "login": "Owner"}
OTHER = {"id": 2, "login": "Owner-2"}
BOX = "work@example.invalid"
ROOM = "!mail:test"
MATRIX = dict(me="@owner:test", bot="@postmoogle:test", url="https://matrix.invalid")
ACCOUNT = dict(address=BOX, host="127.0.0.1", port=1, ssl=False, password="unused")


def notice(event, when, sent, answers):
    """What Postmoogle posts after sending my Matrix reply."""
    return dict(type="m.room.message", sender=MATRIX["bot"], event_id=event, origin_server_ts=(NOW + when) * 1000, content={
        "msgtype": "m.notice", "body": "Email has been sent to reader@example.invalid",
        "m.relates_to": {"rel_type": "m.thread", "event_id": "$first"},
        chat.FIELD + "messageID": f"<{sent}@example.invalid>", chat.FIELD + "inReplyTo": answers,
        chat.FIELD + "references": f" {answers} <{sent}@example.invalid>"})


def bridged(ident, event, address=BOX, **content):
    return dict(type="m.room.message", sender=MATRIX["bot"], event_id=event, origin_server_ts=(NOW + 2) * 1000,
                content={"msgtype": "m.text", "body": "Question\nFrom: Reader\n\nRoom rendering",
                         chat.FIELD + "rcptTo": address, chat.FIELD + "messageID": f"<{ident}@test>",
                         chat.FIELD + "from": "reader@example.invalid", chat.FIELD + "subject": "Question", **content})


def headers(ident, *references, author="Reader <reader@example.invalid>", subject="Question", **extra):
    lines = [f"From: {author}", f"Subject: {subject}", f"Message-ID: <{ident}@test>"]
    if references:
        lines += [f"In-Reply-To: <{references[-1]}@test>",
                  "References: " + "\r\n ".join(f"<{ref}@test>" for ref in references)]
    lines += [f"{name.replace('_', '-')}: {value}" for name, value in extra.items()]
    return ("\r\n".join(lines) + "\r\n\r\n").encode()


class MailServer:
    """Enough IMAP for the real imaplib, including IDLE."""

    def __init__(self, sent='(\\HasNoChildren \\Sent) "/" "[Gmail]/G&APY-nderilen"'):
        self.folders = {"INBOX": [], "Sent": []}
        self.validity, self.sent, self.idle = 7, sent, True
        self.commands, self.idling, self.refuse = [], threading.Event(), False
        self.connection = None
        self.listener = socket.create_server(("127.0.0.1", 0))
        self.port = self.listener.getsockname()[1]
        threading.Thread(target=self.serve, daemon=True).start()

    def add(self, folder, when, raw):
        self.folders[folder].append((when, raw))
        if folder == "INBOX" and self.idling.is_set():
            self.say(f"* {len(self.folders[folder])} EXISTS")

    def say(self, line):
        self.connection.sendall(line.encode() + b"\r\n")

    def serve(self):
        with suppress(OSError):
            while True:
                self.connection, _ = self.listener.accept()
                with self.connection, self.connection.makefile("rb") as lines, suppress(OSError):
                    self.talk(lines)

    def talk(self, lines):
        self.say("* OK ready")
        folder = "INBOX"
        for line in lines:
            line = line.decode().strip()
            if line == "DONE":
                self.idling.clear()
                self.say(f"{tag} OK done")
                continue
            tag, command, *rest = line.split(" ", 2)
            rest = rest[0] if rest else ""
            self.commands.append(f"{command} {rest}".strip())
            if command == "CAPABILITY":
                self.say("* CAPABILITY IMAP4rev1" + (" IDLE" if self.idle else ""))
            elif command == "LOGIN" and self.refuse:
                self.say(f"{tag} NO private details")
                continue
            elif command == "LIST":
                self.say('* LIST (\\HasNoChildren) "/" "INBOX"')
                if self.sent:
                    self.say("* LIST " + self.sent)
            elif command == "EXAMINE":
                folder = "INBOX" if "INBOX" in rest else "Sent"
                self.say(f"* {len(self.folders[folder])} EXISTS")
                tag += " OK [READ-ONLY]"
            elif command == "STATUS":
                self.say(f"* STATUS {rest.rsplit(' (', 1)[0]} (UIDVALIDITY {self.validity})")
            elif command == "IDLE":
                self.say("+ idling")
                self.idling.set()
                continue
            elif command == "UID" and rest.startswith("SEARCH"):
                total = len(self.folders[folder])
                match = re.search(r"UID (\d+):", rest)
                # A server answers "n:*" with the newest message at least.
                first = min(int(match[1]), total) if match else 1
                self.say("* SEARCH " + " ".join(map(str, range(max(1, first), total + 1))))
            elif command == "UID":
                for uid in map(int, rest.split()[1].split(",")):
                    when, raw = self.folders[folder][uid - 1]
                    stamp = time.strftime("%d-%b-%Y %H:%M:%S +0000", time.gmtime(NOW + when))
                    if "BODY.PEEK[HEADER" in rest:
                        raw = raw.partition(b"\r\n\r\n")[0] + b"\r\n\r\n"
                        field = "BODY[HEADER]"
                    else:
                        assert folder == "INBOX"
                        limit = re.search(r"BODY\.PEEK\[\]<0\.(\d+)>", rest)
                        raw = raw[:int(limit[1])]
                        field = "BODY[]<0>"
                    self.connection.sendall(
                        f'* {uid} FETCH (UID {uid} INTERNALDATE "{stamp}" {field} {{{len(raw)}}}\r\n'.encode()
                        + raw + b")\r\n")
            self.say(f"{tag} done" if " OK" in tag else f"{tag} OK done")


class Site:
    """Answers for a projects.py reader, by path."""

    def __init__(self, data):
        self.data, self.calls, self.kept = data, [], {}

    async def get(self, path, **params):
        self.calls.append((path, params))
        answer = self.data[path]
        answer = answer(**params) if callable(answer) else answer
        if isinstance(answer, Exception):
            raise answer
        return answer

    async def cached(self, path, keep, **params):
        value = keep(await self.get(path, **params))
        changed = self.kept.get(path) != json.dumps(value)
        self.kept[path] = json.dumps(value)
        return value, changed

    def forget(self, path):
        self.kept.pop(path, None)


def refused(status, **headers):
    error = HTTP_ERROR.__new__(HTTP_ERROR)
    error.status, error.headers = status, headers
    return error


class Cloud:
    """Answer the Nextcloud client's actual list, multiget and conditional writes."""

    def __init__(self):
        self.folder = "/remote.php/dav/calendars/owner/response/"
        self.name = "Response"
        self.made = 0
        self.items = {}
        self.writes = asyncio.Queue()
        self.conflict = False
        self.client = dav.Nextcloud(None, "https://cloud.invalid", "owner", "unused")
        self.client.request = self.request

    async def request(self, method, href, *, body, headers, **kwargs):
        if method == "MKCALENDAR":
            self.made += 1
            xml = ET.fromstring(body)
            assert xml.findtext(".//{DAV:}displayname") == "response"
            assert [c.get("name") for c in xml.iter("{%s}comp" % dav.CALDAV)] == ["VTODO"]
            assert href.endswith(self.folder)
            return 201, {}, ""
        if method == "PUT":
            assert href.startswith(self.folder)
            old = self.items.get(href)
            if old:
                assert headers["If-Match"] == old[0]
            else:
                assert headers["If-None-Match"] == "*"
            if self.conflict:
                self.conflict = False
                raise dav.NextcloudError("private details", 412)
            self.items[href] = ('"version"', body)
            self.writes.put_nowait(body)
            return 201, {}, ""
        entry = ""
        if method == "REPORT" and "calendar-query" in body:
            assert href == self.folder and 'name="COMPLETED"' in body
            return 207, {}, f"<d:multistatus {dav.NS_DECL}>" + "".join(
                f"<d:response><d:href>{item}</d:href><d:propstat><d:prop><d:getetag>{etag}</d:getetag>"
                f"<cal:calendar-data>{escape(ics)}</cal:calendar-data></d:prop>"
                "<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
                for item, (etag, ics) in self.items.items() if "COMPLETED:" not in ics) + "</d:multistatus>"
        if method == "PROPFIND" and self.made:
            href = self.folder
            entry = (f'<d:resourcetype><cal:calendar/></d:resourcetype><d:displayname>{self.name}</d:displayname>'
                     '<cal:supported-calendar-component-set><cal:comp name="VTODO"/>'
                     '</cal:supported-calendar-component-set>')
        elif method == "REPORT":
            assert href == self.folder
            href = ET.fromstring(body).findtext("{DAV:}href")
            if href in self.items:
                etag, ics = self.items[href]
                entry = f"<d:getetag>{etag}</d:getetag><cal:calendar-data>{escape(ics)}</cal:calendar-data>"
        else:
            assert method == "PROPFIND"
        return 207, {}, (
            f'<d:multistatus {dav.NS_DECL}><d:response><d:href>{href}</d:href><d:propstat>'
            f'<d:prop>{entry}</d:prop><d:status>HTTP/1.1 200 OK</d:status>'
            '</d:propstat></d:response></d:multistatus>')

    def todos(self):
        return [dav.main_component(dav.parse_ics(ics), "VTODO") for _, ics in self.items.values()]

    def todo(self):
        todo, = self.todos()
        return todo

    def open(self):
        return {todo.value("URL") for todo in self.todos() if not todo.get("COMPLETED")}


class SocialTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.enterContext(patch("time.time", return_value=NOW))
        self.folder = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.db = sqlite3.connect(self.folder / "state.db")
        self.addCleanup(self.db.close)
        self.state = social.State(self.db)
        self.cloud = Cloud()

    async def flush(self):
        self.assertEqual(await social.flush(self.cloud.client, "response", self.state), 0)

    def tasks(self):
        self.cloud.client._calendars = (0.0, None)
        return social.open_tasks(self.cloud.client, "response", self.state)

    def server(self, **settings):
        server = MailServer(**settings)
        self.addCleanup(server.listener.close)
        self.enterContext(patch.object(mail.imaplib.IMAP4, "starttls"))
        return server

    async def read_mail(self, server, skip=True, mine=(BOX,), matrix=False):
        """One check of both folders, as after a start."""
        watching = mail.watch(self.state, dict(ACCOUNT, port=server.port), set(mine), skip, 60, matrix=matrix)
        await anext(watching)
        await watching.aclose()
        await self.flush()

    async def bridge(self, *events, room=ROOM):
        api = Site({"/account/whoami": {"user_id": MATRIX["me"]},
                    "/sync": {"next_batch": "after", "rooms": {"join": {room: {"timeline": {"events": events}}}}}})
        watching = chat.watch(api, self.state, MATRIX, {BOX})
        await anext(watching)
        await watching.aclose()
        return api.calls[-1][1]

    @asynccontextmanager
    async def running(self, job):
        task = asyncio.create_task(job)
        try:
            async with asyncio.timeout(30):
                yield
        finally:
            task.cancel()
            with suppress(asyncio.CancelledError):
                await task

    async def test_worker_checks_every_source_and_again_when_asked(self):
        server = self.server()
        accounts = dict(nextcloud=dict(base_url="https://cloud.invalid", user="owner", password="unused"),
                        github=dict(token="unused-gh", owners=[]),
                        gitlab=dict(host="gitlab.invalid", token="unused-gl"), matrix=MATRIX,
                        buymeacoffee=dict(token="unused-bmc"),
                        mailboxes={"desk": dict(ACCOUNT, port=server.port), "other": {"address": "other@example.invalid"}})
        (self.folder / "accounts").write_text(json.dumps(accounts))
        (self.folder / "session").write_text(json.dumps(dict(token="unused-session")))
        settings = dict(listName="response", mailboxes=["desk"], skipAutomaticMail=True, interval=3600)
        self.enterContext(patch.dict(os.environ, CREDENTIALS_DIRECTORY=str(self.folder), STATE_DIRECTORY=str(self.folder),
                                     SOCIAL_SETTINGS=json.dumps(settings), LISTEN_PID=str(os.getpid()), LISTEN_FDS="1"))
        reader, writer = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
        self.enterContext(writer)
        self.enterContext(patch.object(social, "socket", SimpleNamespace(socket=Mock(return_value=reader))))
        calls, notifications, supporters = [], [], []
        tokens = {"https://api.github.com/": {"Authorization": "Bearer unused-gh"},
                  "https://gitlab.invalid/api/v4/": {"PRIVATE-TOKEN": "unused-gl"},
                  "https://developers.buymeacoffee.com/api/v1/": {"Authorization": "Bearer unused-bmc"},
                  "https://matrix.invalid/_matrix/client/v3/": {"Authorization": "Bearer unused-session"}}

        @asynccontextmanager
        async def get(url, *, headers, allow_redirects, **kwargs):
            self.assertFalse(allow_redirects)
            base = next(base for base in tokens if url.startswith(base))
            self.assertLessEqual(tokens[base].items(), headers.items())
            path = url.removeprefix(base)
            calls.append((base, path))
            if "gitlab" in base:
                raise ConnectionError("private details")
            if path == "sync" and "since" in kwargs["params"]:
                await asyncio.sleep(3600)
            data = {"user": ME, "user/repos": [], "notifications": list(notifications),
                    "account/whoami": {"user_id": MATRIX["me"]}, "supporters": {"data": list(supporters)},
                    "subscriptions": {"error": "No subscriptions"}}.get(path)
            if path == "sync":
                data = {"next_batch": "one", "rooms": {"join": {ROOM: {
                    "timeline": {"events": [bridged("first", "$first")]}}}}}
            elif path == "repos/owner/test/issues/1":
                data = dict(number=1, title="First", user=OTHER, created_at=projects.iso(NOW + 1))
            elif path == "repos/owner/test/issues/1/comments":
                data = []
            yield SimpleNamespace(status=200, headers={}, json=AsyncMock(return_value=data))

        @asynccontextmanager
        async def connection(**kwargs):
            yield SimpleNamespace(get=get)

        self.enterContext(patch.object(social.aiohttp, "ClientSession", connection))
        self.enterContext(patch.object(social, "Nextcloud", return_value=self.cloud.client))
        with self.assertLogs("social", level="WARNING") as logs:
            async with self.running(social.main()):
                self.assertTrue(await asyncio.to_thread(server.idling.wait, 10))
                server.add("INBOX", 1, headers("first") + b"First question")
                task = await self.cloud.writes.get()
                self.assertIn("DESCRIPTION:First question", task)
                self.assertIn("URL:https://matrix.to/#/!mail:test/$first", task)
                self.assertNotIn("mid:", task)
                while sum("gitlab" in base for base, _ in calls) < 2:
                    await asyncio.sleep(0.01)
                before = calls.count(("https://api.github.com/", "notifications"))
                self.assertEqual(before, 1)
                notifications.append(self.notification("issues/1", "subscribed"))
                writer.send(json.dumps(dict(site="github", host="github.com", project="owner/test")).encode())
                await asyncio.sleep(0.05)
                self.assertEqual(calls.count(("https://api.github.com/", "notifications")), before)
                writer.send(b'{"site":"all"}')
                self.assertIn("https://github.com/owner/test/issues/1", await self.cloud.writes.get())
                self.assertEqual(len(self.cloud.items), 2)
                self.assertTrue(await asyncio.to_thread(server.idling.wait, 10))
                # The provider missed the notification. A project poll leaves
                # mail alone, but a manual check must wake the idle mailbox.
                self.assertEqual(server.commands.count("IDLE"), 2)
                server.folders["INBOX"].append((2, headers("missed", subject="") + b"Missed question"))
                server.commands.clear()
                writer.send(b'{"site":"all","rescanMail":true}')
                self.assertIn("DESCRIPTION:Missed question", await self.cloud.writes.get())
                self.assertEqual(sum("BODY.PEEK[]" in cmd for cmd in server.commands), 1)
                self.assertEqual(sum("SEARCH SINCE" in cmd for cmd in server.commands), 2)
                self.assertEqual(len(self.cloud.items), 3)
                supporters.append(dict(support_id=1, supporter_name="Ada", support_note="Hello!",
                                       support_created_on=projects.iso(NOW + 3)))
                writer.send(b'{"site":"all"}')
                self.assertIn("SUMMARY:Buy Me a Coffee · Ada · Hello!", await self.cloud.writes.get())
        # GitLab failed twice for each kind of check. Each says so once.
        self.assertEqual(len(logs.output), 2)
        self.assertIn("GitLab", str(logs.output))
        self.assertNotIn("private details", str(logs.output))

    async def test_newer_reply_during_write_is_not_lost(self):
        self.state.record("mail", 1, 0, False, "Question", "https://example.invalid")
        put = self.cloud.client.put_object

        async def answer(*args, **kwargs):
            self.state.record("mail", 2, 1, True, "", "")
            return await put(*args, **kwargs)

        self.cloud.client.put_object = answer
        async with self.running(social.write_tasks(self.cloud.client, "response", self.state)):
            self.assertIn("NEEDS-ACTION", await self.cloud.writes.get())
            self.assertIn("COMPLETED", await self.cloud.writes.get())
            self.assertFalse(self.state.pending())

    async def test_answer_in_same_batch_and_own_only_activity(self):
        self.state.record("reply", 1, 0, False, "Question", "https://example.invalid/1")
        self.state.record("reply", 2, 1, True, "Reply", "")
        self.state.record("other", 3, 2, True, "My comment", "")
        await self.flush()
        self.assertEqual(self.cloud.todo().value("SUMMARY"), "Question")
        self.assertEqual(self.cloud.todo().value("STATUS"), "COMPLETED")

    async def test_create_once_complete_reopen_and_keep_user_edits(self):
        await self.flush()
        self.assertEqual(self.cloud.made, 1)
        self.state.record("a", 1, 1, False, "Test\nX: invalid", "https://example.invalid")
        await self.flush()
        self.assertEqual(self.cloud.todo().value("SUMMARY"), "Test X: invalid")
        href, = self.cloud.items
        todo = self.cloud.todo()
        todo.set_text("SUMMARY", "My title")
        todo.set_text("DESCRIPTION", "My notes")
        todo.set("PRIORITY", "1")
        self.cloud.items[href] = ('"edited"', dav.serialize(dav.new_calendar(todo)))
        self.state.record("a", 2, 1, True, "", "")
        self.cloud.conflict = True
        with self.assertLogs("social") as logs:
            self.assertEqual(await social.flush(self.cloud.client, "response", self.state), 1)
        self.assertNotIn("private details", str(logs.output))
        self.db.close()
        self.db = sqlite3.connect(self.folder / "state.db")
        self.addCleanup(self.db.close)
        self.state = social.State(self.db)
        await self.flush()
        self.assertEqual(self.cloud.todo().value("STATUS"), "COMPLETED")
        self.assertEqual(self.cloud.todo().value("PERCENT-COMPLETE"), "100")
        self.assertTrue(self.cloud.todo().value("COMPLETED"))
        self.state.record("a", 1, 1, False, "late repeat", "")
        self.assertFalse(self.state.pending())
        self.state.record("a", 3, 1, False, "follow-up", "")
        await self.flush()
        todo = self.cloud.todo()
        self.assertEqual(todo.value("SUMMARY"), "My title")
        self.assertEqual(todo.value("DESCRIPTION"), "My notes")
        self.assertEqual(todo.value("PRIORITY"), "1")
        self.assertEqual(todo.value("STATUS"), "NEEDS-ACTION")
        self.assertIsNone(todo.value("COMPLETED"))
        self.assertEqual(todo.value("PERCENT-COMPLETE"), "0")
        self.assertEqual(self.cloud.made, 1)

    async def test_list_is_found_after_a_rename_and_never_made_twice(self):
        def cal(name, href, **extra):
            return dict(dict(name=name, writable=True, href=href, components=["VTODO"]), **extra)
        lists = [cal("Response List", "/social/"), cal("Work", "/work/")]
        nc = SimpleNamespace(calendars=AsyncMock(return_value=lists), make_calendar=AsyncMock())
        self.assertEqual(await social.destination(nc, "response", self.state), "/social/")
        # Renamed again, while another list takes the old name.
        lists[:] = [cal("Answers", "/social/"), cal("response", "/new/")]
        self.assertEqual(await social.destination(nc, "response", self.state), "/social/")
        # A different list in the settings is a different list.
        lists.append(cal("Work", "/work/"))
        self.assertEqual(await social.destination(nc, "Work", self.state), "/work/")
        lists[:] = [cal("Response", "/response/", writable=False)]
        with self.assertRaises(ValueError):
            await social.destination(nc, "response", self.state)
        nc.make_calendar.assert_not_awaited()
        lists[:] = [cal("Response", "/response/", components=["VEVENT"])]
        nc.make_calendar.return_value = {"href": "/response-tasks/"}
        self.assertEqual(await social.destination(nc, "response", self.state), "/response-tasks/")
        nc.make_calendar.assert_awaited_once_with("response", ("VTODO",), slug="response-tasks")

    async def test_mail_is_checked_by_my_reply_and_returns_after_an_answer(self):
        server = self.server()
        server.add("INBOX", -90000, headers("before"))
        server.add("INBOX", 1, headers("a", subject="=?utf-8?q?Soru_=C3=A7ok?=") + b"First line\r\nNext line")
        await self.read_mail(server)
        self.assertEqual(self.cloud.todo().value("SUMMARY"), "reader@example.invalid · Soru çok")
        self.assertEqual(self.cloud.todo().value("DESCRIPTION"), "First line\nNext line")
        self.assertEqual(self.cloud.todo().value("URL"), "mid:a@test")
        # Written in any mail program, under any of my addresses.
        server.add("Sent", 2, headers("mine", "a", author="alias@example.invalid"))
        await self.read_mail(server)
        self.assertEqual(self.cloud.todo().value("STATUS"), "COMPLETED")
        server.add("INBOX", 3, headers("b", "a", "mine"))
        await self.read_mail(server)
        self.assertEqual(self.cloud.todo().value("STATUS"), "NEEDS-ACTION")
        # Some programs only name the message they answer.
        server.add("Sent", 4, headers("mine2", "b"))
        await self.read_mail(server)
        self.assertEqual(self.cloud.todo().value("STATUS"), "COMPLETED")
        self.assertFalse(self.state.pending())
        self.assertTrue(all(c.startswith(("CAPABILITY", "LOGIN", "LIST", "EXAMINE", "STATUS", "UID SEARCH", "UID FETCH"))
                            and ("FETCH" not in c or "PEEK" in c) for c in server.commands), server.commands)
        self.assertNotIn("SINCE", server.commands[-1] + server.commands[-2])

    async def test_mail_catches_up_from_installation_after_upgrade(self):
        server = self.server()
        server.add("INBOX", -1, headers("before"))
        server.add("INBOX", 1, b"From: Reader <reader@example.invalid>\r\nMessage-ID: <report@test>\r\n\r\n")
        server.add("INBOX", 2, headers("bulk", Precedence="bulk"))
        server.add("INBOX", 3, headers("copy", author=BOX))
        # An older worker started live checks later and advanced past this message.
        self.state.save("live_start_ms", (NOW + 10) * 1000)
        self.state.save(f"mail/{BOX}/inbox", "7:4")
        self.state = social.State(self.db)
        with self.assertLogs("social", level="INFO") as logs:
            await self.read_mail(server)
        self.assertIn("1 incoming and 0 sent. Skipped 1 automatic and 1 from me", str(logs.output))
        self.assertNotIn("@", str(logs.output))
        self.assertEqual(self.cloud.open(), {"mid:report@test"})
        self.assertEqual(self.cloud.todo().value("SUMMARY"), "reader@example.invalid · (no subject)")
        self.assertEqual(sum("BODY.PEEK[]" in cmd for cmd in server.commands), 1)
        server.commands.clear()
        await self.read_mail(server)
        self.assertIn("UID SEARCH UID 5:*", server.commands)
        self.assertEqual(self.cloud.writes.qsize(), 1)

    async def test_upgrade_refreshes_existing_mail_without_changing_its_status(self):
        server = self.server()
        for ident in ("open", "done", "deleted"):
            key = "mail/" + self.state.conversation([f"<{ident}@test>"])
            self.state.record(key, (NOW + 1) * 1000, 0, False,
                              "Mail · reader@example.invalid · Question", f"mid:{ident}@test")
            server.add("INBOX", 1, headers(ident) + b"Email text")
        await self.flush()
        server.add("INBOX", 3, headers("new", "open", subject="Re: Question") + b"Follow-up text")
        for href, (etag, ics) in list(self.cloud.items.items()):
            if "mid:deleted" in ics:
                del self.cloud.items[href]
            if "mid:done" in ics:
                self.cloud.items[href] = (etag, ics.replace("NEEDS-ACTION", "COMPLETED")
                                          .replace("DESCRIPTION:mid:done@test", "DESCRIPTION:My notes"))
        self.state.save(f"mail/{BOX}/inbox", "7:3")
        self.state.save(f"mail/{BOX}/since", NOW)
        self.state.save("matrix", "old-replies-only")
        self.state.save("live_start_ms", (NOW + 5) * 1000)
        self.state = social.State(self.db)
        params = await self.bridge(bridged("open", "$open"), bridged("done", "$done"), bridged("new", "$new"))
        self.assertNotIn("since", params)
        await self.read_mail(server, matrix=True)
        tasks = {t.value("STATUS"): t for t in self.cloud.todos()}
        self.assertEqual(len(self.cloud.items), 2)
        self.assertEqual(tasks["NEEDS-ACTION"].value("SUMMARY"), "reader@example.invalid · Re: Question")
        self.assertEqual(tasks["NEEDS-ACTION"].value("DESCRIPTION"), "Follow-up text")
        self.assertEqual(tasks["NEEDS-ACTION"].value("URL"), "https://matrix.to/#/!mail:test/$new")
        self.assertEqual(tasks["COMPLETED"].value("DESCRIPTION"), "My notes")
        self.assertEqual(tasks["COMPLETED"].value("URL"), "https://matrix.to/#/!mail:test/$done")
        self.assertFalse(self.state.pending())
        self.assertEqual((await self.bridge())["since"], "after")

    async def test_mail_link_tracks_the_exact_message_and_preserves_edits(self):
        server = self.server()
        wrong = [dict(bridged("a", "$fake"), sender="@elsewhere:test"),
                 dict(bridged("a", "$old"), origin_server_ts=(NOW - 1) * 1000),
                 bridged("a", "$copy", "other@example.invalid"),
                 bridged("a", "$attachment", msgtype="m.file"),
                 bridged("a", "$edit", **{"m.relates_to": {"rel_type": "m.replace"}})]
        await self.bridge(*wrong)
        await self.bridge(bridged("a", "$first", BOX.upper()), bridged("list", "$bulk"))
        self.state = social.State(self.db)
        self.assertFalse(self.state.pending())
        server.add("INBOX", 1, headers("a") + b"Hello, world;\r\n\r\nHow are you?")
        server.add("INBOX", 2, headers("list", Precedence="bulk"))
        await self.read_mail(server, matrix=True)
        todo = self.cloud.todo()
        self.assertEqual(todo.value("DESCRIPTION"), "Hello, world;\n\nHow are you?")
        self.assertEqual(todo.value("URL"), "https://matrix.to/#/!mail:test/$first")
        uid = todo.value("UID")
        server.add("INBOX", 3, headers("b", "a", author="other@example.invalid", subject="Re: Question")
                   + b"New text\x00\rURL:still text")
        await self.read_mail(server, matrix=True)
        todo = self.cloud.todo()
        self.assertEqual(todo.value("UID"), uid)
        self.assertEqual(todo.value("SUMMARY"), "other@example.invalid · Re: Question")
        self.assertEqual(todo.value("DESCRIPTION"), "New text\nURL:still text")
        self.assertIsNone(todo.value("URL"))
        todo.set("STATUS", "COMPLETED")
        todo.set_text("SUMMARY", "My title")
        todo.set_text("DESCRIPTION", "My notes")
        todo.set("PRIORITY", "1")
        href, = self.cloud.items
        self.cloud.items[href] = ('"hand"', dav.serialize(dav.new_calendar(todo)))
        event = bridged("b", "$reply+/=", **{"m.relates_to": {"rel_type": "m.thread", "event_id": "$first"}})
        await self.bridge(event, room="!mail/room:test")
        self.state = social.State(self.db)
        await self.flush()
        todo = self.cloud.todo()
        self.assertEqual(todo.value("URL"), "https://matrix.to/#/!mail%2Froom:test/$reply%2B%2F%3D")
        self.assertEqual(todo.value("STATUS"), "COMPLETED")
        self.assertEqual(dav.serialize(todo).count("https://matrix.to/"), 1)
        await self.bridge(bridged("a", "$replay"), bridged("c", "$new"))
        self.assertFalse(self.state.pending())
        server.add("INBOX", 4, headers("c", "b") + b"Another message")
        await self.read_mail(server, matrix=True)
        todo = self.cloud.todo()
        self.assertEqual(todo.value("STATUS"), "NEEDS-ACTION")
        self.assertEqual(todo.value("URL"), "https://matrix.to/#/!mail:test/$new")
        self.assertEqual(todo.value("SUMMARY"), "My title")
        self.assertEqual(todo.value("DESCRIPTION"), "My notes")
        self.assertEqual(todo.value("PRIORITY"), "1")

    async def test_link_during_write_survives_a_restart_and_conflict(self):
        server = self.server()
        server.add("INBOX", 1, headers("a") + b"Private text")
        put = self.cloud.client.put_object

        async def arrive(*args, **kwargs):
            await self.bridge(bridged("a", "$event"))
            return await put(*args, **kwargs)

        self.cloud.client.put_object = arrive
        await self.read_mail(server, matrix=True)
        self.assertIsNone(self.cloud.todo().value("URL"))
        self.assertNotIn("Private text", str(list(self.db.iterdump())))
        self.cloud.client.put_object = put
        self.cloud.conflict = True
        with self.assertLogs("social") as logs:
            self.assertEqual(await social.flush(self.cloud.client, "response", self.state), 1)
        self.assertNotIn("Private text", str(logs.output))
        self.state = social.State(self.db)
        await self.flush()
        self.assertEqual(self.cloud.todo().value("URL"), "https://matrix.to/#/!mail:test/$event")
        self.assertEqual(self.cloud.todo().value("DESCRIPTION"), "Private text")
        self.assertFalse(self.state.pending())

    def test_mail_text_decodes_mime_and_leaves_out_attachments_and_markup(self):
        msg = EmailMessage()
        msg.set_content("Héllo!\n\nAnother line.", charset="iso-8859-1", cte="quoted-printable")
        msg.add_alternative("<p>Duplicate text</p>", subtype="html")
        msg.add_attachment("Private attachment", filename="notes.txt")
        self.assertEqual(mail.body_text(msg.as_bytes()), "Héllo!\n\nAnother line.")
        html = EmailMessage()
        html.set_content("<head><title>Ignored</title><style>p{}</style></head><p>Hi &amp; hello</p>"
                         "<div>Next<br>line</div><script>ignored</script>", subtype="html", cte="base64")
        self.assertEqual(mail.body_text(html.as_bytes()), "Hi & hello\nNext\nline")
        empty = EmailMessage()
        empty.set_content(" ")
        empty.add_alternative("<p>Only HTML has text</p>", subtype="html")
        self.assertEqual(mail.body_text(empty.as_bytes()), "Only HTML has text")
        self.assertEqual(mail.body_text(b"Content-Type: application/octet-stream\r\n\r\nblob"), "")
        self.assertEqual(mail.body_text(b"Content-Type: text/plain; charset=not-real\r\n\r\nHey"), "Hey")

    async def test_mail_i_start_is_listed_once_someone_answers(self):
        server = self.server()
        server.add("Sent", 1, headers("mine"))
        server.add("INBOX", 1, headers("copy", author=BOX.upper()))
        await self.read_mail(server)
        self.assertFalse(self.cloud.items)
        server.add("INBOX", 2, headers("b", "mine"))
        await self.read_mail(server)
        self.assertEqual(self.cloud.open(), {"mid:b@test"})

    async def test_checked_by_hand_stays_checked_until_the_next_message(self):
        server = self.server()
        server.add("INBOX", 1, headers("a"))
        await self.read_mail(server)
        (href, (_, ics)), = self.cloud.items.items()
        self.cloud.items[href] = ('"hand"', ics.replace("STATUS:NEEDS-ACTION", "STATUS:COMPLETED\r\nCOMPLETED:20270115T000000Z"))
        # The server renumbers its folders, so every message is read again.
        server.validity = 8
        await self.read_mail(server)
        self.assertFalse(self.cloud.open())
        server.add("INBOX", 2, headers("b", "a"))
        await self.read_mail(server)
        self.assertEqual(len(self.cloud.open()), 1)

    async def test_automatic_mail_is_left_out_unless_wanted(self):
        server = self.server(sent=None)
        for when, extra in enumerate((
                dict(List_Unsubscribe="<mailto:x@test>"), dict(Precedence="Bulk"), dict(Auto_Submitted="auto-replied"),
                dict(author="Shop <no-reply@test>"), dict(author="noreply+12@test"), dict(author="mailer-daemon@test"),
                dict(author="team.do-not-reply@test")), 1):
            server.add("INBOX", when, headers(f"robot{when}", **extra))
        server.add("INBOX", 20, headers("person", author="norepley@test", Auto_Submitted="no"))
        with self.assertLogs("social") as logs:
            await self.read_mail(server)
        self.assertIn("no Sent folder", str(logs.output))
        self.assertEqual(self.cloud.open(), {"mid:person@test"})
        self.db.execute("DELETE FROM cursors WHERE source LIKE 'mail/%'")
        with self.assertLogs("social"):
            await self.read_mail(server, skip=False)
        self.assertEqual(len(self.cloud.open()), 8)

    async def test_coffee_message_alerts_survive_the_automatic_mail_filter(self):
        server = self.server()
        sender = "Buy Me a Coffee <no-reply@buymeacoffee.com>"
        subject = "Ada sent you a message"
        server.add("INBOX", 1, headers("coffee", author=sender, subject=subject,
                                       Auto_Submitted="auto-generated") + b"Can I use this?")
        server.add("INBOX", 2, headers("payment", author=sender, subject="Your payout is on its way"))
        server.add("INBOX", 3, headers("newsletter", author=sender, subject="Try our new message settings",
                                       List_Unsubscribe="<mailto:x@test>"))
        server.add("INBOX", 4, headers("unrelated", author="no-reply@buymeacoffee.com.example.invalid",
                                       subject=subject))
        # The previous filter already passed over the alert. The Matrix link
        # arrived before the upgrade, while the message was still ignored.
        await self.bridge(bridged("coffee", "$coffee"))
        self.state.save(f"mail/{BOX}/details-since", NOW)
        self.state.save(f"mail/{BOX}/inbox", "7:4")
        self.state = social.State(self.db)
        await self.read_mail(server, matrix=True)
        self.assertEqual(self.cloud.open(), {"https://matrix.to/#/!mail:test/$coffee"})
        self.assertEqual(self.cloud.todo().value("DESCRIPTION"), "Can I use this?")
        self.assertEqual(sum("BODY.PEEK[]" in cmd for cmd in server.commands), 1)
        server.commands.clear()
        server.add("INBOX", 5, headers("new", author="notifications@MAIL.buymeacoffee.com",
                                       subject="New message from Reader", Precedence="bulk"))
        await self.read_mail(server, matrix=True)
        self.assertIn("UID SEARCH UID 5:*", server.commands)
        self.assertEqual(self.cloud.writes.qsize(), 2)

    async def test_mail_without_idle_or_with_a_refused_login(self):
        server = self.server()
        server.idle = False
        wake = asyncio.Event()
        watching = mail.watch(self.state, dict(ACCOUNT, port=server.port), {BOX}, True, 3600, wake=wake)
        await anext(watching)
        server.add("INBOX", 1, headers("missed"))
        self.state.save(f"mail/{BOX}/inbox", "7:1")
        waiting = asyncio.create_task(anext(watching))
        await asyncio.sleep(0)
        wake.set()
        await asyncio.wait_for(waiting, 10)
        await watching.aclose()
        self.assertEqual([item["url"] for item in self.state.pending()], ["mid:missed@test"])
        self.assertNotIn("IDLE", server.commands)
        server.refuse = True
        with self.assertRaises(mail.MailLoginRefused) as caught:
            mail.Mailbox(dict(ACCOUNT, port=server.port))
        self.assertNotIn("private", str(caught.exception))
        pauses = AsyncMock(side_effect=[None] * 8 + [asyncio.CancelledError])

        async def follow():
            raise mail.MailLoginRefused
            yield

        with patch.object(social.asyncio, "sleep", pauses), self.assertLogs("social") as logs, \
                self.assertRaises(asyncio.CancelledError):
            await social.reconnect("Mailbox 1", follow)
        self.assertEqual(len(logs.output), 1)
        self.assertEqual([call.args[0] for call in pauses.await_args_list], [5, 10, 20, 40, 80, 160, 320, 600, 600])

    def test_mailbox_selection_and_links(self):
        boxes = {"desk": ACCOUNT, "a": dict(ACCOUNT, address="me@one.test"), "b": dict(ACCOUNT, address="Me@two.test"),
                 "hidden": {"address": "me@three.test"}}
        self.assertEqual(set(mail.selected(boxes, ["DESK"])), {BOX})
        self.assertEqual(set(mail.selected(boxes, ["me@two.test"])), {"me@two.test"})
        self.assertEqual(set(mail.selected(boxes, ["me", "desk"])), {"me@one.test", "me@two.test", BOX})
        with self.assertLogs("social") as logs:
            self.assertEqual(set(mail.selected(boxes, ["typo", "desk"])), {BOX})
        self.assertIn("typo", str(logs.output))
        self.assertEqual(mail.link(dict(ACCOUNT, host="imap.gmail.com"), "<a+b/c@test>"),
                         "https://mail.google.com/mail/#search/rfc822msgid:a%2Bb%2Fc@test")
        ids = [f"<{n}@test>" for n in range(90)]
        self.assertEqual(mail.message_ids(" ".join(ids)), ids[:1] + ids[-50:])

    async def test_reply_from_matrix_checks_the_mail(self):
        server = self.server()
        server.add("INBOX", 1, headers("a"))
        await self.read_mail(server)
        sent = notice("$receipt", 2, "$mine", "<a@test>")
        events, sender = [], "@other:test"

        async def get(path, **params):
            if path == "/account/whoami":
                return {"user_id": MATRIX["me"]}
            if path == "/sync":
                self.assertEqual(json.loads(params["filter"])["room"]["timeline"]["senders"], [MATRIX["bot"]])
                return {"next_batch": "t", "rooms": {"join": {ROOM: {"timeline": {"events": events}}}}}
            self.assertTrue(path.endswith("/event/%24mine"))
            return dict(type="m.room.message", sender=sender,
                        content={"m.relates_to": {"rel_type": "m.thread", "event_id": "$first"}})

        async def sync():
            self.state.save("matrix/mail", "s")
            watching = chat.watch(SimpleNamespace(get=get), self.state, MATRIX, {BOX})
            await anext(watching)
            await watching.aclose()
            await self.flush()

        for wrong in (sent, dict(sent, content=dict(sent["content"], body="Email to reader has been queued")),
                      dict(sent, sender="@postmoogle:elsewhere"), dict(sent, origin_server_ts=(NOW - 1) * 1000)):
            events = [wrong]
            await sync()
            self.assertTrue(self.cloud.open())
            sender = MATRIX["me"]
        events = [sent]
        await sync()
        self.assertFalse(self.cloud.open())
        server.add("INBOX", 3, headers("b", "a"))
        await self.read_mail(server)
        self.assertEqual(len(self.cloud.open()), 1)
        with self.assertRaises(ValueError):
            await anext(chat.watch(SimpleNamespace(get=AsyncMock(return_value={"user_id": "@other:test"})),
                                   self.state, MATRIX, None))

    async def test_matrix_replies_missed_while_away(self):
        get = AsyncMock(return_value={"chunk": [{"event_id": "$missed"}], "end": "old"})
        events = await chat.timeline(SimpleNamespace(get=get), "/rooms/x", {
            "limited": True, "prev_batch": "gap", "events": []}, "old", {}, 0)
        self.assertEqual(events, [{"event_id": "$missed"}])

    async def test_upgrade_drops_waiting_matrix_mail(self):
        self.state.record("mail/room/queued", NOW * 1000, 0, False, "Old", "https://matrix.to/#/!room:test/$old")
        self.state = social.State(self.db)
        self.assertFalse(self.state.pending())

    async def test_coffee_messages_are_listed_once(self):
        def support(ident, when, note, **extra):
            return dict(dict(support_id=ident, support_note=note, supporter_name=None, payer_name="Reader",
                             support_created_on=projects.iso(NOW + when).replace("T", " ").rstrip("Z")), **extra)
        first = [support(4, 9, "Thanks!\nWill it run on X?"), support(3, 8, None)]
        site = Site({
            "/supporters": lambda page: {"last_page": 3, "data": [first, [support(2, 7, "Hi", supporter_name="Ada"),
                support(1, -9 * 86400, "Old")], [support(0, -10 * 86400, "Older")]][page - 1]},
            "/subscriptions": lambda page, status: {"data": [dict(
                subscription_id=4, subscription_message="Joined", payer_name=None,
                subscription_created_on=projects.iso(NOW).replace("T", " ").rstrip("Z"))]},
        })
        for _ in range(2):
            await coffee.check(site, self.state)
            await self.flush()
        self.assertEqual({todo.value("SUMMARY") for todo in self.cloud.todos()}, {
            "Buy Me a Coffee · Reader · Thanks! Will it run on X?", "Buy Me a Coffee · Ada · Hi",
            "Buy Me a Coffee · Someone · Joined"})
        await coffee.check(Site({"/supporters": lambda page: {"error": "No supporters"},
                                 "/subscriptions": lambda **params: {}}), self.state)

    async def test_coffee_catches_up_from_installation_after_upgrade(self):
        self.state.save("live_start_ms", (NOW + 3 * 86400) * 1000)
        self.state = social.State(self.db)
        site = Site({
            "/supporters": {"data": [
                dict(support_id=2, support_note="Question", support_created_on=projects.iso(NOW + 1)),
                dict(support_id=1, support_note="Old", support_created_on=projects.iso(NOW - 1))]},
            "/subscriptions": {"data": []},
        })
        await coffee.check(site, self.state)
        await self.flush()
        self.assertEqual(self.cloud.todo().value("SUMMARY"), "Buy Me a Coffee · Someone · Question")
        (href, (_, ics)), = self.cloud.items.items()
        self.cloud.items[href] = ('"hand"', ics.replace("NEEDS-ACTION", "COMPLETED"))
        self.state = social.State(self.db)
        await coffee.check(site, self.state)
        await self.flush()
        self.assertEqual(self.cloud.todo().value("STATUS"), "COMPLETED")
        self.assertEqual(self.cloud.writes.qsize(), 1)

    @staticmethod
    def notification(subject, reason, when=1, kind="Issue", ident=1):
        return dict(id=str(ident), reason=reason, updated_at=projects.iso(NOW + when),
                    repository=dict(id=7, full_name="owner/test"),
                    subject=dict(title="A title", type=kind,
                                 url=subject and "https://api.github.com/repos/owner/test/" + subject))

    @staticmethod
    def comment(ident, user, when, **extra):
        return dict(id=ident, user=user, created_at=projects.iso(NOW + when), **extra)

    async def github(self, data):
        site = Site({"/user": ME, **data})
        await projects.github(site, self.state, self.tasks)
        await self.flush()
        return site

    async def test_failed_builds_once_from_bridge_and_account_checks(self):
        reader, writer = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
        self.enterContext(reader)
        self.enterContext(writer)
        wakes = [asyncio.Event(), asyncio.Event()]
        gl = dict(site="gitlab", host="gitlab.invalid", project="team/app", pipeline=34,
                  ref="topic", url="https://gitlab.invalid/team/app/-/pipelines/34")
        gh = dict(site="github", host="github.com", project="owner/app", run=12)
        other = dict(gl, project="external/app", pipeline=35, url="")
        async with self.running(social.listen(reader, self.state, wakes)):
            with self.assertLogs("social") as logs:
                for event in (gl, gh, gl, other, dict(site="gitlab", host="gitlab.invalid", project="team/app"), []):
                    writer.send(json.dumps(event).encode())
                while not logs.output:
                    await asyncio.sleep(0)
            self.assertFalse(any(wake.is_set() for wake in wakes))
            writer.send(b'{"site":"all"}')
            for wake in wakes:
                await wake.wait()
        await self.flush()
        self.assertEqual(len(self.cloud.items), 3)
        self.assertIn("https://gitlab.invalid/external/app/-/pipelines/35", str(self.cloud.items))
        when = projects.iso(NOW + 2)
        run = dict(id=12, name="Tests", conclusion="failure", updated_at=when, created_at=when)
        pipeline = dict(id=34, ref="topic", status="failed", updated_at=when, web_url=gl["url"])
        repo = dict(id=42, full_name="Owner/App", owner=ME)
        site = Site({
            "/user": ME, "/user/repos": [repo, dict(repo, id=43, full_name="Owner/Old", archived=True),
                                         dict(repo, id=44, full_name="Owner/Off"), dict(repo, id=45, full_name="Else/X", owner=OTHER)],
            "/repos/Owner/Off/actions/runs": refused(404),
            "/repos/Owner/App/actions/runs": {"workflow_runs": [
                run, dict(run, id=13, conclusion="success"), dict(run, id=14, conclusion="cancelled"),
                dict(run, id=15, updated_at=projects.iso(NOW - 1)), dict(run, id=16)]},
            "/projects": [dict(id=8, path_with_namespace="team/app"), dict(id=9, path_with_namespace="x", jobs_enabled=False)],
            "/projects/8/pipelines": [
                pipeline, dict(pipeline, id=36, status="canceled"), dict(pipeline, id=37, status="success"),
                dict(pipeline, id=38, updated_at=projects.iso(NOW - 1)), dict(pipeline, id=39, web_url="")],
            # Built in the project that received it, where I'm not a member.
            "/merge_requests": [dict(iid=5, project_id=70, references=dict(full="big/project!5"))],
            "/projects/70/merge_requests/5/pipelines": [
                pipeline, dict(pipeline, id=71, web_url="https://gitlab.invalid/big/project/-/pipelines/71"),
                dict(pipeline, id=72, status="running")],
        })
        for _ in range(2):
            await projects.github_builds(site, self.state, [])
            await projects.gitlab_builds(site, self.state, gl["host"])
        self.assertEqual({row["url"] for row in self.state.pending()}, {
            "https://github.com/Owner/App/actions/runs/16", "https://gitlab.invalid/team/app/-/pipelines/39",
            "https://gitlab.invalid/big/project/-/pipelines/71"})

    async def test_long_running_workflow_fails_after_leaving_first_page(self):
        repo = dict(full_name="Owner/app", id=8)
        running = dict(id=7, conclusion=None, created_at=projects.iso(NOW))
        newer = dict(conclusion="success", created_at=projects.iso(NOW + 1))
        later = NOW + 2 * 86400
        answers = [[running], [dict(newer, id=i) for i in range(10, 110)],
                   [dict(running, conclusion="failure", updated_at=projects.iso(later))]]
        site = Site({"/repos/Owner/app/actions/runs": lambda **params: {"workflow_runs": answers.pop(0)}})
        await projects.github_project_builds(site, self.state, repo, NOW)
        self.assertFalse(self.state.pending())
        await projects.github_project_builds(site, social.State(self.db), repo, later)
        self.assertEqual(site.calls[-1][1]["page"], 2)
        self.assertEqual(self.state.pending()[0]["url"], "https://github.com/Owner/app/actions/runs/7")

    async def test_github_notification_reply_and_answer(self):
        base = "/repos/owner/test/"
        comments = [self.comment(1, OTHER, 2)]
        data = {"/notifications": [self.notification("issues/5", "subscribed")],
                base + "issues/5": dict(title="Question", user=OTHER, created_at=projects.iso(NOW + 1)),
                base + "issues/5/comments": comments}
        site = await self.github(data)
        self.assertEqual(site.calls[1], ("/notifications", dict(page=1, per_page=50, all="true", since=projects.iso(NOW))))
        self.assertEqual(self.cloud.todo().value("SUMMARY"), "GitHub · owner/test issue #5 · Question")
        self.assertEqual(self.cloud.open(), {"https://github.com/owner/test/issues/5"})
        # My own answer sends no notification. The open task finds it, even
        # after I rename the account.
        data["/notifications"] = []
        comments.append(self.comment(2, dict(ME, login="Renamed"), 3))
        await self.github(data)
        self.assertFalse(self.cloud.open())
        self.assertEqual(self.cloud.todo().value("STATUS"), "COMPLETED")
        # A checked task needs no more reading.
        site = await self.github(data)
        self.assertEqual([path for path, _ in site.calls], ["/user", "/notifications"])
        comments.append(self.comment(3, OTHER, 4))
        data["/notifications"] = [self.notification("issues/5", "comment", 4)]
        await self.github(data)
        self.assertEqual(self.cloud.open(), {"https://github.com/owner/test/issues/5"})
        self.assertEqual(len(self.cloud.items), 1)

    async def test_github_open_task_is_read_only_when_it_changed(self):
        base = "/repos/owner/test/"
        self.state.record("github/7/5", 1, 0, False, "Old", "https://github.com/owner/test/issues/5")
        await self.flush()
        item = dict(title="Question", user=OTHER, created_at=projects.iso(NOW))
        site = Site({"/user": ME, "/notifications": [], base + "issues/5": item, base + "issues/5/comments": refused(500)})
        with self.assertRaises(aiohttp.ClientResponseError):
            await projects.github(site, self.state, self.tasks)
        # The failed read is repeated, though the issue is the same.
        site.data[base + "issues/5/comments"] = []
        for _ in range(3):
            await projects.github(site, self.state, self.tasks)
        self.assertEqual([path for path, _ in site.calls].count(base + "issues/5/comments"), 2)

    async def test_github_reviews_discussions_commits_and_old_mentions(self):
        base = "/repos/owner/test/"
        old = projects.iso(NOW - 40 * 86400)
        review = dict(id=8, user=ME, submitted_at=projects.iso(NOW + 5), body="", state="APPROVED")
        reviews = [dict(review, user=OTHER)]
        data = {
            "/notifications": [
                self.notification("pulls/6", "review_requested"),
                self.notification("discussions/7", "mention", kind="Discussion"),
                self.notification("commits/abcdef0123", "author", kind="Commit"),
                self.notification("issues/9", "mention"), self.notification("issues/10", "state_change"),
                self.notification("issues/11", "mention"), self.notification("issues/12", "comment"),
                self.notification(None, "ci_activity", kind="CheckSuite"),
                self.notification("releases/3", "subscribed", kind="Release"),
                self.notification(None, "invitation", kind="RepositoryInvitation", ident=44)],
            base + "issues/6": dict(title="Change", user=OTHER, created_at=old), base + "issues/6/comments": [],
            base + "pulls/6/comments": [], base + "pulls/6/reviews": reviews,
            base + "discussions/7": dict(title="Idea", user=OTHER, created_at=old),
            base + "discussions/7/comments": [self.comment(70, ME, -9), self.comment(71, OTHER, 1, parent_id=70)],
            base + "commits/abcdef0123": dict(sha="abcdef0123"),
            base + "commits/abcdef0123/comments": [self.comment(80, OTHER, 1)],
            # Mentioned long ago and never answered, only closed, or answered already.
            base + "issues/9": dict(title="Old", user=OTHER, created_at=old), base + "issues/9/comments": [],
            base + "issues/10": dict(title="Closed", user=OTHER, created_at=old), base + "issues/10/comments": [],
            base + "issues/11": dict(title="Answered", user=OTHER, created_at=old),
            base + "issues/11/comments": [self.comment(90, ME, -80000)],
            base + "issues/12": refused(404),
        }
        await self.github(data)
        pages = {"pull/6", "discussions/7", "commit/abcdef0123", "issues/9"}
        self.assertEqual(self.cloud.open(), {"https://github.com/owner/test/" + page for page in pages}
                         | {"https://github.com/owner/test"})
        # Approving without a message answers the request.
        reviews.append(review)
        data["/notifications"] = []
        await self.github(data)
        self.assertNotIn("https://github.com/owner/test/pull/6", self.cloud.open())

    async def test_late_notification_and_broken_conversation(self):
        base = "/repos/owner/test/"
        self.state.save("github/notifications", NOW + 5000)
        data = {"/notifications": [self.notification("issues/1", "comment"), self.notification("issues/2", "comment", 5000)],
                base + "issues/1": refused(500),
                base + "issues/2": dict(title="Late", user=ME, created_at=projects.iso(NOW)),
                base + "issues/2/comments": [self.comment(1, OTHER, 1000)]}
        with self.assertRaises(aiohttp.ClientResponseError):
            await self.github(data)
        await self.flush()
        self.assertEqual(self.cloud.open(), {"https://github.com/owner/test/issues/2"})
        # Nothing is skipped until every conversation was read.
        self.assertEqual(self.state.cursor("github/notifications"), str(NOW + 5000))

    async def test_gitlab_projects_mentions_and_own_requests(self):
        host = "gitlab.invalid"
        def item(number, project, name, mark="#", when=1, author=OTHER, **extra):
            return dict(iid=number, project_id=project, title="Fix it", created_at=projects.iso(NOW + when),
                        updated_at=projects.iso(NOW + when), author=author, references=dict(full=f"{name}{mark}{number}"), **extra)
        mine = item(3, 70, "big/project", "!", -500, ME)
        asked = item(4, 70, "big/project", "#", -500)
        notes = []
        todo = dict(target_type="Issue", action_name="mentioned", created_at=projects.iso(NOW + 1), target=asked,
                    project=dict(path_with_namespace="big/project"))
        data = {
            "/user": ME, "/projects": [dict(id=9, path_with_namespace="team/sub/app"),
                                       dict(id=10, path_with_namespace="team/quiet", issues_enabled=False,
                                            merge_requests_access_level="disabled")],
            "/projects/9/issues": [item(2, 9, "team/sub/app")], "/projects/9/issues/2/notes": [],
            "/projects/9/merge_requests": [item(2, 9, "team/sub/app", "!")], "/projects/9/merge_requests/2/notes": notes,
            "/issues": [], "/merge_requests": lambda scope, **params: [mine] if scope == "created_by_me" else [],
            "/projects/70/merge_requests/3/notes": [dict(id=31, author=OTHER, created_at=projects.iso(NOW + 1))],
            "/todos": [todo, dict(todo, action_name="build_failed"), dict(todo, created_at=projects.iso(NOW - 9000), target=None)],
            "/projects/70/issues/4/notes": [],
        }
        site = Site(data)

        async def check():
            await projects.gitlab(site, self.state, host, self.tasks)
            await self.flush()

        await check()
        app, big = f"https://{host}/team/sub/app/-/", f"https://{host}/big/project/-/"
        self.assertEqual(self.cloud.open(), {app + "issues/2", app + "merge_requests/2",
                                             big + "merge_requests/3", big + "issues/4"})
        self.assertIn("scope", site.calls[2][1])
        notes.insert(0, dict(id=12, author=ME, created_at=projects.iso(NOW + 2)))
        notes.insert(0, dict(id=13, author=OTHER, created_at=projects.iso(NOW + 3), system=True))
        # I answered the mention, which also cleared GitLab's to-do.
        data["/todos"] = []
        data["/projects/70/issues/4/notes"].append(dict(id=41, author=ME, created_at=projects.iso(NOW + 4)))
        for number, kind, answer in ((4, "issues", dict(asked, updated_at=projects.iso(NOW + 4))), (3, "merge_requests", mine)):
            data[f"/projects/big%2Fproject/{kind}/{number}"] = answer
        for kind in ("issues", "merge_requests"):
            data[f"/projects/team%2Fsub%2Fapp/{kind}/2"] = data[f"/projects/9/{kind}"][0]
        await check()
        self.assertEqual(self.cloud.open(), {app + "issues/2", big + "merge_requests/3"})
        notes.insert(0, dict(id=14, author=OTHER, created_at=projects.iso(NOW + 4)))
        await check()
        self.assertIn(app + "merge_requests/2", self.cloud.open())
        self.assertEqual(len(self.cloud.items), 4)

    async def test_checks_wait_for_limits_and_report_each_problem_once(self):
        problems = [refused(429, **{"Retry-After": "900"}), refused(429, **{"Retry-After": "900"}), None, refused(502)]
        waits, wake = [], asyncio.Event()

        async def check():
            wake.set()
            if not problems:
                raise asyncio.CancelledError
            problem = problems.pop(0)
            if problem:
                raise problem

        with patch.object(social.asyncio, "sleep", AsyncMock(side_effect=waits.append)), \
                self.assertLogs("social") as logs, self.assertRaises(asyncio.CancelledError):
            await social.every(60, "GitHub", check, wake)
        self.assertEqual(waits, [900, 900, 0])
        self.assertEqual([line.split(":", 2)[2] for line in logs.output], [
            "GitHub failed (HTTP 429), will retry", "GitHub works again", "GitHub failed (HTTP 502), will retry"])
        reset = refused(403, **{"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": str(NOW + 70)})
        self.assertEqual(projects.retry_after(reset), 70)
        self.assertEqual(projects.retry_after(ConnectionError()), 0)

    async def test_reader_keeps_the_token_home_and_reuses_unchanged_answers(self):
        base, seen = "https://api.invalid", []
        answers = [(301, {"Location": base + "/repositories/7"}, None), (200, {"ETag": '"one"'}, {"id": 1, "big": 2}),
                   (304, {}, None), (302, {"Location": "https://elsewhere.invalid/"}, None), (403, {}, None)]

        @asynccontextmanager
        async def get(url, *, headers, **kwargs):
            seen.append((url, headers.get("If-None-Match")))
            status, extra, data = answers.pop(0)
            yield SimpleNamespace(status=status, headers=extra, json=AsyncMock(return_value=data), request_info=None,
                                  text=AsyncMock(return_value="You exceeded a secondary RATE LIMIT"))

        def failure(info, history, *, status, headers):
            return refused(status, **headers)

        reader = social.Reader(SimpleNamespace(get=get), base, {"Authorization": "x"})
        keep = lambda data: {"id": data["id"]}
        self.assertEqual(await reader.cached("/a", keep), ({"id": 1}, True))
        self.assertEqual(await reader.cached("/a", keep), ({"id": 1}, False))
        self.assertEqual(seen, [(base + "/a", None), (base + "/repositories/7", None), (base + "/a", '"one"')])
        with patch.object(social.aiohttp, "ClientResponseError", side_effect=failure):
            for status in (302, 429):
                with self.assertRaises(Exception) as caught:
                    await reader.get("/a")
                self.assertEqual(caught.exception.status, status)
        self.assertTrue(all(url.startswith(base) for url, _ in seen))

    async def test_paging(self):
        api = SimpleNamespace(get=AsyncMock(side_effect=[list(range(100)), [100]]))
        self.assertEqual([i async for i in projects.pages(api, "/projects")], list(range(101)))
        self.assertEqual(api.get.await_args.kwargs["page"], 2)

    def test_private_account_selection(self):
        accounts = dict(gitItem="hub", primaryItem="server-owner",
                        mailboxes={"work": "mail-work", "spare": "mail-spare", "Desk": "mail-desk"},
                        legacyNames={"server-owner": "matrix-server-owner", "mail-work": "matrix-mail-work"})
        login = dict(imapHost="imap.invalid", imapPort=143, imapSsl=False)
        items = {
            "config-accounts": {"settings": json.dumps(accounts)},
            "config-services": {"settings": json.dumps({"githubOwners": ["Owner", "team"]})},
            "host-local": {"ip": "127.0.0.1"}, "key-tailscale": {"tailnet": "example.invalid"},
            "matrix-server-owner": {"user": "owner", "password": "unused"},
            "matrix-mail-work": dict(login, mail=BOX, password="excluded", key="app-password"),
            "mail-spare": dict(login, mail="spare@example.invalid", password="excluded"),
            "mail-desk": dict(login, mail="Me@example.invalid", password="plain", imapSsl=True),
            "login-server-admin": {"user": "admin", "password": "excluded"},
            "hub": {"key": "unused"}, "gitlab.com": {"host": "gitlab.invalid", "key": "unused"},
        }

        def select(*follow):
            result = subprocess.check_output([
                "jq", "-e", "--arg", "host", "local", "--arg", "port", "8001", "--arg", "matrixPort", "8008",
                "--argjson", "follow", json.dumps(follow), "--arg", "bot", "test",
                "-f", ROOT / "matrix/system/social/accounts.jq",
            ], input=json.dumps({"items": items}).encode())
            self.assertNotIn(b"excluded", result)
            return json.loads(result)

        config = select("WORK", "me")
        self.assertEqual(config["github"]["owners"], ["Owner", "team"])
        self.assertEqual(config["mailboxes"], {
            "work": dict(address=BOX, host="imap.invalid", port=143, ssl=False, password="app-password"),
            "spare": dict(address="spare@example.invalid"),
            "Desk": dict(address="Me@example.invalid", host="imap.invalid", port=143, ssl=True, password="plain")})
        self.assertEqual(set(mail.selected(config["mailboxes"], ["WORK", "me"])), {BOX, "me@example.invalid"})
        self.assertEqual(set(mail.selected(select(BOX)["mailboxes"], [BOX])), {BOX})
        # The project's dashed name is neither its address name nor its alias.
        items["mail-desk"]["mail"] = "helpdesk@example.invalid"
        wrong = select("help-desk")["mailboxes"]
        self.assertFalse(any("password" in account for account in wrong.values()))
        with self.assertLogs("social", level="WARNING") as logs:
            self.assertEqual(mail.selected(wrong, ["help-desk"]), {})
        self.assertIn("No mailbox matches", str(logs.output))
        # Follow the actual alias without giving the worker a second account's
        # password just because its address starts with the same name.
        items["mail-spare"]["mail"] = "desk@example.invalid"
        chosen = select("desk")["mailboxes"]
        self.assertEqual(chosen["spare"], {"address": "desk@example.invalid"})
        self.assertEqual(set(mail.selected(chosen, ["desk"])), {"helpdesk@example.invalid"})
        self.assertIsNone(config["buymeacoffee"])
        items["buymeacoffee.com"] = {"password": "excluded"}
        self.assertIsNone(select("work")["buymeacoffee"])
        items["buymeacoffee.com"]["key"] = "coffee"
        self.assertEqual(select("work")["buymeacoffee"], {"token": "coffee"})
        items["key-buymeacoffee"] = {"key": "new-coffee", "notes": "excluded"}
        self.assertEqual(select("work")["buymeacoffee"], {"token": "new-coffee"})
        del items["buymeacoffee.com"]
        self.assertEqual(select("work")["buymeacoffee"], {"token": "new-coffee"})
        items["key-buymeacoffee"]["key"] = "  "
        self.assertIsNone(select("work")["buymeacoffee"])
        self.assertEqual(config["matrix"]["me"], "@admin:local.example.invalid")
        self.assertEqual(config["nextcloud"]["user"], "owner")
        dav.Nextcloud(None, **config["nextcloud"])


if __name__ == "__main__":
    unittest.main()
