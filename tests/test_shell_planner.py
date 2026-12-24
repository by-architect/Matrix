"""Run the planner with synthetic room changes and an in-memory Nextcloud."""

import asyncio
import json
from pathlib import Path
import socket
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock, Mock, patch
from zoneinfo import ZoneInfo

server = Path(__file__).resolve().parents[1] / "modules/server"
sys.path[:0] = [str(server / name) for name in ("agent-tools", "synapse", "nextcloud", "planner")]
import shell_socket
from agent_common import ToolError
import worker
with patch.dict(sys.modules, aiohttp=Mock()):
    import nextcloud_api as dav
    import planner


MAIL = "@postmoogle:local.test"
SMS = "@sms_123:local.test"
CONFIG = dict(mailBot=MAIL, smsPrefix="sms_", mailboxes=["work@example.invalid"],
              linkRooms=["!links"], projectsFolder="Projects", projectTags=["Example"],
              personalList="Main", projectList="Project", calendar="Main", intervalSeconds=60)


def message(ident, text, sender=MAIL, **fields):
    return {"type": "m.room.message", "sender": sender, "event_id": ident,
            "origin_server_ts": 1797926400000, "content": {"msgtype": "m.text", "body": text, **fields}}


def item(kind="personal", title="Exam", **values):
    return dict(dict(kind=kind, title=title, start="", end="", due="", project="", location=""), **values)


def result(job, *items, tag=""):
    return dict(op="result", lease=job["lease"], result=dict(items=list(items), tag=tag))


class Cloud:
    zone = ZoneInfo("Europe/Istanbul")

    def __init__(self):
        self.lists = [dict(href="/main/", name="Main", components=["VTODO"], writable=True, ctag="1")]
        self.items = {}
        self.calls = []
        self.files_list = AsyncMock(return_value=[
            dict(type="folder", name="Sail"), dict(type="file", name="secret.txt")])

    async def calendars(self, *, refresh=False):
        return self.lists

    async def make_calendar(self, name, components, *, slug):
        assert not any(c["href"] == f"/{slug}/" for c in self.lists)
        self.lists.append(dict(href=f"/{slug}/", name=name, components=components, writable=True, ctag="1"))
        return self.lists[-1]

    async def calendar_query(self, folder, kind, **filters):
        self.calls.append(("read", folder))
        return [obj for href, obj in self.items.items() if href.startswith(folder)
                and "BEGIN:" + kind in obj["ics"]]

    async def calendar_object(self, folder, href):
        assert href.startswith(folder)
        return self.items.get(href)

    async def put_object(self, href, ics, create=False, etag=None):
        if create:
            assert href not in self.items
        else:
            assert etag and etag == self.items[href]["etag"]
        self.calls.append(("write", href))
        return self.store(href, ics)

    def store(self, href, ics):
        version = str(int(self.items.get(href, {}).get("etag", "0")) + 1)
        self.items[href] = dict(href=href, ics=ics, etag=version)
        for cal in self.lists:
            if href.startswith(cal["href"]):
                cal["ctag"] = str(int(cal["ctag"]) + 1)
        return self.items[href]

    def task(self, title, tags, href="/main/one.ics"):
        todo = dav.new_todo("one")
        todo.set_text("SUMMARY", title)
        dav.set_categories(todo, tags)
        self.store(href, dav.serialize(dav.new_calendar(todo)))

    def component(self, folder, kind="VTODO"):
        obj, = [o for href, o in self.items.items() if href.startswith(folder)]
        return dav.main_component(dav.parse_ics(obj["ics"]), kind)


class PlannerTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.folder = self.enterContext(tempfile.TemporaryDirectory())
        self.nc = Cloud()
        self.chat = SimpleNamespace(rooms={"!mail": SimpleNamespace(name="work@example.invalid")},
                                    wait=AsyncMock(), request=AsyncMock(), own_bots={"@bot:local.test"},
                                    config={"serverName": "local.test"})
        self.context = SimpleNamespace(state_dir=self.folder, timezone="Europe/Istanbul",
                                       shared=dict(chat=self.chat, nextcloud_client=lambda: self.nc))
        self.p = planner.Planner(self.context, CONFIG)
        await self.p.cloud.scan()

    async def asyncTearDown(self):
        self.p.db.close()

    def receive(self, event, room="!mail"):
        with self.p.db:
            self.p.receive(room, event)

    async def next(self):
        return await asyncio.wait_for(self.p.dispatch({"op": "next"}), timeout=1)

    def count(self):
        return self.p.db.execute("SELECT COUNT(*) FROM jobs").fetchone()[0]

    async def test_bridge_sender_room_filter_and_previews(self):
        for sender, room in [(MAIL, "!elsewhere"), ("@postmoogle:other", "!mail"),
                             ("@sms_123:other", "!sms"), ("@me:local.test", "!sms"),
                             ("@bot:local.test", "!links"), ("@me:local.test", "!other")]:
            self.receive(message("$wrong", "Private", sender), room)
        self.receive(message("$notice", "You: outgoing", SMS, msgtype="m.notice"), "!sms")
        self.assertEqual(self.count(), 0)
        self.receive(message("$mail", "Inbox"))
        self.receive(message("$sms", "Incoming", SMS), "!sms")
        self.receive(message("$links", "https://example.invalid/event?token=hidden", "@me:local.test",
                             **{"com.beeper.linkpreviews": [{"og:title": "Exam Friday"}]}), "!links")
        for source in ("mail", "sms", "links"):
            job = await self.next()
            data = job["input"]
            self.assertEqual(data["source"], source)
            self.assertEqual(data["projects"], ["Example", "Sail"])
            self.assertNotIn("hidden", str(job))
            self.assertNotIn("!mail", str(job))
            self.assertNotIn("secret.txt", str(job))
            if source == "links":
                self.assertIn("Exam Friday", data["text"])
            await self.p.dispatch(result(job))
        self.assertFalse(self.nc.items)

    async def test_private_parts_of_links_and_codes_stay_out_of_the_queue(self):
        self.receive(message("$in", "Your verification code is 423178", formatted_body=(
            '<a href="https://example.invalid/exams?key=private#secret">Schedule</a>')))
        data = (await self.next())["input"]["text"]
        self.assertIn("https://example.invalid/exams", data)
        for part in ("423178", "private", "secret"):
            self.assertNotIn(part, data)
        self.assertEqual(planner.message_text({"body": [], "formatted_body":
                         '<a href="https://example.invalid">Exam</a>'}), "https://example.invalid")
        self.assertNotIn("925612", planner.scrub("925612 is your App login code"))

    async def test_real_calendar_discovery_refreshes_versions_and_respects_component_types(self):
        nc = dav.Nextcloud(None, "https://cloud.invalid", "owner", "unused")
        versions = iter(["first", "changed"])

        def respond(method, _href, *, body, **kwargs):
            self.assertEqual(method, "PROPFIND")
            self.assertIn("<cs:getctag/>", body)
            return 207, {}, f"""<d:multistatus {dav.NS_DECL}><d:response>
                <d:href>/main/</d:href><d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop>
                <d:displayname>Main</d:displayname><d:resourcetype><cal:calendar/></d:resourcetype>
                <cal:supported-calendar-component-set><cal:comp name="VTODO"/></cal:supported-calendar-component-set>
                <cs:getctag>{next(versions)}</cs:getctag></d:prop></d:propstat></d:response></d:multistatus>"""

        nc.request = AsyncMock(side_effect=respond)
        main, = await nc.calendars()
        self.assertEqual(main["components"], ["VTODO"])
        self.assertEqual((await nc.calendars())[0]["ctag"], "first")
        self.assertEqual((await nc.calendars(refresh=True))[0]["ctag"], "changed")
        self.assertEqual(nc.request.await_count, 2)

    async def test_no_history_persist_cursor_and_catch_up_after_restart(self):
        def update(token, ident, limited):
            timeline = {"events": [message(ident, "Test")], "limited": limited, "prev_batch": "earlier"}
            return dict(next_batch=token, rooms={"join": {"!mail": {"timeline": timeline}}})

        self.chat.request.side_effect = [update("a", "$old", False), update("b", "$new", True),
                                         {"chunk": [message("$between", "First")], "end": "a"}]
        await self.p.sync()
        self.assertEqual(self.count(), 0)
        self.p.db.close()
        self.p = planner.Planner(self.context, CONFIG)
        await self.p.sync()
        self.assertEqual(self.chat.request.await_args_list[1].kwargs["params"]["since"], "a")
        self.assertEqual(self.p.get("since"), "b")
        self.assertEqual(self.count(), 2)
        claim = asyncio.create_task(self.next())
        await asyncio.sleep(0)
        await self.p.cloud.scan()
        first = (await claim)["input"]
        self.assertEqual(first["text"], "First")
        self.assertIn("Sail", first["projects"])
        self.receive(message("$new", "Test"))
        self.assertEqual(self.count(), 2)

    async def test_routes_all_three_destinations_without_changing_main_task_list(self):
        self.receive(message("$one", "Appointment, exam, work"))
        job = await self.next()
        actions = [item("event", "Clinic", start="2027-04-12T12:00", location="West"),
                   item(due="2027-04-13"), item("project", "Review", project="Sail")]
        await self.p.dispatch(result(job, *actions))
        event = self.nc.component("/main-events/", "VEVENT")
        self.assertEqual(event.raw("DTSTART"), "20270412T090000Z")
        self.assertEqual(event.raw("DTEND"), "20270412T100000Z")
        self.assertEqual(event.value("LOCATION"), "West")
        self.assertEqual(self.nc.component("/main/").raw("DUE"), "20270413")
        self.assertEqual(dav.categories_of(self.nc.component("/project/")), ["Sail"])
        self.assertEqual([c["name"] for c in self.nc.lists], ["Main", "Main", "Project"])
        await self.p.cloud.scan()
        self.assertEqual(self.count(), 0)
        self.receive(message("$other", "Same notification", SMS), "!sms")
        await self.p.dispatch(result(await self.next(), *actions))
        self.assertEqual(len([call for call in self.nc.calls if call[0] == "write"]), 3)

    async def test_edits_update_only_unchanged_outputs_and_redaction_stops_pending_work(self):
        def edit(number):
            self.receive(message(f"$edit{number}", "* changed", **{
                "m.relates_to": {"rel_type": "m.replace", "event_id": "$one"},
                "m.new_content": {"msgtype": "m.text", "body": "Updated"}}))

        self.receive(message("$one", "Exam"))
        await self.p.dispatch(result(await self.next(), item()))
        edit(1)
        await self.p.dispatch(result(await self.next(), item(due="2027-01-01")))
        self.assertEqual(self.nc.component("/main/").raw("DUE"), "20270101")
        self.nc.task("User edit", ["keep"], next(iter(self.nc.items)))
        edit(2)
        await self.p.dispatch(result(await self.next(), item(title="Overwrite")))
        self.assertEqual(self.nc.component("/main/").value("SUMMARY"), "User edit")
        self.receive(message("$cancel", "Exam"))
        job = await self.next()
        self.receive(dict(type="m.room.redaction", event_id="$redact", redacts="$cancel"))
        with self.assertRaises(ToolError):
            await self.p.dispatch(result(job, item()))

    async def test_edit_during_classification_cannot_apply_stale_results(self):
        self.receive(message("$source", "First", "@me:local.test"), "!links")
        job = await self.next()
        edit = {"m.relates_to": {"rel_type": "m.replace", "event_id": "$source"},
                "m.new_content": {"msgtype": "m.text", "body": "Revised"}}
        self.receive(message("$other", "*", "@other:local.test", **edit), "!links")
        self.assertEqual(self.p.db.execute("SELECT lease FROM jobs").fetchone()[0], job["lease"])
        self.receive(message("$mine", "*", "@me:local.test", **edit), "!links")
        with self.assertRaises(ToolError):
            await self.p.dispatch(result(job, item()))
        self.assertEqual((await self.next())["input"]["text"], "Revised")
        self.assertFalse(self.nc.items)

    async def test_edit_of_one_commitment_cannot_overwrite_a_different_one(self):
        self.receive(message("$two", "Two exams"))
        await self.p.dispatch(result(await self.next(), item(title="Art"), item(title="Biology")))
        self.receive(message("$changed", "*", **{
            "m.relates_to": {"rel_type": "m.replace", "event_id": "$two"},
            "m.new_content": {"msgtype": "m.text", "body": "Biology on Friday"}}))
        await self.p.dispatch(result(await self.next(), item(title="Biology", due="2026-12-25")))
        tasks = [dav.main_component(dav.parse_ics(obj["ics"]), "VTODO") for obj in self.nc.items.values()]
        self.assertEqual({t.value("SUMMARY"): t.raw("DUE") for t in tasks},
                         {"Art": None, "Biology": "20261225"})

    async def test_changed_tasks_preserve_tags_no_feedback_and_stale_answer_skipped(self):
        self.nc.task("Review Sail", ["urgent"])
        await self.p.cloud.scan()
        job = await self.next()
        self.assertEqual(job["input"]["mode"], "tag")
        self.assertNotIn("/main/", str(job))
        await self.p.dispatch(result(job, tag="Sail"))
        self.assertEqual(dav.categories_of(self.nc.component("/main/")), ["urgent", "Sail"])
        await self.p.cloud.scan()
        self.assertEqual(self.count(), 0)
        before = list(self.nc.calls)
        await self.p.cloud.scan()
        self.assertEqual(self.nc.calls, before)
        self.nc.task("Review Sail", ["urgent"])
        await self.p.cloud.scan()
        self.assertEqual(self.count(), 0, "A deliberate tag removal must stick")
        self.nc.task("New Sail job", ["urgent"])
        await self.p.cloud.scan()
        job = await self.next()
        self.nc.task("Different job", ["Example"])
        await self.p.dispatch(result(job, tag="Sail"))
        self.assertEqual(dav.categories_of(self.nc.component("/main/")), ["Example"])

    async def test_existing_and_unrelated_tasks_are_left_alone(self):
        self.nc.task("Existing Sail task", [])
        with self.p.db:
            self.p.save("lists", "")
        await self.p.cloud.scan()
        self.assertEqual(self.count(), 0)
        self.nc.lists.extend([
            dict(name="Project", href="/project/", components=["VTODO"], writable=True, ctag="1"),
            dict(name="Main", href="/other/", components=["VTODO"], writable=True, ctag="1"),
            dict(name="Ignore", href="/ignore/", components=["VTODO"], writable=True, ctag="1"),
        ])
        self.nc.calls.clear()
        self.nc.task("New Sail task", [], "/project/two.ics")
        await self.p.cloud.scan()
        self.assertEqual(self.nc.calls, [("read", "/project/")])
        job = await self.next()
        self.assertEqual(job["input"]["title"], "New Sail task")
        self.nc.lists[1]["writable"] = False
        await self.p.dispatch(result(job, tag="Sail"))
        self.assertFalse(dav.categories_of(self.nc.component("/project/")))

    async def test_wrong_actions_and_unknown_projects_cannot_write(self):
        for index, proposal in enumerate([item("delete"), item("event", start="bad"),
                                          item("project", project="forged"), item(href="/other/")]):
            self.receive(message(f"$x{index}", "Update"))
            job = await self.next()
            with self.assertRaises(ToolError):
                await self.p.dispatch(result(job, item(), proposal))
        self.assertFalse(self.nc.items)
        self.nc.task("Sail", [])
        await self.p.cloud.scan()
        with self.assertRaises(ToolError):
            await self.p.dispatch(result(await self.next(), item()))
        with self.assertRaises(ToolError):
            await self.p.dispatch({"op": "send"})
        self.assertEqual(len(self.nc.items), 1)

    async def test_status_and_manual_retry_are_limited_to_exhausted_jobs(self):
        self.receive(message("$one", "Success"))
        await self.p.dispatch(result(await self.next(), item()))
        self.receive(message("$two", "Could not classify"))
        for attempt in range(planner.MAX_ATTEMPTS):
            self.p.db.execute("UPDATE jobs SET ready=0")
            job = await self.next()
            self.assertEqual(await self.p.dispatch({"op": "retry_failed"}), {"retried": 0})
            await self.p.dispatch({"op": "retry", "lease": job["lease"]})
        status = await self.p.dispatch({"op": "status"})
        self.assertTrue(status["listsReady"])
        self.assertEqual((status["failed"], status["pending"], status["projectCount"]), (1, 1, 2))
        self.assertNotIn("Could not classify", str(status))
        self.assertEqual(await self.p.dispatch({"op": "retry_failed"}), {"retried": 1})
        self.assertEqual((await self.next())["input"]["text"], "Could not classify")
        self.assertEqual(len(self.nc.items), 1)

    def test_worker_reads_shared_edits_on_the_next_job(self):
        skill = Path(self.folder) / "SKILL.md"
        seen = []

        def request(op, **fields):
            if op == "next":
                if len(seen) == 2:
                    raise StopIteration
                skill.write_text("original" if not seen else "updated")
                return {"input": {}, "lease": "job"}

        with patch.object(worker, "request", request), patch.object(worker, "SKILL", skill), \
                patch.object(worker, "classify", lambda payload, text, schema: seen.append(text)), \
                self.assertRaises(StopIteration):
            worker.run("schema")
        self.assertEqual(seen, ["original", "updated"])

    def test_worker_uses_installed_skill_and_passes_content_only_on_stdin(self):
        skill = (server.parents[1] / "matrix/shell-skills/plan-inbox/SKILL.md").read_text()
        schema = str(server / "planner/output.json")
        answer = {"items": [], "tag": ""}

        def classify(args, **options):
            self.assertEqual(args[0], "codex")
            self.assertIn("--ephemeral", args)
            self.assertIn("--no-subagents", args)
            self.assertEqual(args[args.index("--disable") + 1], "shell_tool")
            self.assertEqual(args[args.index("--sandbox") + 1], "read-only")
            self.assertIn('web_search="disabled"', args)
            self.assertEqual(args[args.index("--output-schema") + 1], schema)
            self.assertIn(skill.encode(), options["input"])
            self.assertIn(b"SAMPLE_MAIL", options["input"])
            self.assertNotIn("SAMPLE_MAIL", str(args))
            self.assertEqual(options["env"]["CODEX_HOME"], options["cwd"])
            self.assertEqual(options["stderr"], worker.subprocess.DEVNULL)
            Path(args[args.index("--output-last-message") + 1]).write_text(json.dumps(answer))

        with patch.object(worker.subprocess, "run", classify):
            self.assertEqual(worker.classify({"text": "SAMPLE_MAIL"}, skill, schema), answer)

    async def test_worker_socket_and_expired_leases(self):
        path = self.folder + "/planner.sock"
        listener = self.enterContext(socket.socket(socket.AF_UNIX))
        listener.bind(path)
        listener.listen()
        self.enterContext(patch.object(worker, "SOCKET", path))
        service = asyncio.create_task(shell_socket.serve(listener, self.p.dispatch, "planner"))
        try:
            self.receive(message("$date", "Meeting"))
            job = await asyncio.to_thread(worker.request, "next")
            await asyncio.to_thread(worker.request, "retry", lease=job["lease"])
            with self.assertRaises(ToolError):
                await self.p.dispatch(result(job, item()))
            self.p.db.execute("UPDATE jobs SET ready=0")
            job = await asyncio.to_thread(worker.request, "next")
            self.assertEqual(await asyncio.to_thread(worker.request, **result(
                job, item("event", "Meeting", start="2027-04-12"))), "ok")
            self.assertEqual(self.nc.component("/main-events/", "VEVENT").raw("DTEND"), "20270413")
            self.assertEqual((await asyncio.to_thread(worker.request, "status"))["pending"], 0)
        finally:
            service.cancel()
            await asyncio.gather(service, return_exceptions=True)

    async def test_background_service_picks_up_new_mail_without_exposing_general_tools(self):
        listener = self.enterContext(socket.socket(socket.AF_UNIX))
        path = self.folder + "/background.sock"
        listener.bind(path)
        listener.listen()
        self.enterContext(patch.object(worker, "SOCKET", path))
        activation = self.enterContext(patch.object(planner, "activation_socket", return_value=listener))
        self.context.background = Mock()
        done = asyncio.Event()

        async def sync(method, endpoint, params, **kwargs):
            if "since" not in params:
                return {"next_batch": "initial"}
            if params["since"] == "initial":
                return {"next_batch": "current", "rooms": {"join": {"!mail": {
                    "timeline": {"events": [message("$one", "Exam tomorrow")]}}}}}
            await done.wait()

        self.chat.request.side_effect = sync
        registry = Mock()
        planner.register(registry, CONFIG, self.context)
        self.assertFalse(registry.mock_calls)
        service = asyncio.create_task(self.context.background.call_args.args[0]())
        try:
            job = await asyncio.wait_for(asyncio.to_thread(worker.request, "next"), 3)
            self.assertEqual(job["input"]["text"], "Exam tomorrow")
            activation.assert_called_once_with("matrix-planner.socket")
            await asyncio.to_thread(worker.request, **result(job, item(due="2026-12-23")))
            self.assertEqual(self.nc.component("/main/").raw("DUE"), "20261223")
        finally:
            service.cancel()
            await asyncio.gather(service, return_exceptions=True)
