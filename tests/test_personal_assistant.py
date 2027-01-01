"""Offline integration checks for the assistant. Only local test sockets are used."""

import asyncio
import collections
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from types import ModuleType, SimpleNamespace
import unittest
from unittest.mock import AsyncMock, Mock, call, patch

try:
    import aiohttp
    from aiohttp import web
    from aiohttp.test_utils import TestServer
except ImportError:
    if __name__ == "__main__":
        raise
    raise unittest.SkipTest("Run the personal assistant checks with aiohttp installed.")


ROOT = Path(__file__).resolve().parents[1]
MODEL = "gpt-6.3-astra(high)"


def generated(name):
    # Load the exact shared clients that the Nix modules copy into each service.
    module = ModuleType(name)
    code = subprocess.check_output([
        "nix-instantiate", "--eval", "--raw", "--expr",
        "import ./modules/server/synapse/" + name.replace("_", "-") +
        "-lib.nix { pkgs.writeText = _: text: text; }",
    ], cwd=ROOT)
    exec(code, module.__dict__)
    return module


with patch.dict(sys.modules, llm_client=generated("llm_client"), matrix_client=generated("matrix_client")):
    sys.path[:0] = [str(ROOT / path) for path in (
        "modules/server/agent", "modules/server/assistant", "modules/server/agent-tools",
        "modules/server/nextcloud", "modules/server/synapse", "matrix/system/assistant-shell", "matrix/system/voice")]
    import agent
    import agent_server
    import assistant
    import assistant_client
    import device
    import logos
    import nextcloud_api
    import shell_agent
    import tools_chat
    import tools_github
    import tools_nextcloud
    import tools_web
    import voice_server
    from agent_common import assistant_request, ChoiceRequired, ToolError
    from file_reader import Reader


def functions(*calls):
    return {"tool_calls": [
        {"id": f"id{i}", "type": "function", "function": {"name": name, "arguments": json.dumps(args)}}
        for i, (name, args) in enumerate(calls)]}


