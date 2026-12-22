"""Test mailbox access against synthetic Synapse rooms. Never contact a server."""

import asyncio
from contextlib import redirect_stdout
import io
from pathlib import Path
import socket
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock, Mock, patch

server = Path(__file__).resolve().parents[1] / "modules/server"
sys.path[:0] = [str(server / "synapse"), str(server / "agent-tools")]
# Only Chat's HTTP transport needs aiohttp. Replace it before loading the module.
with patch.dict(sys.modules, aiohttp=Mock()):
    import tools_chat
    import shell_mail
    from agent_common import ToolError
import shell_client


BOT = "@postmoogle:test"
BOX = "inbox@example.test"
ME = "@owner:test"


def event(ident, body, sender=BOT, root=None, ts=1):
    content = {"msgtype": "m.text", "body": body}
    if root:
        content["m.relates_to"] = {"rel_type": "m.thread", "event_id": root,
                                   "m.in_reply_to": {"event_id": root}}
    return {"event_id": ident, "type": "m.room.message", "origin_server_ts": ts * 1000,
            "sender": sender, "content": content}


def ref(ident):
    return "m:" + tools_chat.short_ref(ident)


class MailTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.config = {"mailboxes": [BOX, "other@example.test"], "bot": BOT}
        context = SimpleNamespace(shared={}, state_dir="/unused", timezone="UTC", background=Mock())
        handlers = {}

        def tool(name, *args, **kwargs):
            return lambda handler: handlers.setdefault(name, handler)

        with patch.dict(sys.modules, shell_mail=shell_mail):
            tools_chat.register(SimpleNamespace(tool=tool), {
                "homeserver": "https://example.invalid", "user": "owner", "serverName": "test",
                "kinds": {"mail": "^@postmoogle:"}, "shellMail": self.config,
            }, context)
        self.email_send = handlers["email_send"]
        self.chat = context.shared["chat"]
        self.chat.ready.set()
        self.chat.request = AsyncMock(side_effect=AssertionError("unexpected Matrix request"))
        self.chat.answer_to = AsyncMock(return_value={"text": "Bridge response"})
        self.chat.send = AsyncMock(return_value="$sent")
        self.box = self.room("!inbox:test", BOX, event("$post", "Original mail"))
        self.chat.timeline_event(self.box, event("$reply", "My reply", ME, "$post", 2))
        self.private = self.room("!private:test", "Private chat", event("$secret", "Private", "@friend:test"))
        self.room("!other:test", "Disabled mailbox", event("$other", "Other mail"))
        self.room("!fake:test", "other@example.test", event("$fake", "Impersonator", "@postmoogle:elsewhere"))

    def room(self, ident, name, first):
        room = tools_chat.Room(ident)
        room.name = name
        self.chat.rooms[ident] = room
        self.chat.timeline_event(room, first)
        return room

    async def run_mail(self, *args):
        service, query = shell_client.arguments(["synapse", *args])
        self.assertEqual(service, "synapse")
        return await shell_mail.dispatch(self.chat, self.config, self.email_send, query)

    async def test_rooms_history_unread_and_full_message(self):
        self.box.notifications = 1
        rooms = await self.run_mail("rooms")
        self.assertIn(BOX, rooms)
        self.assertIn("1 unread", rooms)
        for secret in ("Private", "Other mail", "Impersonator"):
            self.assertNotIn(secret, rooms)
        recent = await self.run_mail("messages", "--limit", "2", "--room", BOX)
        self.assertLess(recent.index("My reply"), recent.index("Original mail"))
        self.assertIn("you", recent)
        self.assertIn(ref("$post"), recent)
        unread = await self.run_mail("messages", "--unread")
        self.assertIn("Original mail", unread)
        self.assertNotIn("My reply", unread)
        self.assertIn("My reply", await self.run_mail("show", ref("$reply")))
        self.chat.request.assert_not_called()

    async def test_search_filters_both_request_and_response(self):
        self.chat.search = AsyncMock(return_value=([
            (self.box, self.box.messages[0]), (self.private, self.private.messages[0])], 2))
        result = await self.run_mail("search", "mail", "--limit", "5")
        self.chat.search.assert_awaited_once_with("mail", rooms=[self.box.id], limit=5)
        self.assertIn("Original mail", result)
        self.assertNotIn("Private", result)
        del self.chat.rooms[self.box.id]
        with self.assertRaisesRegex(ToolError, "No configured"):
            await self.run_mail("search", "anything")
        self.chat.search.assert_awaited_once()

    async def test_thread_follows_root_and_paginates_beyond_cached_replies(self):
        self.chat.request.side_effect = [
            {"chunk": [event("$new", "Newest", BOT, "$post", 3)], "next_batch": "older"},
            {"chunk": [event("$reply", "My reply", ME, "$post", 2)]},
        ]
        text = await self.run_mail("thread", ref("$reply"))
        self.assertLess(text.index("Original mail"), text.index("My reply"))
        self.assertLess(text.index("My reply"), text.index("Newest"))
        self.assertIn(ref("$new"), text)
        first, second = self.chat.request.await_args_list
        self.assertEqual(first.args, ("GET", "rooms/%21inbox%3Atest/relations/%24post/m.thread"))
        self.assertEqual(first.kwargs["version"], "v1")
        self.assertEqual(second.kwargs["params"]["from"], "older")

    async def test_send_and_reply_use_the_existing_postmoogle_handler(self):
        with patch.object(sys, "stdin", io.StringIO("First\nSecond")):
            result = await self.run_mail("send", "--from", BOX, "--to", "to@example.test, more@example.test",
                                         "--subject", "Subject", "--body", "-")
        self.assertIn("Bridge response", result)
        self.chat.send.assert_awaited_once_with(self.box, "!pm send to@example.test,more@example.test\nSubject\nFirst\nSecond")
        self.assertEqual(self.chat.answer_to.await_args.args[1], "$sent")
        await self.run_mail("reply", ref("$reply"), "--body", "Thanks")
        self.assertEqual(self.chat.answer_to.await_args.args[1], "$post")
        self.chat.send.assert_awaited_with(self.box, "Thanks", relates={
            "rel_type": "m.thread", "event_id": "$post", "is_falling_back": True,
            "m.in_reply_to": {"event_id": "$reply"},
        })

    async def test_reply_reports_only_a_new_bridge_notice_on_the_same_thread(self):
        del self.chat.answer_to
        for ident, root, stamp in [("$old", "$post", 8), ("$confirmation", "$post", 11),
                                   ("$different", "$other", 12), ("$incoming", "$post", 13)]:
            item = event(ident, ident, BOT, root, stamp)
            if ident != "$incoming":
                item["content"]["msgtype"] = "m.notice"
            self.chat.timeline_event(self.box, item)
        with patch.object(tools_chat.time, "time", return_value=10), patch.object(tools_chat.asyncio, "sleep", AsyncMock()):
            result = await self.run_mail("reply", ref("$post"), "--body", "Thanks")
        self.assertIn("$confirmation", result)

    async def test_untrusted_requests_cannot_reach_other_rooms_or_bot_commands(self):
        for ident in ("$secret", "$other", "$fake"):
            for action in ("show", "thread", "reply"):
                with self.assertRaises(ToolError):
                    await shell_mail.dispatch(self.chat, self.config, self.email_send,
                                              dict(action=action, message=ref(ident), body="test"))
        for query in [dict(action="chat_send", room="Private chat"), dict(action="messages", room="Private chat"),
                      dict(action="show", message="$secret"), dict(action="search", room="!private:test", words="x"),
                      dict(action="reply", message=ref("$post"), body="  !pm relay example"),
                      dict(action="reply", message=ref("$post"), body="relay example !pm"),
                      dict(action="send", room="inbox", to="to@example.test", subject="test", body="body")]:
            with self.assertRaises(ToolError):
                await shell_mail.dispatch(self.chat, self.config, self.email_send, query)
        self.room("!duplicate:test", BOX, event("$duplicate", "Duplicate"))
        with self.assertRaisesRegex(ToolError, "exact mailbox"):
            await self.run_mail("send", "--from", BOX, "--to", "to@example.test", "--subject", "test", "--body", "x")
        self.chat.send.assert_not_called()
        self.chat.request.assert_not_called()

    async def test_socket_accepts_mail_requests_only(self):
        with tempfile.TemporaryDirectory() as folder, socket.socket(socket.AF_UNIX) as listener:
            path = folder + "/mail.sock"
            listener.bind(path)
            listener.listen()
            with patch.object(shell_mail, "activation_socket", return_value=listener), \
                    patch.dict(shell_client.SOCKETS, synapse=path):
                task = asyncio.create_task(shell_mail.serve(self.chat, self.config, self.email_send))
                try:
                    result = await asyncio.to_thread(shell_client.request, "synapse", {"action": "rooms"})
                    self.assertIn(BOX, result["output"])
                    result = await asyncio.to_thread(shell_client.request, "synapse", {"action": "chat_rooms"})
                    self.assertIn("error", result)
                    result = await asyncio.to_thread(shell_client.request, "synapse", {"op": "add", "title": "test"})
                    self.assertIn("error", result)
                finally:
                    task.cancel()
                    await asyncio.gather(task, return_exceptions=True)

    def test_client_handles_offline_host_and_untrusted_terminal_output(self):
        with patch.object(shell_client, "request", side_effect=ConnectionError), self.assertRaisesRegex(SystemExit, "mjolnir"):
            shell_client.main(["synapse", "rooms"])
        with patch.object(shell_client, "request", return_value={"output": "Mail\x1b[0m"}), redirect_stdout(io.StringIO()) as out:
            shell_client.main(["synapse", "rooms"])
        self.assertNotIn("\x1b", out.getvalue())
