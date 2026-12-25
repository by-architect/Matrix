"""Offline checks for the reply tracker, using fictional users and real calendar data."""

import asyncio
from contextlib import asynccontextmanager, suppress
import json
import os
from pathlib import Path
import socket
import sqlite3
import subprocess
import sys
import tempfile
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
    import social
    import mail
    import projects


NOW = 1800000000
ME = {"id": 1, "login": "Owner"}
OTHER = {"id": 2, "login": "Owner-2"}
BOX = "work@example.invalid"
ROOM = "!mail:test"
MATRIX = dict(me="@owner:test", bot="@postmoogle:test", url="https://matrix.invalid",
              mailboxes={"desk": BOX, "other": "other@example.invalid"})


def message(event, when, *, author="reader@example.invalid", root=None, notice=False):
    content = {
        "msgtype": "m.notice" if notice else "m.text",
        "body": "Email has been sent to reader@example.invalid" if notice else "private body",
        mail.FIELD + "from": author, mail.FIELD + "subject": "A, B\nC",
        mail.FIELD + "messageID": "<$sent@example.invalid>" if notice else "<in@example.invalid>",
    }
    if root:
        content["m.relates_to"] = {"rel_type": "m.thread", "event_id": root}
    return dict(type="m.room.message", sender=MATRIX["bot"], event_id=event,
                origin_server_ts=(NOW + when) * 1000, content=content)