class WorkerTest(unittest.IsolatedAsyncioTestCase):
    async def site(self, app, path):
        runner = web.AppRunner(app, access_log=None)
        await runner.setup()
        self.addAsyncCleanup(runner.cleanup)
        await web.UnixSite(runner, str(path)).start()

    async def asyncSetUp(self):
        directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.rounds, self.answers, self.actions = [], collections.deque(), []
        self.headers = {}

        async def proxy(request):
            self.rounds.append(await request.json())
            self.assertEqual(request.headers["Authorization"], "Bearer host-only")
            result = self.answers.popleft()
            if isinstance(result, int):
                return web.Response(status=result, headers=self.headers)
            return web.json_response({"choices": [{"message": result}]})

        app = web.Application()
        app.router.add_post("/v1/chat/completions", proxy)
        server = await self.enterAsyncContext(TestServer(app))
        self.endpoint = str(server.make_url("/v1/chat/completions"))
        self.context = agent_server.Context({"stateDir": str(directory)})
        await self.context.start()
        self.addAsyncCleanup(self.context.stop)
        registry = agent_server.Registry()

        @registry.tool("action", "record one action", read_only=False)
        async def action(args):
            self.assertTrue(assistant_request.get())
            self.actions.append(args)
            return "done"

        @registry.tool("choose", "pick one")
        async def choose(args):
            raise ChoiceRequired("Which calendar? Work or Home?")

        @registry.tool("picture", "inspect a photo")
        async def picture(args):
            reader = Reader({"vision": {"url": str(server.make_url("/v1")),
                                       "model": MODEL, "apiKey": "host-only"}}, self.context)
            return await reader.ask_vision([], "Describe")

        registry.tool("github_cli", "host only")(action)
        tools_nextcloud.register(registry, {}, self.context)
        self.host = agent_server.Server(registry, self.context, "network-only")
        cfg = {"model": MODEL, "endpoint": self.endpoint, "httpTimeout": 4, "apiKey": "host-only"}
        await self.site(self.host.assistant_app(cfg), directory / "tools.sock")
        self.session = await self.enterAsyncContext(aiohttp.ClientSession(
            connector=aiohttp.UnixConnector(path=str(directory / "tools.sock"))))
        self.worker = agent.Agent(self.session, dict(
            prompt="Owner {datetime}", model=MODEL, mcpUrl="http://localhost/mcp",
            endpoint="http://localhost/v1/chat/completions", httpTimeout=4,
        ), str(directory / "history"), command=shell_agent.run_command)
        socket = str(directory / "assistant.sock")
        await self.site(shell_agent.application(self.worker), socket)
        with patch.dict(sys.modules, assistant_client=assistant_client):
            self.client = agent.connect(None, {"shellSocket": socket, "httpTimeout": 5}, None)

    async def test_private_connection_and_terminal_history(self):
        self.assertNotEqual(self.worker.path("!abc/test:local"), self.worker.path("!abc_test:local"))
        self.answers.extend([functions(("shell", {"argv": ["printf", "%s", "$HOME"]})),
                             {"content": "done"}, {"content": "separate"}, {"content": "again"}])
        self.assertEqual(await self.client.ask("!room:test", "print literally"), "done")
        self.assertIn("exit 0\n$HOME", self.rounds[-1]["messages"][-1]["content"])
        self.assertNotIn("host-only", json.dumps(self.rounds))
        self.assertNotIn("{datetime}", self.rounds[0]["messages"][0]["content"])
        await self.client.ask("voice-phone", "next track")
        self.assertNotIn("print literally", str(self.rounds[-1]))
        await self.client.ask("!room:test", "what was that?")
        self.assertIn("print literally", str(self.rounds[-1]))
        await self.client.reset("!room:test")
        self.assertEqual(self.worker.load("!room:test"), [])
        self.assertTrue(self.worker.load("voice-phone"))

    async def test_shared_skill_changes_apply_to_the_next_request(self):
        with tempfile.TemporaryDirectory() as folder:
            skill = Path(folder) / "SKILL.md"
            self.worker.config.pop("prompt")
            self.worker.config["promptFile"] = str(skill)
            for text in ("Initial", "Improved"):
                skill.write_text(text + " {datetime}")
                self.answers.append({"content": "done"})
                await self.client.ask("terminal", "test")
                prompt = self.rounds[-1]["messages"][0]["content"]
                self.assertTrue(prompt.startswith(text + " "))
                self.assertNotIn("{datetime}", prompt)

    async def test_room_reply_and_usage_limit(self):
        matrix = SimpleNamespace(user_id="@bot:test", send_text=AsyncMock(), _request=AsyncMock())
        config = {"allowedSenders": ["@owner:test"], "prefix": ""}
        locks = collections.defaultdict(asyncio.Lock)
        self.answers.extend([{"content": "ready"}, 429])
        for text in ("Say ready", "Again"):
            event = {"type": "m.room.message", "sender": "@owner:test",
                     "content": {"msgtype": "m.text", "body": text}}
            await assistant.handle(matrix, self.client, config, {}, locks, {}, "!room:test", event)
        self.assertEqual([r["model"] for r in self.rounds], [MODEL, MODEL])
        first, second = matrix.send_text.await_args_list
        self.assertEqual(first, call("!room:test", "ready"))
        self.assertEqual(second.args[0], "!room:test")
        self.assertTrue(second.args[1].startswith("Usage limit reached."))

    async def test_first_limit_no_retry_no_fallback(self):
        self.answers.append(429)
        with self.assertRaises(agent.LimitReached) as raised:
            await self.client.ask("terminal", "test")
        self.assertFalse(raised.exception.reset_known)
        self.assertEqual([r["model"] for r in self.rounds], [MODEL])
        self.assertEqual(self.worker.load("terminal"), [])

    async def test_later_limit_does_not_repeat_an_action(self):
        self.headers["Retry-After"] = "120"
        self.answers.extend([functions(("action", {"number": 1})), 429])
        with self.assertRaises(agent.LimitReached) as raised:
            await self.client.ask("terminal", "test")
        self.assertEqual(raised.exception.retry_after, 120)
        self.assertEqual(len(self.rounds), 2)
        self.assertEqual(self.actions, [{"number": 1}])
        self.assertFalse(self.worker.load("terminal"))

    async def test_picture_limit_stops_a_batch(self):
        self.answers.extend([functions(("picture", {}), ("action", {})), 429])
        with self.assertRaises(agent.LimitReached):
            await self.client.ask("terminal", "read photo")
        self.assertEqual([r["model"] for r in self.rounds], [MODEL, MODEL])
        self.assertEqual(self.actions, [])

    async def test_ambiguity_stops_batch_and_only_allows_a_question(self):
        self.answers.extend([functions(("choose", {}), ("action", {})), {"content": "Which one?"}])
        self.assertEqual(await self.client.ask("terminal", "add event"), "Which one?")
        self.assertEqual(self.actions, [])
        self.assertEqual(self.rounds[-1]["tool_choice"], "none")
        self.assertIn("Work or Home", self.rounds[-1]["messages"][-2]["content"])

    async def test_private_policy_does_not_affect_authenticated_clients(self):
        self.assertEqual((await self.host.handle(SimpleNamespace(headers={}))).status, 401)
        listing = {t["function"]["name"]: t["function"] for t in await self.worker.tools()}
        self.assertIn("shell", listing)
        self.assertNotIn("github_cli", listing)
        self.assertNotIn("delete", listing["cloud_files"]["parameters"]["properties"]["op"]["enum"])
        self.assertIn("delete", self.host.registry.tools["cloud_files"].input_schema["properties"]["op"]["enum"])
        self.assertIn("github_cli", self.host.available())
        self.assertIn("no tool", await self.worker.call_tool("github_cli", "{}"))
        async with self.session.post("http://localhost/v1/chat/completions", json={"model": "other"}) as result:
            self.assertEqual(result.status, 400)
        self.assertEqual(self.rounds, [])
        self.assertEqual(self.actions, [])

    async def test_command_validation_deadline_and_output_limit(self):
        for invalid in (None, "ls", [], ["bad\x00name"], [False]):
            self.assertIn("ERROR", await shell_agent.run_command(invalid))
        with self.assertRaises(agent.AskUser):
            await shell_agent.run_command(["sleep", "2"], timeout=.05)
        output = await shell_agent.run_command(["printf", "%050000d", "1"])
        self.assertIn("shortened", output)
        self.assertLess(len(output), 40100)


