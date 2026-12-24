"""Offline checks for the reply tracker, using fictional users and real calendar data."""

from contextlib import asynccontextmanager
import json
import os
from pathlib import Path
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

    async def test_worker_startup_and_one_source_unavailable(self):
        accounts = dict(nextcloud=dict(base_url="https://cloud.invalid", user="owner", password="unused"),
                        github=dict(token="unused-gh", owners=[]),
                        gitlab=dict(host="gitlab.invalid", token="unused-gl"), matrix=MATRIX)
        (self.folder / "accounts").write_text(json.dumps(accounts))
        (self.folder / "session").write_text(json.dumps(dict(token="unused-session")))
        self.enterContext(patch.dict(os.environ, CREDENTIALS_DIRECTORY=str(self.folder),
                                     STATE_DIRECTORY=str(self.folder), SOCIAL_LIST="social",
                                     SOCIAL_MAILBOXES='["desk"]'))
        source_calls = []

        @asynccontextmanager
        async def get(url, *, headers, allow_redirects, **kwargs):
            self.assertFalse(allow_redirects)
            source_calls.append(url)
            if url.startswith("https://api.github.com/"):
                self.assertEqual(headers, {"Authorization": "Bearer unused-gh"})
                if url.endswith("/user"):
                    data = ME
                elif url.endswith("/user/repos"):
                    data = [dict(id=4, full_name="owner/test", owner=ME)]
                else:
                    self.assertTrue(url.endswith("/repos/owner/test/issues"))
                    data = [dict(number=1, title="First", user=OTHER, comments=0, created_at=projects.iso(NOW + 1))]
            elif url.startswith("https://gitlab.invalid/api/v4/"):
                self.assertEqual(headers, {"PRIVATE-TOKEN": "unused-gl"})
                raise ConnectionError("private details")
            else:
                self.assertTrue(url.startswith("https://matrix.invalid/_matrix/client/v3/"))
                self.assertEqual(headers, {"Authorization": "Bearer unused-session"})
                data = {"user_id": MATRIX["me"]} if url.endswith("/whoami") else {"next_batch": "t"}
            yield SimpleNamespace(status=200, json=AsyncMock(return_value=data))

        @asynccontextmanager
        async def connection(**kwargs):
            yield SimpleNamespace(get=get)

        self.enterContext(patch.object(social.aiohttp, "ClientSession", connection))
        self.enterContext(patch.object(social, "Nextcloud", return_value=self.cloud.client))
        with self.assertLogs("social") as logs:
            self.assertEqual(await social.main(), 1)
        self.assertEqual(len(source_calls), 6)
        self.assertEqual(len(logs.output), 1)
        self.assertIn("GitLab", str(logs.output))
        self.assertNotIn("private details", str(logs.output))
        self.assertEqual(self.cloud.todo().value("URL"), "https://github.com/owner/test/issues/1")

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

    async def test_postmoogle_delivery_and_follow_up(self):
        incoming = message("$first", 1)
        sent = message("$receipt", 2, root="$first", author=BOX, notice=True)
        follow = message("$next", 3, root="$first")
        events, room, sender = [incoming], BOX, "@other:test"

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
            await mail.sync(SimpleNamespace(get=get), self.state, MATRIX, ["desk"])
            await self.flush()

        await sync()  # First connection is a baseline.
        self.assertFalse(self.cloud.items)
        room = "other@example.invalid"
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

    async def test_mail_catchup_identity_and_ambiguous_alias(self):
        self.assertEqual(mail.selected(MATRIX["mailboxes"], ["work"]), {BOX})
        with self.assertRaises(ValueError):
            mail.selected(dict(MATRIX["mailboxes"], extra="work@other.invalid"), ["work"])
        self.state.save("matrix", "old")
        chat = SimpleNamespace(get=AsyncMock(return_value={"user_id": "@other:test"}))
        with self.assertRaises(ValueError):
            await mail.sync(chat, self.state, MATRIX, ["work"])
        chat.get.side_effect = [
            {"user_id": MATRIX["me"]},
            {"next_batch": "new", "rooms": {"join": {ROOM: {"timeline": {
                "limited": True, "prev_batch": "gap", "events": []}}}}},
            {"chunk": [message("$missed", 1)], "end": "old"}, {"name": BOX}]
        await mail.sync(chat, self.state, MATRIX, ["work"])
        self.assertEqual(self.state.cursor("matrix"), "new")
        self.assertEqual(len(self.state.pending()), 1)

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