class Cloud:
    """Answer the Nextcloud client's actual list, multiget and conditional writes."""

    def __init__(self):
        self.folder = "/remote.php/dav/calendars/owner/social/"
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
            assert xml.findtext(".//{DAV:}displayname") == "social"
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
        if method == "PROPFIND" and self.made:
            href = self.folder
            entry = ('<d:resourcetype><cal:calendar/></d:resourcetype><d:displayname>Social</d:displayname>'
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

    def todo(self):
        (_, ics), = self.items.values()
        return dav.main_component(dav.parse_ics(ics), "VTODO")


class SocialTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.enterContext(patch("time.time", return_value=NOW))
        self.folder = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.db = sqlite3.connect(self.folder / "state.db")
        self.addCleanup(self.db.close)
        self.state = social.State(self.db)
        self.cloud = Cloud()

    async def flush(self):
        self.assertEqual(await social.flush(self.cloud.client, "social", self.state), 0)

    @asynccontextmanager
    async def running(self, job):
        task = asyncio.create_task(job)
        try:
            async with asyncio.timeout(3):
                yield
        finally:
            task.cancel()
            with suppress(asyncio.CancelledError):
                await task

    async def test_worker_writes_while_sources_are_waiting_and_on_project_check(self):
        accounts = dict(nextcloud=dict(base_url="https://cloud.invalid", user="owner", password="unused"),
                        github=dict(token="unused-gh", owners=[]),
                        gitlab=dict(host="gitlab.invalid", token="unused-gl"), matrix=MATRIX)
        (self.folder / "accounts").write_text(json.dumps(accounts))
        (self.folder / "session").write_text(json.dumps(dict(token="unused-session")))
        self.enterContext(patch.dict(os.environ, CREDENTIALS_DIRECTORY=str(self.folder),
                                     STATE_DIRECTORY=str(self.folder), SOCIAL_LIST="social",
                                     SOCIAL_MAILBOXES='["desk"]', LISTEN_PID=str(os.getpid()), LISTEN_FDS="1"))
        reader, writer = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
        self.enterContext(writer)
        self.enterContext(patch.object(social, "socket", SimpleNamespace(socket=Mock(return_value=reader))))
        source_calls = []
        syncs = asyncio.Queue()
        replies = asyncio.Queue()
        github_started = asyncio.Event()
        allow_github = asyncio.Event()
        issues = []

        @asynccontextmanager
        async def get(url, *, headers, allow_redirects, **kwargs):
            self.assertFalse(allow_redirects)
            source_calls.append(url)
            if url.startswith("https://api.github.com/"):
                self.assertEqual(headers, {"Authorization": "Bearer unused-gh"})
                if url.endswith("/user"):
                    data = ME
                elif url.endswith("/user/repos"):
                    github_started.set()
                    await allow_github.wait()
                    data = [dict(id=4, full_name="owner/test", owner=ME)]
                elif url.endswith("/actions/runs"):
                    data = {"workflow_runs": []}
                else:
                    self.assertTrue(url.endswith("/repos/owner/test/issues"))
                    data = list(issues)
            elif url.startswith("https://gitlab.invalid/api/v4/"):
                self.assertEqual(headers, {"PRIVATE-TOKEN": "unused-gl"})
                raise ConnectionError("private details")
            else:
                self.assertTrue(url.startswith("https://matrix.invalid/_matrix/client/v3/"))
                self.assertEqual(headers, {"Authorization": "Bearer unused-session"})
                if url.endswith("/whoami"):
                    data = {"user_id": MATRIX["me"]}
                elif url.endswith("/state/m.room.name"):
                    data = {"name": BOX}
                else:
                    self.assertTrue(url.endswith("/sync"))
                    syncs.put_nowait(dict(kwargs["params"]))
                    data = await replies.get()
            yield SimpleNamespace(status=200, json=AsyncMock(return_value=data))

        @asynccontextmanager
        async def connection(**kwargs):
            yield SimpleNamespace(get=get)

        self.enterContext(patch.object(social.aiohttp, "ClientSession", connection))
        self.enterContext(patch.object(social, "Nextcloud", return_value=self.cloud.client))
        with self.assertLogs("social", level="WARNING") as logs:
            async with self.running(social.main()):
                await github_started.wait()
                self.assertNotIn("since", await syncs.get())
                replies.put_nowait({"next_batch": "t", "rooms": {"join": {ROOM: {"timeline": {
                    "events": [message("$old", -1), message("$new", 1)]}}}}})
                self.assertIn("$new", await self.cloud.writes.get())
                self.assertEqual(self.cloud.todo().value("URL"), "https://matrix.to/#/!mail:test/$new")
                params = await syncs.get()
                self.assertEqual(params["since"], "t")
                self.assertGreater(int(params["timeout"]), 0)
                # An idle /sync response must not start another project scan.
                replies.put_nowait({"next_batch": "u"})
                self.assertEqual((await syncs.get())["since"], "u")
                allow_github.set()
                while not any(url.endswith("/actions/runs") for url in source_calls):
                    await asyncio.sleep(0)
                issues.append(dict(number=1, title="First", user=OTHER, comments=0, created_at=projects.iso(NOW+1)))
                writer.send(json.dumps(dict(site="github", host="github.com", project="owner/test")).encode())
                self.assertIn("https://github.com/owner/test/issues/1", await self.cloud.writes.get())
                self.assertEqual(len(self.cloud.items), 2)
                self.assertEqual(sum(url.endswith("/user/repos") for url in source_calls), 1)
                self.assertEqual(sum(url.endswith("/whoami") for url in source_calls), 1)
        self.assertEqual(len(logs.output), 1)
        self.assertIn("GitLab", str(logs.output))
        self.assertNotIn("private details", str(logs.output))

    async def test_newer_reply_during_write_is_not_lost(self):
        self.state.record("mail", 1, 0, False, "Question", "https://example.invalid")
        put = self.cloud.client.put_object

        async def answer(*args, **kwargs):
            self.state.record("mail", 2, 1, True, "", "")
            return await put(*args, **kwargs)

        self.cloud.client.put_object = answer
        async with self.running(social.write_tasks(self.cloud.client, "social", self.state)):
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
            self.assertEqual(await social.flush(self.cloud.client, "social", self.state), 1)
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

    async def test_wrong_or_read_only_list(self):
        cal = dict(name="Social", writable=False, href="/social/", components=["VTODO"])
        nc = SimpleNamespace(calendars=AsyncMock(return_value=[cal]), make_calendar=AsyncMock())
        with self.assertRaises(ValueError):
            await social.destination(nc, "social")
        cal.update(writable=True, components=["VEVENT"])
        nc.make_calendar.return_value = {"href": "/social-tasks/"}
        self.assertEqual(await social.destination(nc, "social"), "/social-tasks/")
        nc.make_calendar.assert_awaited_once_with("social", ("VTODO",), slug="social-tasks")

    async def read_batch(self, get):
        received = False

        async def one_batch(path, **params):
            nonlocal received
            if path == "/sync":
                if received:
                    raise StopAsyncIteration
                received = True
            return await get(path, **params)

        with self.assertRaises(StopAsyncIteration):
            await mail.watch(SimpleNamespace(get=one_batch), self.state, MATRIX, ["desk"])

    async def test_postmoogle_delivery_and_follow_up(self):
        incoming = message("$first", 1)
        sent = message("$receipt", 2, root="$first", author=BOX, notice=True)
        follow = message("$next", 3, root="$first")
        events, room, sender = [message("$prior", -1)], BOX, "@other:test"

        async def get(path, **params):
            if path == "/account/whoami":
                return {"user_id": MATRIX["me"]}
            if path == "/sync":
                self.assertEqual(json.loads(params["filter"])["room"]["timeline"]["senders"], [MATRIX["bot"]])
                return {"next_batch": "t", "rooms": {"join": {ROOM: {"timeline": {"events": events}}}}}
            if path.endswith("/state/m.room.name"):
                return {"name": room}
            self.assertTrue(path.endswith("/event/%24sent"))
            return dict(type="m.room.message", sender=sender,
                        content={"m.relates_to": {"rel_type": "m.thread", "event_id": "$first"}})

        async def sync():
            await self.read_batch(get)
            await self.flush()

        await sync()
        self.assertFalse(self.cloud.items)
        room = "other@example.invalid"
        events = [incoming]
        await sync()
        self.assertFalse(self.cloud.items)
        room = BOX
        events = [dict(incoming, sender="@postmoogle:elsewhere"), message("$copy", 1, author=BOX.upper()),
                  message("$other", 1, author="other@example.invalid"), incoming]
        await sync()
        self.assertEqual(self.cloud.todo().value("URL"), "https://matrix.to/#/!mail:test/$first")
        self.assertNotIn("private body", str(self.cloud.items))
        events = [sent]
        await sync()
        self.assertFalse(self.cloud.todo().get("COMPLETED"))
        sender = MATRIX["me"]
        events = [dict(sent, content=dict(sent["content"], body="Email has been queued"))]
        await sync()
        self.assertFalse(self.cloud.todo().get("COMPLETED"))
        events = [sent]
        await sync()
        self.assertTrue(self.cloud.todo().get("COMPLETED"))
        events = [follow, follow]
        await sync()
        self.assertEqual(self.cloud.todo().value("STATUS"), "NEEDS-ACTION")

    async def test_envelope_recipient_identifies_mail_even_if_room_was_renamed(self):
        delivery = message("$selected", 1)
        delivery["content"][mail.FIELD + "rcptTo"] = BOX.upper()
        other = message("$other", 1)
        other["content"][mail.FIELD + "rcptTo"] = "other@example.invalid"
        get = AsyncMock(side_effect=[
            {"user_id": MATRIX["me"]},
            {"next_batch": "t", "rooms": {"join": {ROOM: {"timeline": {"events": [other, delivery]}}}}},
        ])
        await self.read_batch(get)
        self.assertEqual(get.await_count, 2)
        await self.flush()
        self.assertIn("$selected", self.cloud.todo().value("URL"))

    async def test_mail_catchup_identity_and_ambiguous_alias(self):
        self.assertEqual(mail.selected(MATRIX["mailboxes"], ["work"]), {BOX})
        with self.assertRaises(ValueError):
            mail.selected(dict(MATRIX["mailboxes"], extra="work@other.invalid"), ["work"])
        self.state.save("matrix", "old")
        chat = SimpleNamespace(get=AsyncMock(return_value={"user_id": "@other:test"}))
        with self.assertRaises(ValueError):
            await mail.watch(chat, self.state, MATRIX, ["work"])
        chat.get.side_effect = [
            {"user_id": MATRIX["me"]},
            {"next_batch": "new", "rooms": {"join": {ROOM: {"timeline": {
                "limited": True, "prev_batch": "gap", "events": []}}}}},
            {"chunk": [message("$missed", 1)], "end": "old"}, {"name": BOX}]
        await self.read_batch(chat.get)
        self.assertEqual(self.state.cursor("matrix"), "new")
        self.assertEqual(len(self.state.pending()), 1)

    async def test_upgrade_skips_old_mail_then_catches_up_after_restart(self):
        self.state.save("matrix", "old-timer")
        self.state.save("start", NOW - 3600)
        self.state.record("mail/room/queued", (NOW-1)*1000, 0, False, "Old", "https://matrix.to/#/!room:test/$old")
        self.db.execute("DELETE FROM cursors WHERE source='live_start_ms'")
        self.state = social.State(self.db)
        await self.flush()
        self.assertFalse(self.cloud.items)
        timeline = {"events": [message("$before", -1)]}
        get = AsyncMock(side_effect=[
            {"user_id": MATRIX["me"]},
            {"next_batch": "after-upgrade", "rooms": {"join": {ROOM: {"timeline": timeline}}}},
        ])
        await self.read_batch(get)
        self.assertFalse(self.state.pending())
        with patch("time.time", return_value=NOW + 100):
            self.state = social.State(self.db)
        timeline = {"events": [message("$offline", 2)]}
        get = AsyncMock(side_effect=[
            {"user_id": MATRIX["me"]},
            {"next_batch": "caught-up", "rooms": {"join": {ROOM: {"timeline": timeline}}}},
            {"name": BOX},
        ])
        await self.read_batch(get)
        self.assertEqual(get.await_args_list[1].kwargs["since"], "after-upgrade")
        self.assertEqual(self.state.cursor("matrix"), "caught-up")
        self.assertIn("$offline", self.state.pending()[0]["url"])

    async def test_failed_builds_once_from_bridge_and_account_checks(self):
        reader, writer = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
        self.enterContext(reader)
        self.enterContext(writer)
        queues = {"github": asyncio.Queue(), "gitlab": asyncio.Queue()}
        gl = dict(site="gitlab", host="gitlab.invalid", project="team/app", pipeline=34,
                  ref="topic", url="https://gitlab.invalid/team/app/-/pipelines/34")
        gh = dict(site="github", host="github.com", project="owner/app", run=12)
        other = dict(gl, project="external/app", pipeline=35, url="")
        async with self.running(social.listen(reader, self.state, queues, gl["host"])):
            for event in (gl, gh, gl, other, dict(site="all")):
                writer.send(json.dumps(event).encode())
            for queue in queues.values():
                self.assertIsNone(await queue.get())
        await self.flush()
        self.assertEqual(len(self.cloud.items), 3)
        self.assertIn("https://gitlab.invalid/external/app/-/pipelines/35", str(self.cloud.items))
        when = projects.iso(NOW + 2)
        run = dict(id=12, name="Tests", conclusion="failure", updated_at=when)
        pipeline = dict(id=34, ref="topic", status="failed", updated_at=when, web_url=gl["url"])
        api = SimpleNamespace(get=AsyncMock(side_effect=[
            {"workflow_runs": [run, dict(run, id=13, conclusion="success"), dict(run, id=14, conclusion="cancelled"),
                               dict(run, id=15, updated_at=projects.iso(NOW-1)), dict(run, id=16)]},
            [pipeline, dict(pipeline, id=36, status="canceled"), dict(pipeline, id=37, status="success"),
             dict(pipeline, id=38, updated_at=projects.iso(NOW-1)), dict(pipeline, id=39, web_url="")],
        ]))
        await projects.github_builds(api, self.state, {"full_name": "Owner/App", "id": 42}, NOW)
        await projects.gitlab_builds(api, self.state, gl["host"], dict(id=8, path_with_namespace="team/app"), NOW)
        self.assertEqual(api.get.await_args.args, ("/projects/8/pipelines",))
        self.assertEqual(api.get.await_args.kwargs["status"], "failed")
        self.assertEqual({row["url"] for row in self.state.pending()}, {
            "https://github.com/Owner/App/actions/runs/16", "https://gitlab.invalid/team/app/-/pipelines/39"})

    async def test_long_running_workflow_fails_after_leaving_first_page(self):
        repo = dict(full_name="Owner/app", id=8)
        running = dict(id=7, conclusion=None, created_at=projects.iso(NOW))
        newer = dict(conclusion="success", created_at=projects.iso(NOW + 1))
        later = NOW + 2 * 86400
        api = SimpleNamespace(get=AsyncMock(side_effect=[
            {"workflow_runs": [running]},
            {"workflow_runs": [dict(newer, id=i) for i in range(10, 110)]},
            {"workflow_runs": [dict(running, conclusion="failure", updated_at=projects.iso(later))]},
        ]))
        await projects.github_builds(api, self.state, repo, NOW)
        self.assertFalse(self.state.pending())
        await projects.github_builds(api, social.State(self.db), repo, later)
        self.assertEqual(api.get.await_args.kwargs["page"], 2)
        self.assertEqual(self.state.pending()[0]["url"], "https://github.com/Owner/app/actions/runs/7")

    async def test_gitlab_check_and_private_project_at_end_of_round(self):
        listed = dict(id=7, path_with_namespace="team/app", merge_requests_enabled=False)
        private = dict(listed, id=8, path_with_namespace="team/private")
        scans = []
        first_round = asyncio.Event()
        slow_issues = asyncio.Event()
        queue = asyncio.Queue()

        async def get(path, **params):
            if path == "/user":
                return ME
            if path == "/projects":
                return [listed, private]
            if path.endswith("/issues"):
                if first_round.is_set() and path == "/projects/7/issues":
                    await slow_issues.wait()
                return []
            scans.append(path)
            if not first_round.is_set():
                if path == "/projects/8/pipelines":
                    first_round.set()
                return []
            return [dict(id=len(scans), status="failed", ref="main", updated_at=projects.iso(NOW + 2))]

        async def discover(checks, checked):
            await projects.gitlab(SimpleNamespace(get=get), self.state, "gitlab.invalid", checks, checked)

        async with self.running(social.watch_projects("GitLab", queue, discover)):
            await first_round.wait()
            queue.put_nowait("team/app")
            await self.state.changed.wait()
            self.assertIn("team/app/-/pipelines/3", self.state.pending()[0]["url"])
            self.state.changed.clear()
            slow_issues.set()
            queue.put_nowait(None)
            await self.state.changed.wait()
            self.assertEqual(scans, ["/projects/7/pipelines", "/projects/8/pipelines"] * 2)
            self.assertIn("team/private/-/pipelines/4", self.state.pending()[1]["url"])

    async def test_github_all_owners_issue_pull_review_and_order(self):
        def repo(ident, owner, name="test"):
            return dict(id=ident, full_name=f"{owner}/{name}", owner=dict(login=owner))
        issue = dict(number=5, title="Question", user=OTHER, created_at=projects.iso(NOW + 1), comments=1)
        pr = dict(issue, number=6, pull_request={}, comments=0, user=ME)
        data = {
            "/user": ME, "/users/team": {"type": "Organization"},
            "/user/repos": [repo(1, "Owner"), repo(2, "Team"), repo(3, "Outsider")],
            "/orgs/team/repos": [repo(2, "Team"), repo(4, "Team", "app")],
            "/repos/Team/app/issues": [dict(pr, user=OTHER)],
            "/repos/Team/app/pulls/6/comments": [], "/repos/Team/app/pulls/6/reviews": [],
            "/repos/Owner/test/issues": [pr],
            "/repos/Team/test/issues": [issue, dict(issue, number=7, comments=0, created_at=projects.iso(NOW-1))],
            "/repos/Team/test/issues/5/comments": [], "/repos/Owner/test/pulls/6/comments": [],
            "/repos/Owner/test/pulls/6/reviews": [],
        }
        for name in ("Owner/test", "Team/test", "Team/app"):
            data[f"/repos/{name}/actions/runs"] = {"workflow_runs": []}
        api = SimpleNamespace(get=AsyncMock(side_effect=lambda path, **params: data[path]))

        async def sync():
            await projects.github(api, self.state, ["owner", "TEAM"])
            await self.flush()

        await sync()
        self.assertEqual(len(self.cloud.items), 2)
        self.assertIn("https://github.com/Team/app/pull/6", str(self.cloud.items))
        self.assertIn("https://github.com/Team/test/issues/5", str(self.cloud.items))
        data["/repos/Team/test/issues/5/comments"] = [
            dict(id=25, user=dict(ME, login="Renamed"), created_at=projects.iso(NOW + 4)),
            dict(id=24, user=OTHER, created_at=projects.iso(NOW + 2))]
        data["/repos/Owner/test/pulls/6/comments"] = [
            dict(id=32, user=OTHER, created_at=projects.iso(NOW + 3))]
        await sync()
        self.assertEqual(len(self.cloud.items), 3)
        self.assertEqual(str(self.cloud.items).count("STATUS:COMPLETED"), 1)
        data["/repos/Owner/test/pulls/6/reviews"] = [
            dict(id=8, user=ME, submitted_at=projects.iso(NOW + 5), body="Answered")]
        await sync()
        self.assertEqual(str(self.cloud.items).count("STATUS:COMPLETED"), 2)
        data["/repos/Team/test/issues/5/comments"].append(
            dict(id=26, user=OTHER, created_at=projects.iso(NOW + 5)))
        await sync()
        self.assertEqual(str(self.cloud.items).count("STATUS:NEEDS-ACTION"), 2)

    async def test_gitlab_group_issues_and_merge_requests_have_distinct_tasks(self):
        project = dict(id=9, path_with_namespace="team/subgroup/app")
        item = dict(iid=2, title="Fix it", created_at=projects.iso(NOW + 1), author=OTHER)
        notes = []

        async def get(path, **params):
            if path == "/user":
                return ME
            if path == "/projects":
                self.assertEqual(params["membership"], "true")
                return [project]
            if path.endswith("/pipelines"):
                return []
            if path.endswith("/notes"):
                return notes if "/merge_requests/" in path else []
            self.assertEqual(params["scope"], "all")
            return [item]

        async def sync():
            await projects.gitlab(SimpleNamespace(get=get), self.state, "gitlab.invalid")
            await self.flush()

        await sync()
        self.assertEqual(len(self.cloud.items), 2)
        self.assertIn("https://gitlab.invalid/team/subgroup/app/-/merge_requests/2", str(self.cloud.items))
        notes.insert(0, dict(id=12, author=ME, created_at=projects.iso(NOW + 2)))
        notes.insert(0, dict(id=13, author=OTHER, created_at=projects.iso(NOW + 3), system=True))
        await sync()
        self.assertEqual(str(self.cloud.items).count("STATUS:COMPLETED"), 1)
        notes.insert(0, dict(id=14, author=OTHER, created_at=projects.iso(NOW + 4)))
        await sync()
        self.assertEqual(str(self.cloud.items).count("STATUS:NEEDS-ACTION"), 2)

    async def test_comment_on_old_pull_request_in_a_fork(self):
        repo = dict(id=99, full_name="owner/fork", owner=ME, has_issues=False)
        pr = dict(number=4, title="Change", user=ME, created_at=projects.iso(NOW - 100),
                  updated_at=projects.iso(NOW + 1))
        data = {
            "/user": ME, "/user/repos": [repo],
            "/repos/owner/fork/actions/runs": {"workflow_runs": []},
            "/repos/owner/fork/pulls": [pr, dict(pr, number=3, updated_at=projects.iso(NOW - 3))],
            "/repos/owner/fork/issues/4/comments": [dict(id=1, user=OTHER, created_at=projects.iso(NOW+1))],
            "/repos/owner/fork/pulls/4/comments": [], "/repos/owner/fork/pulls/4/reviews": [],
        }
        api = SimpleNamespace(get=AsyncMock(side_effect=lambda path, **params: data[path]))
        await projects.github(api, self.state, [])
        await self.flush()
        self.assertEqual(self.cloud.todo().value("URL"), "https://github.com/owner/fork/pull/4")

    async def test_paging(self):
        api = SimpleNamespace(get=AsyncMock(side_effect=[list(range(100)), [100]]))
        self.assertEqual([i async for i in projects.pages(api, "/projects")], list(range(101)))
        self.assertEqual(api.get.await_args.kwargs["page"], 2)

    def test_private_account_selection(self):
        accounts = dict(gitItem="hub", primaryItem="server-owner", mailboxes={"work": "mail-work"},
                        legacyNames={"server-owner": "matrix-server-owner", "mail-work": "matrix-mail-work"})
        items = {
            "matrix-system-accounts": {"settings": json.dumps(accounts)},
            "matrix-system-services": {"settings": json.dumps({"githubOwners": ["Owner", "team"]})},
            "matrix-host-local": {"ip": "127.0.0.1"}, "matrix-key-tailscale": {"tailnet": "example.invalid"},
            "matrix-server-owner": {"user": "owner", "password": "unused"},
            "matrix-mail-work": {"mail": BOX, "password": "excluded"},
            "matrix-server-admin": {"user": "admin", "password": "excluded"},
            "hub": {"key": "unused"}, "gitlab.com": {"host": "gitlab.invalid", "key": "unused"},
        }
        result = subprocess.check_output([
            "jq", "-e", "--arg", "host", "local", "--arg", "port", "8001", "--arg", "matrixPort", "8008",
            "--arg", "bot", "test", "-f", ROOT / "matrix/system/social/accounts.jq",
        ], input=json.dumps({"items": items}).encode())
        config = json.loads(result)
        self.assertNotIn(b"excluded", result)
        self.assertEqual(config["github"]["owners"], ["Owner", "team"])
        self.assertEqual(config["matrix"]["mailboxes"], {"work": BOX})
        self.assertEqual(config["matrix"]["me"], "@admin:local.example.invalid")
        self.assertEqual(config["nextcloud"]["user"], "owner")
        dav.Nextcloud(None, **config["nextcloud"])


if __name__ == "__main__":
    unittest.main()