class DeviceTest(unittest.TestCase):
    def setUp(self):
        self.folder = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.roots = {key: str(self.folder / key) for key in
                      ("nebuchadnezzar", "mjolnir", "storage", "logos", "card", "work")}
        for path in self.roots.values():
            Path(path).mkdir()
        self.enterContext(patch.dict(os.environ, LOGOS_SERIAL="192.0.2.1:5555"))
        self.run = self.enterContext(patch.object(logos, "run", side_effect=AssertionError("unexpected device call")))

    def dispatch(self, *args):
        return device.dispatch(self.roots, list(args))

    def test_file_copy_across_all_roots_is_exclusive(self):
        original = self.folder / "nebuchadnezzar/notes"
        original.write_text("hello")
        previous = "nebuchadnezzar:notes"
        for dest in ("mjolnir", "logos", "card", "storage", "work"):
            target = f"{dest}:note"
            self.dispatch("files", "copy", previous, target)
            self.assertEqual(self.dispatch("files", "read", target), "hello")
            self.assertIn("5 bytes", self.dispatch("files", "du", dest + ":"))
            self.assertEqual(self.dispatch("files", "list", dest + ":"), "note")
            with self.assertRaises(FileExistsError):
                self.dispatch("files", "copy", previous, target)
            previous = target
        self.assertEqual(original.read_text(), "hello")

    def test_private_files_and_links_are_excluded(self):
        home = self.folder / "mjolnir"
        (home / ".ssh").mkdir()
        private = home / ".ssh/id_rsa"
        private.write_text("private")
        (home / "dirlink").symlink_to(home / ".ssh")
        (home / "filelink").symlink_to(private)
        (home / "alias").hardlink_to(private)
        (home / "ordinary").write_text("ok")
        for name in (".ssh/id_rsa", "filelink", "dirlink/anything", "alias", "../logos/note",
                     "Projects/app/secrets/login", "Storage/Data/config", "Backup/Seraph/backup-password",
                     "AppData/server", "Android/data", "id_rsa", "account.pem", "auth-token.txt"):
            with self.subTest(name=name), self.assertRaises((ValueError, OSError)):
                self.dispatch("files", "read", "mjolnir:" + name)
        self.assertNotIn("link", self.dispatch("files", "list", "mjolnir:"))
        for target in ("mjolnir:dirlink/test", "mjolnir:../outside", "mjolnir:.ssh/new", "storage:Data/new"):
            with self.assertRaises((ValueError, OSError)):
                self.dispatch("files", "copy", "mjolnir:ordinary", target)
        self.assertEqual(private.read_text(), "private")

    def test_folder_copy_excludes_private_paths_and_cannot_merge_or_recurse(self):
        source = self.folder / "mjolnir/Storage"
        for name in ("Documents", "Data", "secrets"):
            (source / name).mkdir(parents=True)
            (source / name / "note").write_text("sample")
        (source / "other").symlink_to(source / "Data")
        report = self.dispatch("files", "copy", "mjolnir:Storage", "logos:copy")
        self.assertIn("Skipped 3", report)
        self.assertEqual(self.dispatch("files", "list", "logos:copy"), "Documents/")
        self.assertEqual(self.dispatch("files", "read", "logos:copy/Documents/note"), "sample")
        with self.assertRaises(FileExistsError):
            self.dispatch("files", "copy", "mjolnir:Storage", "logos:copy")
        with self.assertRaises(ValueError):
            self.dispatch("files", "copy", "mjolnir:Storage", "mjolnir:Storage/subfolder")

    def test_raw_adb_unsafe_parameters_and_deletes_are_not_commands(self):
        for args in (["adb", "shell"], ["logos", "shell", "ls"], ["logos", "install", "play", "a.b;ls"],
                     ["logos", "call", "123#"], ["logos", "media", "next;ls"], ["logos", "remove", "--help"], ["files", "move", "a", "b"],
                     ["files", "rm", "logos:photo"], ["mpc", "rm", "test"], ["mpc", "--host", "other"],
                     ["mpc", "add", "https://example.test/track"], ["mpc", "add", "../song"]):
            with self.subTest(args=args), self.assertRaises(ValueError):
                self.dispatch(*args)
        self.run.assert_not_called()

    def test_music_and_call_use_only_logos(self):
        self.run.side_effect = ["playing", "connected", "device", "Status: ok"]
        with patch.dict(os.environ, MPD_HOST="192.0.2.1"):
            self.assertEqual(self.dispatch("mpc", "next"), "playing")
        self.assertIn("requested", self.dispatch("logos", "call", "+90 (555) 123-4567"))
        self.run.assert_has_calls([
            call("mpc", "next"), call("adb", "connect", "192.0.2.1:5555", timeout=10),
            call("adb", "-s", "192.0.2.1:5555", "get-state", timeout=45),
            call("adb", "-s", "192.0.2.1:5555", "shell", "am", "start", "-W", "-a",
                 "android.intent.action.CALL", "-d", "tel:+905551234567", timeout=45)])

    def test_android_media_when_phone_mpd_retired(self):
        with patch.dict(os.environ, MPD_HOST=""), self.assertRaises(ValueError):
            self.dispatch("mpc", "next")
        self.run.assert_not_called()
        self.run.side_effect = ["connected", "device", ""]
        self.assertIn("sent", self.dispatch("logos", "media", "next"))
        self.run.assert_called_with("adb", "-s", "192.0.2.1:5555", "shell", "cmd",
                                    "media_session", "dispatch", "next", timeout=45)

    def test_install_and_remove_verify_state_and_warn(self):
        self.run.side_effect = ["connected", "device", "", "", "APK available in /cache/test.apk",
                                "Success", "package:org.example", "connected", "device",
                                "package:org.example", "Success", ""]
        self.assertIn("rebuild", self.dispatch("logos", "install", "fdroid", "org.example"))
        self.assertIn("rebuild", self.dispatch("logos", "remove", "org.example"))
        self.run.assert_any_call("adb", "-s", "192.0.2.1:5555", "install", "--user", "0", "/cache/test.apk", timeout=45)
        self.run.assert_any_call("adb", "-s", "192.0.2.1:5555", "shell", "pm", "uninstall", "-k",
                                 "--user", "0", "org.example", timeout=45)

    def test_free_install_button_requires_the_exact_foreground_listing(self):
        button = ('<hierarchy><node package="com.android.vending" enabled="true" '
                  'text="Install" bounds="[4,10][24,30]" /></hierarchy>')
        top = "ACTIVITY com.android.vending/Page dat=https://play.google.com/store/apps/details?id="
        with patch.object(logos.time, "sleep"):
            for app, taps in [("org.example.pro", 0), ("org.example", 1)]:
                self.run.reset_mock()
                self.run.side_effect = ["Status: ok", button, top + app + " }", "", "package:org.example"]
                logos.install_play("org.example", {"com.android.vending"})
                self.assertEqual(sum("tap" in c.args for c in self.run.call_args_list), taps)

    def test_store_search_and_unconfirmed_play_prompt(self):
        for store, link in [("play", "/store/apps/details?id=org.example"), ("fdroid", "/packages/org.example/")]:
            results = logos.Results(store)
            results.feed(f'<a href="{link}"><span>Example</span></a>')
            self.assertEqual(results.apps, {"org.example": "Example"})
        self.run.side_effect = ["connected", "device", "package:com.android.vending", "Status: ok",
                                '<hierarchy><node text="Buy" /></hierarchy>', ""]
        self.assertIn("unconfirmed", self.dispatch("logos", "install", "play", "org.example"))
        self.assertFalse(any("tap" in c.args for c in self.run.call_args_list))


class ServiceTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.context = agent_server.Context({"stateDir": "/unused", "timezone": "Europe/Istanbul"})
        self.registry = agent_server.Registry()
        self.cloud = nextcloud_api.Nextcloud(None, "https://cloud.invalid", "owner", "unused", self.context.timezone)
        self.enterContext(patch.object(tools_nextcloud, "Nextcloud", return_value=self.cloud))
        tools_nextcloud.register(self.registry, {
            "url": "unused", "user": "owner", "password": "unused",
            "defaultTaskList": "Main", "defaultCalendar": "Reminders",
        }, self.context)
        tools_chat.register(self.registry, {
            "homeserver": "https://chat.invalid", "user": "owner", "serverName": "test",
            "kinds": {"mail": "^@mail:", "sms": "^@sms_"}, "smsPrefix": "sms_",
        }, self.context)
        self.chat = self.context.shared["chat"]
        self.chat.ready.set()
        self.chat.send = AsyncMock()
        self.chat.request = AsyncMock(side_effect=AssertionError("unexpected Synapse request"))
        self.cloud.request = AsyncMock(return_value=(201, {}, ""))
        self.cloud.request_bytes = AsyncMock(return_value=(201, {}, b""))
        self.cloud.addressbooks = AsyncMock(return_value=[
            dict(name=book, href=f"/remote.php/dav/addressbooks/users/owner/{book}/")
            for book in ("Friends", "Work")])
        self.cloud.calendars = AsyncMock(return_value=[
            dict(name=name, components=[kind], writable=True, href=f"/remote.php/dav/calendars/owner/{name}/")
            for name, kind in (("Main", "VTODO"), ("Reminders", "VEVENT"), ("Review", "VEVENT"))])
        self.cloud.calendar_query = AsyncMock(return_value=[])
        assistant_request.set(True)

    async def tool(self, tool_name, **arguments):
        return await self.registry.tools[tool_name].handler(arguments)

    async def test_nextcloud_operations_blocked_before_request(self):
        for op in ("move", "delete", "share"):
            with self.assertRaises(ToolError):
                await self.tool("cloud_files", op=op, path="a", dest="b")
        for path in ("../another", "Storage/Data/log", "app/SECRETS/msg", ".ssh/key", "id_ed25519"):
            with self.assertRaises(ToolError):
                await self.tool("cloud_files", op="read", path=path)
            with self.assertRaises(ToolError):
                await self.context.shared["nextcloud"].read_bytes(path)
        for method in ("MOVE", "GET", "PUT", "DELETE"):
            with self.assertRaises(ToolError):
                await self.tool("cloud_api", kind="dav", method=method, path="/remote.php/dav/files/owner/a")
        for reference in ("https://other.test", "/remote.php/dav/calendars/%2e%2e/files/owner/a",
                          "/remote.php/dav/files/owner/a"):
            with self.assertRaises(ToolError):
                await self.tool("tasks", op="remove", task=reference)
        self.cloud.request.assert_not_called()
        self.cloud.request_bytes.assert_not_called()

    async def test_nextcloud_creation_requires_a_new_file(self):
        self.cloud.files_list = AsyncMock(return_value=[
            {"name": "note", "type": "file", "size": 42, "path": "/note"},
            {"name": "folder", "type": "folder", "path": "/folder"},
            {"name": "secrets", "type": "folder", "path": "/secrets"},
        ])
        self.assertNotIn("secrets", await self.tool("cloud_files", op="list"))
        with self.assertRaises(ToolError):
            await self.tool("cloud_files", op="copy", path="folder", dest="new")
        await self.tool("cloud_files", op="copy", path="note", dest="copy")
        self.assertEqual(self.cloud.request.call_args.args[0], "COPY")
        self.assertEqual(self.cloud.request.call_args.kwargs["headers"]["Overwrite"], "F")
        await self.tool("cloud_files", op="write", path="new", content="note")
        self.assertEqual(self.cloud.request.call_args.kwargs["headers"]["If-None-Match"], "*")
        self.cloud.files_exists = AsyncMock(return_value=True)
        with self.assertRaises(ChoiceRequired):
            await self.context.shared["nextcloud"].write_bytes("file", b"data")
        self.cloud.files_exists.return_value = False
        await self.context.shared["nextcloud"].write_bytes("file", b"data")
        self.assertEqual(self.cloud.request_bytes.call_args.kwargs["headers"]["If-None-Match"], "*")
        assistant_request.set(False)
        await self.tool("cloud_files", op="write", path="new", content="updated")
        self.assertNotIn("If-None-Match", self.cloud.request.call_args.kwargs["headers"])

    async def test_cloud_conflict_needs_a_new_choice(self):
        self.cloud.request.side_effect = nextcloud_api.NextcloudError("Already exists", 412)
        with self.assertRaises(ChoiceRequired):
            await self.tool("cloud_files", op="write", path="note", content="test")
        self.cloud.request.assert_awaited_once()

    async def test_calendar_address_book_and_task_selection(self):
        event = dict(op="add", title="Review", start="2027-03-20 15:00", remind="30m")
        with self.assertRaises(ChoiceRequired):
            await self.tool("calendar", **event, calendar="Re")
        with self.assertRaises(ChoiceRequired):
            await self.tool("contacts", op="add", name="Ada")
        self.cloud.request.assert_not_called()
        self.assertIn("Reminders", await self.tool("calendar", **event))
        self.assertIn("VALARM", self.cloud.request.call_args.kwargs["body"])
        self.assertIn("Main", await self.tool("tasks", op="add", title="Buy milk"))
        self.assertIn("Friends", await self.tool("contacts", op="add", name="Ada", book="Friends"))
        self.assertIn("/Friends/", self.cloud.request.call_args.args[1])

    async def test_duplicate_people_or_numbers_require_a_choice(self):
        card = {"vcard": "FN:Ada\nTEL:123\nTEL:456", "href": "a.vcf"}
        for cards in ([], [card], [card, card]):
            self.cloud.addressbook_query = AsyncMock(side_effect=[cards, []])
            with self.assertRaises(ChoiceRequired):
                await self.tool("contacts", op="find", text="Ada", recipient="phone")
        self.cloud.addressbook_query = AsyncMock(side_effect=[[dict(card, vcard="FN:Ada\nTEL:123")], []])
        self.assertIn("123", await self.tool("contacts", op="find", text="Ada", recipient="phone"))

    async def test_github_requires_an_unambiguous_destination_before_writing(self):
        tools_github.register(self.registry, {"token": "unused"}, self.context)
        boards = [dict(id=str(i), number=i, title=f"Board {i}", closed=False, url="",
                       fields={"nodes": []}, views={"nodes": []}) for i in (1, 2)]
        repo = dict(id="project", owner={"id": "owner"}, nameWithOwner="owner/project",
                    hasIssuesEnabled=True, labels={"nodes": []}, projectsV2={"nodes": boards})
        api = AsyncMock()
        api.rest.return_value = {"login": "owner"}
        api.graphql.return_value = {"repository": repo}
        with patch.object(tools_github, "GitHub", return_value=api):
            with self.assertRaisesRegex(ChoiceRequired, "Board 1.*Board 2"):
                await self.tool("github_issues", op="create", repo="owner/project", title="Sample")
        api.rest.assert_awaited_once_with("GET", "/user")
        api.graphql.assert_awaited_once()

    def room(self, name, sender):
        room = tools_chat.Room(f"!{len(self.chat.rooms)}:test")
        room.name = name
        room.senders.add(sender)
        self.chat.rooms[room.id] = room
        return room

    async def test_joined_rooms_pagination_and_ambiguous_sends(self):
        first = self.room("Team", "@friend:test")
        self.room("Team", "@other:test")
        self.room("Box", "@mail:test")
        self.room("Box 2", "@mail:test")
        self.assertIn("offset=2", await self.tool("chat_rooms", limit=2))
        self.assertIn("Box 2", await self.tool("chat_rooms", offset=3))
        with self.assertRaises(ChoiceRequired):
            await self.tool("chat_send", to="Team", text="hello")
        with self.assertRaises(ChoiceRequired):
            await self.tool("email_send", to="a@example.test", subject="Hello", body="hello")
        self.chat.send.assert_not_called()
        await self.tool("chat_send", to=first.id, text="hello")
        self.chat.send.assert_awaited_once_with(first, "hello", relates=None)

    async def test_start_sms_only_after_matching_bridge_notice(self):
        number, ghost = "+905551234567", "@sms_905551234567:test"

        async def create(method, path, body, timeout):
            self.assertEqual((method, path), ("POST", "createRoom"))
            self.assertEqual(body["invite"], [ghost])
            self.assertEqual(body["preset"], "private_chat")
            self.chat.send.assert_not_called()
            room = self.room("SMS", ghost)
            room.messages.append({"msgtype": "m.notice", "sender": ghost, "ts": 1,
                                  "text": f"Texts to {number} go out from your phone; its answers come here."})
            return {"room_id": room.id}

        self.chat.request.side_effect = create
        answer = await self.tool("chat_send", kind="sms", to=number, text="hello")
        self.assertIn("unconfirmed", answer)
        self.chat.send.assert_awaited_once()
        with self.assertRaises(ChoiceRequired):
            await self.tool("chat_send", kind="sms", to="+445551234567", text="other")
        with self.assertRaises(ToolError):
            await self.tool("chat_send", kind="sms", to=number, file="m:abc123")
        self.chat.send.assert_awaited_once()
        self.chat.request.assert_awaited_once()

    async def test_sms_redirect_does_not_send(self):
        def redirected(*args, **kwargs):
            ghost = kwargs["body"]["invite"][0]
            room = self.room("Other", ghost)
            room.messages.append({"msgtype": "m.notice", "sender": ghost, "ts": 1,
                                  "text": "This number has a room already."})
            return {"room_id": room.id}

        self.chat.request.side_effect = redirected
        with self.assertRaises(ChoiceRequired):
            await self.tool("chat_send", kind="sms", to="05551234567", text="hello")
        self.chat.send.assert_not_called()

    async def test_istanbul_prayers_and_weather(self):
        tools_web.register(self.registry, {"weatherLocation": "Istanbul"}, self.context)
        data = {"date": {"gregorian": {"date": "20-03-2027"}},
                "timings": {name: "12:34" for name in ("Fajr", "Sunrise", "Dhuhr", "Asr", "Maghrib", "Isha")},
                "meta": {"timezone": "Europe/Istanbul", "method": {"id": 13}}}
        replies = iter([{"data": data}, {"data": data},
                        {"results": [{"name": "Istanbul", "latitude": 41, "longitude": 29}]},
                        {"current": {"temperature_2m": 15}}])

        async def chunks(response, _):
            raw = json.dumps(response).encode()
            yield raw[:10]
            yield raw[10:]

        def get(*args, **kwargs):
            manager = AsyncMock()
            manager.__aenter__.return_value = SimpleNamespace(
                status=200, content=SimpleNamespace(iter_chunked=lambda n: chunks(next(replies), n)))
            return manager

        self.context.session = Mock()
        self.context.session.get.side_effect = get
        times = await self.tool("web", op="prayer_times", date="2027-03-20")
        self.assertIn("Isha 12:34", times)
        self.assertIn("20-03-2027?city=Istanbul&country=Turkey&method=13", self.context.session.get.call_args.args[0])
        data["meta"]["method"]["id"] = 1
        with self.assertRaises(ToolError):
            await self.tool("web", op="prayer_times", date="2027-03-20")
        self.assertIn("Istanbul now: 15", await self.tool("web", op="weather"))

    async def test_owner_only_invites_requests_and_voice(self):
        matrix = SimpleNamespace(user_id="@bot:test", join=AsyncMock(), send_text=AsyncMock(), _request=AsyncMock())
        config = {"rooms": ["assistant"], "allowedSenders": ["@owner:test"], "prefix": ""}
        batch = {"rooms": {"invite": {"!new:test": {"invite_state": {"events": [
            {"type": "m.room.name", "content": {"name": "assistant"}},
            {"type": "m.room.member", "sender": "@stranger:test", "state_key": matrix.user_id,
             "content": {"membership": "invite"}},
        ]}}}}}
        await assistant.accept_invites(matrix, config, {}, batch)
        matrix.join.assert_not_called()
        client = SimpleNamespace(ask=AsyncMock(), reset=AsyncMock())
        event = {"type": "m.room.message", "sender": "@stranger:test", "content": {"msgtype": "m.text", "body": "!reset"}}
        locks = collections.defaultdict(asyncio.Lock)
        await assistant.handle(matrix, client, config, {}, locks, {}, "!room:test", event)
        client.reset.assert_not_called()
        event["sender"] = "@owner:test"
        event["content"]["org.matrix.agent.outgoing"] = True
        await assistant.handle(matrix, client, config, {}, locks, {}, "!room:test", event)
        client.reset.assert_not_called()
        del event["content"]["org.matrix.agent.outgoing"]
        await assistant.handle(matrix, client, config, {}, locks, {}, "!room:test", event)
        client.reset.assert_awaited_once_with("!room:test")
        with patch.object(voice_server, "SpeechToText"):
            voice = voice_server.Server({"allowedAddresses": ["192.0.2.1"], "stt": {}, "tts": {"voices": {}}})
        handler = AsyncMock(return_value="accepted")
        self.assertEqual((await voice.guard(SimpleNamespace(remote="192.0.2.2"), handler)).status, 403)
        self.assertEqual(await voice.guard(SimpleNamespace(remote="192.0.2.1"), handler), "accepted")
        handler.assert_awaited_once()
        await voice_server.ask_agent(client, "voice-phone", "next track", "en")
        self.assertIn("next track", client.ask.call_args.args[1])


if __name__ == "__main__":
    unittest.main()
