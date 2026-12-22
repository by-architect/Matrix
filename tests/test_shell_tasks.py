"""Exercise the project-manager command over a real socket with in-memory Nextcloud data."""

import asyncio
from contextlib import redirect_stdout
import io
import os
from pathlib import Path
import socket
import sys
import tempfile
import unittest
from unittest.mock import AsyncMock, Mock, patch
import xml.etree.ElementTree as ET
from xml.sax.saxutils import escape

server = Path(__file__).resolve().parents[1] / "modules/server"
sys.path[:0] = [str(server / "nextcloud"), str(server / "agent-tools")]
import shell_client
import shell_socket
with patch.dict(sys.modules, aiohttp=Mock()):
    import agent_server
    import nextcloud_api as dav
    import tools_nextcloud


MAIN = "/remote.php/dav/calendars/owner/main/"
WORK = "/remote.php/dav/calendars/owner/work/"
TASKS = "matrix-nextcloud-tasks.socket"
MAIL = "matrix-synapse-mail.socket"


class TasksTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.items = {}
        self.cloud = dav.Nextcloud(None, "https://nextcloud.invalid", "owner", "unused", "UTC")
        self.cloud.calendars = AsyncMock(return_value=[
            dict(href=MAIN, name="Main", writable=True, components=["VTODO"]),
            dict(href=WORK, name="Work", writable=True, components=["VTODO"]),
            dict(href="/events/", name="Events", writable=True, components=["VEVENT"]),
        ])
        self.cloud.calendar_query = AsyncMock(side_effect=self.find)
        self.cloud.request = AsyncMock(side_effect=self.request)
        self.enterContext(patch.object(tools_nextcloud, "Nextcloud", return_value=self.cloud))
        self.registry = agent_server.Registry()
        self.context = agent_server.Context({"stateDir": "/unused"})
        self.config = dict(url="unused", user="owner", password="unused", defaultTaskList="Main")
        self.listener = self.enterContext(socket.socket(socket.AF_UNIX))
        path = self.enterContext(tempfile.TemporaryDirectory()) + "/tasks.sock"
        self.listener.bind(path)
        self.listener.listen()
        self.enterContext(patch.dict(shell_client.SOCKETS, tasks=path))
        activation = self.enterContext(patch.object(shell_socket, "activation_socket", return_value=self.listener))
        tools_nextcloud.register(self.registry, dict(self.config, shellTasks=True), self.context)
        # Leave the periodic tag refresh asleep.
        self.service = asyncio.create_task(self.context._background[-1]())
        activation.assert_called_once_with(TASKS)

    async def asyncTearDown(self):
        self.service.cancel()
        await asyncio.gather(self.service, return_exceptions=True)

    def find(self, folder, kind, text=None, open_only=False):
        self.assertEqual(kind, "VTODO")
        self.assertIn(folder, [c["href"] for c in self.cloud.calendars.return_value if kind in c["components"]])
        return [dict(href=href, ics=ics, etag='"v1"') for href, ics in self.items.items()
                if href.startswith(folder) and (not text or text in ics)
                and not (open_only and "STATUS:COMPLETED" in ics)]

    def request(self, method, href, *, body=None, headers=None, timeout=60):
        if method == "REPORT":
            self.assertIn(href, (MAIN, WORK))
            root = ET.fromstring(body)
            self.assertEqual(root.tag, f"{{{dav.CALDAV}}}calendar-multiget")
            target, = root.findall(f"{{{dav.DAV}}}href")
            self.assertTrue(target.text.startswith(href))
            result = ""
            if target.text in self.items:
                result = (
                    f"<d:response><d:href>{escape(target.text)}</d:href><d:propstat>"
                    "<d:status>HTTP/1.1 200 OK</d:status><d:prop><d:getetag>\"v1\"</d:getetag>"
                    f"<cal:calendar-data>{escape(self.items[target.text])}</cal:calendar-data>"
                    "</d:prop></d:propstat></d:response>"
                )
            return 207, {}, f"<d:multistatus {dav.NS_DECL}>{result}</d:multistatus>"
        self.assertEqual(method, "PUT")
        if href in self.items:
            self.assertEqual(headers["If-Match"], '"v1"')
        else:
            self.assertEqual(headers["If-None-Match"], "*")
        self.items[href] = body
        return 204, {}, ""

    async def run_tasks(self, *args):
        with redirect_stdout(io.StringIO()) as output:
            await asyncio.to_thread(shell_client.main, ["tasks", *args])
        return output.getvalue()

    async def test_create_list_edit_and_complete(self):
        result = await self.run_tasks("add", "Send draft", "--due", "2027-01-07", "--priority", "high",
                                      "--notes", "Keep this\nsecond line", "--tags", "Project")
        self.assertIn("Added to Main", result)
        href, = self.items
        self.assertTrue(href.startswith(MAIN))
        listing = await self.run_tasks("list", "--tag", "Project", "--due-before", "2027-01-07")
        self.assertIn("Send draft #Project", listing)
        self.assertIn("high priority", listing)
        self.assertIn("id=" + href, listing)
        self.cloud.calendar_query.reset_mock()
        result = await self.run_tasks("edit", href, "--title", "Review draft", "--due", "none")
        self.cloud.calendar_query.assert_not_called()
        self.assertIn("Changed: Review draft", result)
        self.assertNotIn("DUE", self.items[href])
        self.assertIn("DESCRIPTION:Keep this\\nsecond line", self.items[href])
        self.assertIn("Done: Review draft", await self.run_tasks("done", href))
        self.assertIn("PERCENT-COMPLETE:100", self.items[href])
        self.assertIn("0 open tasks", await self.run_tasks("list"))
        self.assertIn("Review draft", await self.run_tasks("list", "--include-done"))
        await self.run_tasks("edit", href, "--reopen")
        self.assertIn("Review draft", await self.run_tasks("list"))

    async def test_duplicate_titles_require_an_id(self):
        for name in ("Main", "Work"):
            await self.run_tasks("add", "Review", "--list", name)
        listing = await self.run_tasks("list", "--list", "Work", "--text", "Review")
        self.assertIn(WORK, listing)
        self.assertNotIn(MAIN, listing)
        with self.assertRaisesRegex(SystemExit, "several match"):
            await self.run_tasks("done", "Review")
        self.assertNotIn("COMPLETED", "".join(self.items.values()))
        await self.run_tasks("edit", listing.split("id=")[1].strip(), "--title", "Work review")
        self.assertIn("Done: Work review", await self.run_tasks("done", "Work review"))

    async def test_explicit_list_must_match_one_writable_name(self):
        self.cloud.calendars.return_value.append(
            dict(href="/remote.php/dav/calendars/owner/later/", name="Work later", writable=True, components=["VTODO"]))
        with self.assertRaisesRegex(SystemExit, "one exact writable"):
            await self.run_tasks("add", "Call", "--list", "Wor")
        self.cloud.request.assert_not_called()
        self.assertIn("Added to Work:", await self.run_tasks("add", "Call", "--list", "work"))

    async def test_missing_version_blocks_an_unconditional_write(self):
        self.cloud.calendar_object = AsyncMock(return_value={"href": MAIN + "a.ics", "etag": None})
        with self.assertRaisesRegex(SystemExit, "no version"):
            await self.run_tasks("edit", MAIN + "a.ics", "--title", "Review")
        self.cloud.request.assert_not_called()

    async def test_socket_rejects_unrelated_tools_deletion_and_forged_ids(self):
        queries = [[], {"action": "rooms"}, {"op": "cloud_api"}, {"op": "remove", "task": "example"},
                   {"op": "edit", "task": "a"}, {"op": "add", "title": ["invalid"]},
                   {"op": "list", "include_done": "true"}, {"op": "list", "url": "example"},
                   {"op": "add", "title": "bad\rSTATUS:COMPLETED"}]
        for task in ("https://other.invalid/a.ics", "/events/meeting.ics", MAIN + "../fake.ics",
                     MAIN + "..%2Ffake.ics", MAIN + "file.ics?x=.ics", "/remote.php/dav/files/owner/private"):
            queries.append({"op": "done", "task": task})
        for query in queries:
            with self.subTest(query=query):
                result = await asyncio.to_thread(shell_client.request, "tasks", query)
                self.assertIn("error", result)
        self.cloud.request.assert_not_called()

    async def test_unknown_or_event_id_in_a_task_list_cannot_be_written(self):
        self.items[MAIN + "event.ics"] = dav.serialize(dav.new_calendar(dav.new_event()))
        for name in ("missing.ics", "event.ics"):
            with self.assertRaises(SystemExit):
                await self.run_tasks("done", MAIN + name)
        self.assertEqual([call.args[0] for call in self.cloud.request.await_args_list], ["REPORT", "REPORT"])

    async def test_conflicting_edit_reports_failure_without_retrying(self):
        await self.run_tasks("add", "Call")
        self.cloud.request.reset_mock()

        def conflict(method, href, **kwargs):
            if method == "PUT":
                raise dav.NextcloudError("412 changed on phone")
            return self.request(method, href, **kwargs)

        self.cloud.request.side_effect = conflict
        with self.assertRaisesRegex(SystemExit, "changed on phone"):
            await self.run_tasks("done", next(iter(self.items)))
        self.assertEqual([call.args[0] for call in self.cloud.request.await_args_list], ["REPORT", "PUT"])

    def test_socket_disabled_by_default_and_offline_error(self):
        context = agent_server.Context({"stateDir": "/unused"})
        tools_nextcloud.register(agent_server.Registry(), self.config, context)
        self.assertEqual(len(context._background), len(self.context._background) - 1)
        with patch.object(shell_client, "request", side_effect=ConnectionError), \
                self.assertRaisesRegex(SystemExit, "matrix-nextcloud-tasks"):
            shell_client.main(["tasks", "list"])


class ActivationTest(unittest.TestCase):
    def test_each_service_gets_its_own_socket_in_either_order(self):
        for names in ([MAIL, TASKS], [TASKS, MAIL], [MAIL], [TASKS]):
            with patch.dict(os.environ, LISTEN_PID=str(os.getpid()), LISTEN_FDS=str(len(names)),
                            LISTEN_FDNAMES=":".join(names)), patch.object(socket, "socket") as opened:
                for index, name in enumerate(names):
                    shell_socket.activation_socket(name)
                    opened.assert_called_with(fileno=3 + index)
                with self.assertRaises(RuntimeError):
                    shell_socket.activation_socket("unknown.socket")
