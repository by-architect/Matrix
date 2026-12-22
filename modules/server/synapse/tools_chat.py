#!/usr/bin/env python3
"""Chat tools for the agent: rooms, unread messages, reading, searching,
sending, email, files.

Everything bridged here ends up as a Matrix room -- WhatsApp, Signal and
Discord chats, SMS threads (KDE Connect), mailboxes (Postmoogle), GitHub
-- so one Matrix account sees all of it. These tools act as that
account, the admin user who owns the bridged rooms, which is also why they can
say what is *unread*: unread is per user, and these are the user's own read
receipts.

A Matrix client, then, kept small: it logs in once (the access token is kept,
so a restart does not make a new device), does one full sync, and then follows
the account with long-poll syncs for as long as the server runs. Every tool
answers from that live picture -- names, the last messages of every room,
unread counts -- instead of asking Synapse for everything on each call, which
is what made the old assistant slow enough to time out. Search goes to
Synapse, which indexes every message.

Every message is shown with a short id, [m:abc123]. That id is how the agent
reads a long message whole (an email), replies to one, reads or saves the
file it carries, or forwards that file to someone else.

People and feeds: a room of people (a WhatsApp chat, an SMS thread, a
mailbox) is what "unread messages" means; a feed (GitHub, RSS, the machines'
logs, the rooms of this server's own bots) is not, unless asked for by kind.
Messages from this server's own bots, and status notices from the bridges'
bots, do not count as unread anywhere.

What counts as unread: messages from others after the user's own read
receipt, or, when the receipt is older than what is held, Synapse's own count
of notifying messages. A room the user muted has no notifying messages and so
is not reported as unread, which is what muting is for.

Sending is as the user: a message in an SMS room goes out as a text message,
in a WhatsApp room as a WhatsApp message, a reply in an email's thread as an
email reply, and `!pm send` in a mailbox room as a new email. The tool refuses
to guess between two rooms with the same name.

Invitations from this server's own bots (the assistant's reminder room, the
music room) are accepted, so what they post reaches the user without an
invitation to click.
"""

import asyncio
import base64
import collections
import datetime
import hashlib
import json
import logging
import mimetypes
import os
import re
import time
import urllib.parse

import aiohttp

from agent_common import (ChoiceRequired, ToolError, assistant_request, choice, clip, flag, local_time, need, number,
                          parse_when, seconds_of, zone_of)
from file_reader import sniff

log = logging.getLogger("agent-tools.chat")

HELD = 60                      # messages kept per room
MAX_FILE = 40 * 1024 * 1024    # attachments larger than this are not downloaded
FILE_TYPES = ("m.image", "m.file", "m.video", "m.audio")
MUSIC_KEY = "org.matrix.agent.music"

SYNC_FILTER = {
    "presence": {"types": []},
    "account_data": {"types": ["m.direct"]},
    "room": {
        "state": {
            "lazy_load_members": True,
            "types": ["m.room.name", "m.room.canonical_alias", "m.room.topic",
                      "m.room.member", "m.room.create"],
        },
        "timeline": {
            "limit": 30,
            "lazy_load_members": True,
            "types": ["m.room.message", "m.room.encrypted", "m.sticker", "m.room.redaction",
                      "m.room.member", "m.room.name", "m.room.canonical_alias", "m.room.topic"],
        },
        "ephemeral": {"types": ["m.receipt"]},
        "account_data": {"types": []},
    },
}

EMAIL = re.compile(r"^[^@\s,]+@[^@\s,]+\.[^@\s,]+$")
REF = re.compile(r"^\[?\s*m:\s*([a-z2-7]{6})\s*\]?$", re.I)


def localpart(user_id):
    return user_id.split(":", 1)[0].lstrip("@")


def short_ref(event_id):
    return base64.b32encode(hashlib.sha1(event_id.encode()).digest())[:6].decode().lower()


def digits(text):
    return re.sub(r"\D", "", str(text or ""))


def strip_reply_fallback(body):
    """The quoted lines ("> <@x> said ...") older clients put above a reply."""
    lines = body.split("\n")
    if not lines or not lines[0].startswith("> "):
        return body
    while lines and lines[0].startswith(">"):
        lines.pop(0)
    while lines and not lines[0].strip():
        lines.pop(0)
    return "\n".join(lines) or body


def file_of(content):
    if content.get("msgtype") not in FILE_TYPES and "url" not in content and "file" not in content:
        return None
    info = content.get("info") or {}
    encrypted = content.get("file") or {}
    url = content.get("url") or encrypted.get("url")
    if not url:
        return None
    return {
        "name": content.get("filename") or content.get("body") or "file",
        "mime": info.get("mimetype") or "",
        "size": info.get("size") or 0,
        "url": url,
        "encrypted": bool(encrypted),
        "info": info,
    }


def text_of(event):
    content = event.get("content") or {}
    if event.get("type") == "m.room.encrypted":
        return "[encrypted message]"
    if not content:
        return "[deleted]"
    kind = content.get("msgtype", "")
    body = content.get("body") or ""
    if event.get("type") == "m.sticker":
        return f"[sticker: {body}]"
    if kind in FILE_TYPES:
        name = content.get("filename") or body
        caption = body if content.get("filename") and body and body != content.get("filename") else ""
        what = {"m.image": "image", "m.file": "file", "m.video": "video",
                "m.audio": ("voice message" if "org.matrix.msc3245.voice" in content else "audio")}[kind]
        return f"[{what}: {name}]" + (f" {caption}" if caption else "")
    if kind == "m.location":
        return f"[location: {content.get('geo_uri', body)}]"
    if (content.get("m.relates_to") or {}).get("m.in_reply_to"):
        body = strip_reply_fallback(body)
    return body


def record_of(event):
    content = event.get("content") or {}
    relates = content.get("m.relates_to") or {}
    record = {
        "id": event.get("event_id"),
        "sender": event.get("sender", ""),
        "ts": event.get("origin_server_ts", 0) / 1000,
        "text": text_of(event),
        "msgtype": content.get("msgtype", "") if event.get("type") != "m.sticker" else "m.sticker",
        "file": file_of(content) if event.get("type") in ("m.room.message", "m.sticker") else None,
        "reply_to": (relates.get("m.in_reply_to") or {}).get("event_id"),
        "thread": relates.get("event_id") if relates.get("rel_type") == "m.thread" else None,
    }
    if MUSIC_KEY in content:
        record["data"] = content[MUSIC_KEY]
    return record


class Room:
    def __init__(self, room_id):
        self.id = room_id
        self.name = ""
        self.alias = ""
        self.topic = ""
        self.heroes = []
        self.joined = 0
        self.members = {}          # user id -> display name (those seen joined)
        self.senders = set()       # everyone seen posting or holding state
        self.messages = collections.deque(maxlen=HELD)
        self.notifications = 0
        self.highlights = 0
        self.receipt = None        # event id the user last read
        self.direct = False

    def label(self, me):
        if self.name:
            return self.name
        if self.alias:
            return self.alias
        others = [h for h in self.heroes if h != me] or [u for u in self.members if u != me]
        names = [self.members.get(u) or localpart(u) for u in others[:3]]
        return ", ".join(names) if names else "(empty room)"

    def last_ts(self):
        return self.messages[-1]["ts"] if self.messages else 0

    def held(self, event_id):
        return next((m for m in self.messages if m["id"] == event_id), None)


class Chat:
    """The account, its rooms, and the sync that keeps them current."""

    def __init__(self, config, context):
        self.config = config
        self.context = context
        self.homeserver = config["homeserver"].rstrip("/")
        self.me = f"@{config['user']}:{config['serverName']}"
        self.token = None
        self.rooms = {}
        self.direct = set()
        self.kinds = {kind: re.compile(pattern) for kind, pattern in config.get("kinds", {}).items()}
        self.feed_kinds = set(config.get("feedKinds") or []) | {"bots"}
        self.own_bots = set(config.get("ownBots") or [])
        self.auto_join = set(config.get("autoJoin") or [])
        self.joining = set()
        self.sms_lock = asyncio.Lock()
        self.refs = collections.OrderedDict()   # short ref -> (room id, event id)
        self.ready = asyncio.Event()
        self.problem = "still connecting to Matrix"
        self.zone = zone_of(context.timezone)
        self._txn = int(time.time() * 1000)
        self.state_file = os.path.join(context.state_dir, "matrix-session.json")

    # -- requests ------------------------------------------------------------

    async def request(self, method, path, body=None, params=None, timeout=60, auth=True, version="v3"):
        url = f"{self.homeserver}/_matrix/client/{version}/{path}"
        headers = {"Authorization": f"Bearer {self.token}"} if auth else {}
        async with self.context.session.request(
            method, url, json=body, params=params, headers=headers,
            timeout=aiohttp.ClientTimeout(total=timeout),
        ) as response:
            data = await response.json(content_type=None)
            if response.status != 200:
                data = data if isinstance(data, dict) else {}
                error = RuntimeError(f"{method} {path.split('?')[0]}: {data.get('errcode')} {data.get('error')}")
                error.errcode = data.get("errcode")
                error.retry_ms = data.get("retry_after_ms")
                raise error
            return data

    async def login(self):
        try:
            with open(self.state_file, encoding="utf-8") as handle:
                self.token = json.load(handle).get("token")
        except (OSError, ValueError):
            self.token = None
        if self.token:
            try:
                who = await self.request("GET", "account/whoami", timeout=20)
                if who.get("user_id") == self.me:
                    return
            except RuntimeError as error:
                if getattr(error, "errcode", None) != "M_UNKNOWN_TOKEN":
                    raise
        data = await self.request("POST", "login", auth=False, body={
            "type": "m.login.password",
            "identifier": {"type": "m.id.user", "user": self.config["user"]},
            "password": self.config["password"],
            # One fixed device: a token lost with the state folder is a new
            # login, not a new entry in the account's device list each time.
            "device_id": self.config.get("deviceId", "MATRIXAGENTTOOLS"),
            "initial_device_display_name": "matrix agent tools",
        })
        self.token = data["access_token"]
        with open(self.state_file + ".tmp", "w", encoding="utf-8") as handle:
            json.dump({"token": self.token}, handle)
        os.chmod(self.state_file + ".tmp", 0o600)
        os.replace(self.state_file + ".tmp", self.state_file)

    # -- following the account -----------------------------------------------

    async def run(self):
        since = None
        delay = 5
        while True:
            try:
                if self.token is None or since is None:
                    await self.login()
                params = {"filter": json.dumps(SYNC_FILTER), "timeout": "30000"}
                if since:
                    params["since"] = since
                else:
                    params["full_state"] = "true"
                data = await self.request("GET", "sync", params=params, timeout=120)
                self.absorb(data)
                since = data.get("next_batch", since)
                await self.accept_invites(data)
                if not self.ready.is_set():
                    log.info("matrix: %d rooms loaded as %s", len(self.rooms), self.me)
                    self.ready.set()
                self.problem = ""
                delay = 5
            except asyncio.CancelledError:
                raise
            except Exception as error:  # noqa: BLE001 -- reported and retried
                self.problem = f"cannot reach Matrix: {error}"
                log.warning("matrix sync: %s", error)
                if getattr(error, "errcode", None) == "M_UNKNOWN_TOKEN":
                    self.token, since = None, None
                retry = getattr(error, "retry_ms", None)
                await asyncio.sleep((retry or 0) / 1000 + delay)
                delay = min(delay * 2, 120)

    async def accept_invites(self, data):
        """Join the rooms this server's own bots invite the user to."""
        for room_id, invited in ((data.get("rooms") or {}).get("invite") or {}).items():
            if room_id in self.joining:
                continue
            events = (invited.get("invite_state") or {}).get("events") or []
            inviter = next((e.get("sender") for e in events if e.get("type") == "m.room.member"
                            and e.get("state_key") == self.me), None)
            if inviter not in self.auto_join:
                continue
            self.joining.add(room_id)
            try:
                await self.request("POST", f"join/{urllib.parse.quote(room_id)}", body={}, timeout=30)
                log.info("joined %s, to which %s invited the user", room_id, inviter)
            except Exception as error:  # noqa: BLE001 -- tried again after a restart
                log.warning("could not join %s: %s", room_id, error)

    def remember(self, room_id, record):
        if not record.get("id"):
            return
        self.refs[short_ref(record["id"])] = (room_id, record["id"])
        while len(self.refs) > 30000:
            self.refs.popitem(last=False)

    def absorb(self, data):
        for event in (data.get("account_data") or {}).get("events", []):
            if event.get("type") == "m.direct":
                self.direct = {r for rooms in (event.get("content") or {}).values() for r in rooms}
        rooms = data.get("rooms") or {}
        for room_id in (rooms.get("leave") or {}):
            self.rooms.pop(room_id, None)
        for room_id, update in (rooms.get("join") or {}).items():
            room = self.rooms.get(room_id) or Room(room_id)
            self.rooms[room_id] = room
            summary = update.get("summary") or {}
            if "m.heroes" in summary:
                room.heroes = summary["m.heroes"] or []
            if "m.joined_member_count" in summary:
                room.joined = summary["m.joined_member_count"]
            for event in (update.get("state") or {}).get("events", []):
                self.state_event(room, event)
            timeline = update.get("timeline") or {}
            if timeline.get("limited"):
                room.messages.clear()
            for event in timeline.get("events", []):
                if "state_key" in event:
                    self.state_event(room, event)
                    continue
                self.timeline_event(room, event)
            counts = update.get("unread_notifications") or {}
            room.notifications = counts.get("notification_count", room.notifications)
            room.highlights = counts.get("highlight_count", room.highlights)
            for event in (update.get("ephemeral") or {}).get("events", []):
                if event.get("type") != "m.receipt":
                    continue
                for event_id, receipts in (event.get("content") or {}).items():
                    for kind in ("m.read", "m.read.private"):
                        if self.me in (receipts.get(kind) or {}):
                            room.receipt = event_id
            room.direct = room_id in self.direct

    def timeline_event(self, room, event):
        kind = event.get("type")
        content = event.get("content") or {}
        if kind == "m.room.redaction":
            gone = room.held(event.get("redacts") or content.get("redacts"))
            if gone:
                gone.update(text="[deleted]", file=None, redacted=True)
            return
        relates = content.get("m.relates_to") or {}
        if relates.get("rel_type") == "m.replace":
            # An edit changes the message it names; it is not a new one.
            original = room.held(relates.get("event_id"))
            if original:
                new = dict(content.get("m.new_content") or {})
                original["text"] = text_of({"type": "m.room.message", "content": new}) or original["text"]
                original["edited"] = True
            return
        room.senders.add(event.get("sender", ""))
        record = record_of(event)
        room.messages.append(record)
        self.remember(room.id, record)

    def state_event(self, room, event):
        kind = event.get("type")
        content = event.get("content") or {}
        if kind == "m.room.name":
            room.name = content.get("name") or ""
        elif kind == "m.room.canonical_alias":
            room.alias = content.get("alias") or ""
        elif kind == "m.room.topic":
            room.topic = content.get("topic") or ""
        elif kind == "m.room.member":
            user = event.get("state_key", "")
            room.senders.add(user)
            if content.get("membership") == "join":
                room.members[user] = content.get("displayname") or localpart(user)
            else:
                room.members.pop(user, None)

    # -- what the tools ask --------------------------------------------------

    async def wait(self):
        try:
            await asyncio.wait_for(self.ready.wait(), 45)
        except asyncio.TimeoutError:
            raise ToolError(f"the chat list is not loaded yet ({self.problem}); try again in a minute")

    def kind_of(self, room):
        for kind, pattern in self.kinds.items():
            if any(pattern.search(user) for user in room.senders | set(room.heroes)):
                return kind
        others = {u for u in set(room.members) | room.senders if u and u != self.me}
        if others and others <= self.own_bots:
            return "bots"
        return "dm" if room.direct else "matrix"

    def in_kind(self, room, kind):
        if kind in (None, "", "all", "any"):
            return True
        room_kind = self.kind_of(room)
        if kind == "people":
            return room_kind not in self.feed_kinds
        if kind == "feeds":
            return room_kind in self.feed_kinds
        return room_kind == kind

    def name_of(self, room, user):
        if user == self.me:
            return "you"
        return room.members.get(user) or localpart(user)

    def counts(self, message):
        """Whether a message from someone else is one the user has to read."""
        sender = message["sender"]
        if sender == self.me or sender in self.own_bots or message.get("redacted"):
            return False
        # A bridge's own bot posting a notice ("connected", "backfill done")
        # is the bridge talking, not a person.
        return not (message["msgtype"] == "m.notice" and localpart(sender).endswith("bot"))

    def unread(self, room):
        """Messages from others after the user's read receipt."""
        ids = [m["id"] for m in room.messages]
        if room.receipt in ids:
            position = ids.index(room.receipt)
            return [m for m in list(room.messages)[position + 1:] if self.counts(m)]
        if room.notifications:
            others = [m for m in room.messages if self.counts(m)]
            return others[-room.notifications:]
        return []

    def match(self, query, kind=None):
        """Rooms that answer to `query`, best first."""
        if (query or "").strip().startswith("!"):
            room = self.rooms.get(query.strip())
            return [(100, room)] if room and self.in_kind(room, kind) else []
        wanted = (query or "").strip().lower()
        number_wanted = digits(wanted)
        scored = []
        for room in self.rooms.values():
            if not self.in_kind(room, kind):
                continue
            if not wanted:
                scored.append((0, room))
                continue
            label = room.label(self.me).lower()
            members = " ".join((room.members.get(u) or "") + " " + u for u in room.senders).lower()
            if wanted == room.alias.lower():
                score = 100
            elif wanted == label:
                score = 90
            elif label.startswith(wanted):
                score = 70
            elif wanted in label:
                score = 60
            elif len(number_wanted) >= 7 and any(
                    digits(u).endswith(number_wanted[-10:]) for u in room.senders if digits(u)):
                score = 55
            elif wanted in room.topic.lower():
                score = 40
            elif wanted in members:
                score = 30
            elif wanted.replace(" ", "") in label.replace(" ", ""):
                score = 20
            else:
                continue
            scored.append((score, room))
        scored.sort(key=lambda pair: (-pair[0], -pair[1].last_ts()))
        return scored

    def describe(self, room, with_preview=True):
        kind = self.kind_of(room)
        count = len(self.unread(room))
        line = f"{room.label(self.me)} [{kind}]"
        if count:
            line += f" — {count} unread"
        if with_preview and room.messages:
            last = room.messages[-1]
            line += (f" — {local_time(last['ts'], self.zone)} {self.name_of(room, last['sender'])}: "
                     f"{' '.join(last['text'].split())[:90]}")
        return line

    def format_message(self, room, message, limit=600):
        if self.kind_of(room) == "mail":
            # A mail keeps its lines (From, Subject, the body), each indented
            # under the first so the list stays readable.
            lines = [line.strip() for line in message["text"].strip().splitlines() if line.strip()]
            text = "\n      ".join(lines)
        else:
            text = " ".join(message["text"].split())
        if len(text) > limit:
            text = text[:limit].rstrip() + " … (cut: read it whole with message=)"
        reply = "↩ " if message.get("reply_to") else ""
        edited = " (edited)" if message.get("edited") else ""
        return (f"{local_time(message['ts'], self.zone)} {self.name_of(room, message['sender'])}: "
                f"{reply}{text}{edited}  [m:{short_ref(message['id'])}]")

    async def history(self, room, limit, before=None):
        """The last `limit` messages, asking Synapse when fewer are held."""
        if len(room.messages) >= limit and before is None:
            return list(room.messages)[-limit:]
        try:
            data = await self.request("GET", f"rooms/{urllib.parse.quote(room.id)}/messages", params={
                "dir": "b", "limit": str(min(limit * 2, 400)),
                "filter": json.dumps({"types": ["m.room.message", "m.room.encrypted", "m.sticker"],
                                      "lazy_load_members": True}),
            }, timeout=40)
        except Exception as error:  # noqa: BLE001 -- what is held is still an answer
            log.warning("history of %s: %s", room.id, error)
            return list(room.messages)[-limit:]
        for event in data.get("state") or []:
            self.state_event(room, event)
        edits, found = {}, []
        for event in data.get("chunk", []):
            relates = (event.get("content") or {}).get("m.relates_to") or {}
            if relates.get("rel_type") == "m.replace":
                # Newest first: the first edit seen of a message is its last.
                edits.setdefault(relates.get("event_id"), event)
                continue
            record = record_of(event)
            if record["id"] in edits:
                new = (edits[record["id"]].get("content") or {}).get("m.new_content") or {}
                record["text"] = text_of({"type": "m.room.message", "content": new}) or record["text"]
                record["edited"] = True
            found.append(record)
            self.remember(room.id, record)
        found.reverse()
        if before is not None:
            found = [m for m in found if m["ts"] < before]
        return found[-limit:]

    async def event(self, room, event_id):
        held = room.held(event_id)
        if held:
            return held
        data = await self.request("GET", f"rooms/{urllib.parse.quote(room.id)}/event/"
                                  f"{urllib.parse.quote(event_id)}", timeout=30)
        record = record_of(data)
        self.remember(room.id, record)
        return record

    async def resolve(self, reference, room_hint=None):
        """(room, message) for an [m:…] id or a full event id."""
        text = str(reference or "").strip()
        found = REF.match(text)
        key = found.group(1).lower() if found else (text.lower() if re.fullmatch(r"[a-z2-7]{6}", text, re.I) else None)
        if key:
            if key not in self.refs:
                raise ToolError(f"no message m:{key} is known; list the room's messages again and use an id "
                                "from that answer")
            room_id, event_id = self.refs[key]
            room = self.rooms.get(room_id)
            if room is None:
                raise ToolError("that message is in a room the user has left")
            return room, await self.event(room, event_id)
        if text.startswith("$"):
            for room in self.rooms.values():
                held = room.held(text)
                if held:
                    return room, held
            if not room_hint:
                raise ToolError("with a full event id, also name the room it is in")
            room = pick(self, room_hint, None, "read")
            return room, await self.event(room, text)
        raise ToolError("message must be an id like m:abc123, as chat_messages shows it after a message")

    async def search(self, words, rooms=None, limit=20):
        body = {"search_categories": {"room_events": {
            "search_term": words,
            "keys": ["content.body"],
            "order_by": "recent",
            "filter": {"limit": limit, **({"rooms": rooms} if rooms else {})},
        }}}
        data = await self.request("POST", "search", body=body, timeout=60)
        results = ((data.get("search_categories") or {}).get("room_events") or {})
        found = []
        for hit in results.get("results") or []:
            event = hit.get("result") or {}
            room = self.rooms.get(event.get("room_id"))
            if room is None:
                continue
            record = record_of(event)
            self.remember(room.id, record)
            found.append((room, record))
        return found, results.get("count", len(found))

    async def send_content(self, room, content):
        if assistant_request.get():
            # A message sent as the owner to the assistant's own room
            # must never be treated as a fresh instruction from the owner.
            content = dict(content, **{"org.matrix.agent.outgoing": True})
        self._txn += 1
        data = await self.request(
            "PUT", f"rooms/{urllib.parse.quote(room.id)}/send/m.room.message/agent{self._txn}",
            body=content, timeout=30)
        return data.get("event_id")

    async def send(self, room, text, msgtype="m.text", relates=None):
        content = {"msgtype": msgtype, "body": text}
        if relates:
            content["m.relates_to"] = relates
        return await self.send_content(room, content)

    async def sms_room(self, number):
        """Use the local SMS bridge's number identity and wait for its ready notice."""
        prefix = self.config.get("smsPrefix")
        if not prefix:
            raise ToolError("This server has no SMS bridge for new numbers.")
        number = re.sub(r"[ ()-]", "", number)
        if not re.fullmatch(r"\+?[0-9]{3,15}", number):
            raise ChoiceRequired("Which single phone number should receive the text?")
        digits_only = number.lstrip("+")
        # The bridge adds '+' for long international numbers. Do not silently
        # change a short international number into a local one.
        international = len(digits_only) > 10 and not digits_only.startswith("0")
        if number.startswith("+") and not international:
            raise ChoiceRequired("The SMS bridge cannot verify this international number. Which SMS room?")
        address = ("+" if international else "") + digits_only
        ghost = f"@{prefix}{digits_only}:{self.config['serverName']}"
        async with self.sms_lock:
            existing = [room for room in self.rooms.values()
                        if ghost in room.members or ghost in room.heroes
                        or any(m["sender"] == ghost for m in room.messages)]
            if len(existing) == 1 and self.kind_of(existing[0]) == "sms":
                return existing[0]
            # The bridge groups some national/international forms by their
            # last ten digits. Never send to an approximate match.
            candidates = existing or [room for _, room in self.match(number, "sms")]
            if candidates:
                raise ChoiceRequired("Which SMS room should receive this text? Check the full number.\n"
                                     + "\n".join(f"{r.label(self.me)}  id={r.id}" for r in candidates[:10]))
            created = await self.request("POST", "createRoom", body={
                "name": f"SMS: {address}", "preset": "private_chat", "invite": [ghost],
            }, timeout=20)
            for _ in range(30):
                room = self.rooms.get(created["room_id"])
                if room:
                    for message in room.messages:
                        if message["sender"] != ghost or message["msgtype"] != "m.notice":
                            continue
                        if message["text"].startswith(f"Texts to {address} go out from your phone"):
                            return room
                        raise ChoiceRequired("The SMS bridge did not confirm a new chat. Which existing SMS room?")
                await asyncio.sleep(0.5)
        raise ChoiceRequired("The SMS bridge did not confirm the new room. No text sent. Check the room first.")

    async def mark_read(self, room):
        if not room.messages:
            return False
        last = room.messages[-1]["id"]
        await self.request("POST", f"rooms/{urllib.parse.quote(room.id)}/read_markers",
                           body={"m.fully_read": last, "m.read": last}, timeout=30)
        room.receipt, room.notifications, room.highlights = last, 0, 0
        return True

    async def download(self, url):
        """(bytes, content type) of an mxc:// file."""
        if not str(url).startswith("mxc://") or "/" not in url[6:]:
            raise ToolError(f"not a Matrix file address: {url}")
        server, media = url[6:].split("/", 1)
        headers = {"Authorization": f"Bearer {self.token}"}
        last = None
        # Authenticated media first; the old address for a server without it.
        for path in (f"_matrix/client/v1/media/download/{server}/{media}",
                     f"_matrix/media/v3/download/{server}/{media}"):
            async with self.context.session.get(
                f"{self.homeserver}/{path}", headers=headers, params={"allow_redirect": "true"},
                timeout=aiohttp.ClientTimeout(total=240),
            ) as response:
                if response.status in (400, 404) and "/v1/" in path:
                    last = response.status
                    continue
                if response.status != 200:
                    raise ToolError(f"the homeserver would not give the file ({response.status})")
                if int(response.headers.get("Content-Length") or 0) > MAX_FILE:
                    raise ToolError("the file is larger than 40 MB")
                data = bytearray()
                async for chunk in response.content.iter_chunked(1 << 16):
                    data += chunk
                    if len(data) > MAX_FILE:
                        raise ToolError("the file is larger than 40 MB")
                return bytes(data), response.headers.get("Content-Type", "")
        raise ToolError(f"the homeserver does not have that file ({last})")

    async def upload(self, data, mime, name):
        async with self.context.session.post(
            f"{self.homeserver}/_matrix/media/v3/upload",
            params={"filename": name}, data=data,
            headers={"Authorization": f"Bearer {self.token}", "Content-Type": mime or "application/octet-stream"},
            timeout=aiohttp.ClientTimeout(total=240),
        ) as response:
            body = await response.json(content_type=None)
            if response.status != 200:
                raise ToolError(f"the homeserver refused the upload: {(body or {}).get('error')}")
            return body["content_uri"]

    async def answer_to(self, room, request_id, sent_at, sender_pattern, timeout, *, notice_only=False):
        """The first message from a bot (sender_pattern) after sent_at that
        replies to request_id, or else just comes after it; None on timeout."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            await asyncio.sleep(1)
            fallback = None
            for message in reversed(room.messages):
                if message["ts"] < sent_at - 2:
                    break
                if not sender_pattern.search(message["sender"]):
                    continue
                if notice_only and (message["msgtype"] != "m.notice" or message["ts"] < sent_at):
                    continue
                if message.get("reply_to") == request_id:
                    return message
                fallback = fallback or message
            if fallback and request_id is None:
                return fallback
        return None


def pick(chat, query, kind, purpose):
    """Exactly one room for `query`, or an error listing the candidates."""
    matches = chat.match(query, kind)
    if not matches:
        hint = f" among {kind} rooms" if kind and kind not in ("all", "any") else ""
        if purpose == "send":
            raise ChoiceRequired(f"No room matches {query!r}{hint}. Which chat should receive it?")
        raise ToolError(f"no room matches {query!r}{hint}; chat_rooms lists them")
    best_score = matches[0][0]
    best = [room for score, room in matches if score == best_score or best_score < 90]
    if len(best) > 1:
        raise ChoiceRequired("Several rooms match. Ask which room to use.\n"
                        + "\n".join(f"{chat.describe(room, with_preview=False)}  id={room.id}"
                                    for room in best[:10]))
    return best[0]


def time_of(text, zone, end=False):
    """'3h', '2d' (that long ago) or a date / 'yesterday' -> epoch seconds."""
    if text in (None, ""):
        return None
    try:
        return time.time() - seconds_of(text)
    except ToolError:
        return parse_when(text, zone, end_of_day=end).timestamp()


def register(registry, config, context):
    chat = Chat(config, context)
    context.background(chat.run)
    context.shared["chat"] = chat
    bridge_kinds = sorted(chat.kinds)
    kinds = ["people", "all", "feeds"] + bridge_kinds + ["dm", "matrix", "bots"]
    feeds = ", ".join(sorted(chat.feed_kinds))
    kind_help = (f"people (default: chats with persons, mail, SMS), all, feeds ({feeds}), "
                 f"or one bridge: {', '.join(bridge_kinds + ['dm', 'matrix'])}")

    # ------------------------------------------------------------ rooms
    @registry.tool(
        "chat_rooms",
        "List the user's chats -- WhatsApp, Signal, Discord, SMS, LinkedIn, email mailboxes, "
        "GitHub, … every one is a Matrix room -- with unread counts and the "
        "last message, newest first. Filter by a name or phone number (search), by "
        "kind, or to unread ones only. To read messages use chat_messages.",
        {
            "search": {"type": "string", "description": "Part of a room or person name, or a phone number"},
            "kind": {"type": "string", "enum": kinds, "description": "Default all. " + kind_help},
            "unread_only": {"type": "boolean"},
            "limit": {"type": "integer", "description": "How many rooms (default 30)"},
            "offset": {"type": "integer", "description": "How many rooms to skip for the next page"},
        }, [], timeout=60)
    async def chat_rooms(arguments):
        await chat.wait()
        kind = choice(arguments, "kind", kinds + ["any"], "all")
        rooms = [room for _, room in chat.match(arguments.get("search") or "", kind)]
        if flag(arguments, "unread_only"):
            rooms = [room for room in rooms if chat.unread(room)]
        rooms.sort(key=lambda room: -room.last_ts())
        limit = number(arguments, "limit", 30, 1, 300)
        offset = number(arguments, "offset", 0, 0, 10**8)
        end = offset + limit
        rows = [f"{chat.describe(room)}  id={room.id}" for room in rooms[offset:end]]
        more = f"\n… {len(rooms) - end} more rooms, continue with offset={end}" if len(rooms) > end else ""
        people = [room for room in rooms if chat.in_kind(room, "people")]
        total = sum(len(chat.unread(room)) for room in people)
        head = (f"{len(rooms)} rooms ({len(people)} with people, {total} unread messages there)"
                + (f", kind {kind}" if kind not in ("all", "any") else ""))
        return head + ":\n" + ("\n".join(rows) or "none") + more

    # ---------------------------------------------------------- messages
    @registry.tool(
        "chat_messages",
        "Read the user's messages (WhatsApp, Signal, Discord, SMS, email, … all Matrix "
        "rooms). Without room: everything unread from people, grouped by room (kind=sms: "
        "unread texts, kind=mail: unread emails, kind=all: feeds too). With room (a name, "
        "person or number): its latest messages, unread ones marked. message=<m:id>: one "
        "message whole -- a long email, its attachment, what it replies to. search=words: "
        "messages anywhere (or in room / kind) containing them, newest first. Every message "
        "ends with its id [m:abc123], used to read it whole, reply to it (chat_send, "
        "email_send), or read and save its file (chat_file). Reading marks nothing as read.",
        {
            "room": {"type": "string", "description": "Room or person name, or a phone number; empty for unread everywhere"},
            "message": {"type": "string", "description": "An id like m:abc123, to read that one message whole"},
            "search": {"type": "string", "description": "Words to find in messages"},
            "kind": {"type": "string", "enum": kinds, "description": kind_help},
            "sender": {"type": "string", "description": "Only messages from this person (name or part of it)"},
            "since": {"type": "string", "description": "Only newer than this: 3h, 2d, a date, yesterday"},
            "until": {"type": "string", "description": "Only older than this: a date or 3h, 2d"},
            "limit": {"type": "integer", "description": "How many messages (default 20)"},
        }, [], timeout=90)
    async def chat_messages(arguments):
        await chat.wait()
        limit = number(arguments, "limit", 20, 1, 200)
        since = time_of(arguments.get("since"), chat.zone) or 0
        until = time_of(arguments.get("until"), chat.zone, end=True)
        sender = str(arguments.get("sender") or "").strip().lower()

        def wanted(room, message):
            if message["ts"] < since or (until is not None and message["ts"] > until):
                return False
            if sender:
                return sender in chat.name_of(room, message["sender"]).lower() or sender in message["sender"].lower()
            return True

        if (arguments.get("message") or "").strip():
            room, message = await chat.resolve(arguments["message"], arguments.get("room"))
            lines = [f"In {chat.describe(room, with_preview=False)}:",
                     f"{local_time(message['ts'], chat.zone)} from {chat.name_of(room, message['sender'])}"
                     f" ({message['sender']})  [m:{short_ref(message['id'])}]"]
            if message.get("reply_to"):
                try:
                    quoted = await chat.event(room, message["reply_to"])
                    lines.append(f"In reply to {chat.name_of(room, quoted['sender'])}: "
                                 f"{clip(' '.join(quoted['text'].split()), 300)}  [m:{short_ref(quoted['id'])}]")
                except Exception:  # noqa: BLE001 -- the message itself still answers
                    pass
            if message.get("file"):
                file = message["file"]
                lines.append(f"Attached: {file['name']} ({file['mime'] or 'unknown type'}, "
                             f"{file['size'] or '?'} bytes) -- chat_file op=read reads it, op=save keeps it")
            lines.append("")
            lines.append(message["text"])
            return clip("\n".join(lines), 30000)

        kind = choice(arguments, "kind", kinds + ["any"],
                      "all" if (arguments.get("room") or arguments.get("search")) else "people")

        if (arguments.get("search") or "").strip():
            words = arguments["search"].strip()
            rooms = None
            if (arguments.get("room") or "").strip():
                rooms = [pick(chat, arguments["room"], kind, "read").id]
            elif kind not in ("all", "any"):
                rooms = [room.id for room in chat.rooms.values() if chat.in_kind(room, kind)]
            found, count = await chat.search(words, rooms, limit=min(limit * 2, 100))
            found = [(room, message) for room, message in found if wanted(room, message)][:limit]
            if not found:
                return f"No message contains {words!r}" + (" there." if rooms else ".")
            lines = [f"{count} messages contain {words!r}; the newest {len(found)}:"]
            for room, message in found:
                lines.append(f"[{room.label(chat.me)}] " + chat.format_message(room, message, 400))
            return clip("\n".join(lines), 12000)

        if (arguments.get("room") or "").strip():
            room = pick(chat, arguments["room"], kind, "read")
            want = limit if not (since or sender or until) else max(limit * 4, 80)
            messages = [m for m in await chat.history(room, want) if wanted(room, m)][-limit:]
            unread_ids = {m["id"] for m in chat.unread(room)}
            lines, marked = [], False
            for message in messages:
                if message["id"] in unread_ids and not marked:
                    lines.append("— unread from here —")
                    marked = True
                lines.append(chat.format_message(room, message))
            head = f"{chat.describe(room, with_preview=False)}  id={room.id}"
            return clip(head + ":\n" + ("\n".join(lines) or "no messages"), 14000)

        groups, shown = [], 0
        rooms = [room for _, room in chat.match("", kind)]
        rooms.sort(key=lambda room: -room.last_ts())
        for room in rooms:
            unread = [m for m in chat.unread(room) if wanted(room, m)]
            if not unread or shown >= limit:
                continue
            take = unread[-(limit - shown):]
            shown += len(take)
            groups.append(f"{room.label(chat.me)} [{chat.kind_of(room)}], {len(unread)} unread:\n"
                          + "\n".join("  " + chat.format_message(room, m, 400) for m in take))
        if not groups:
            where = {"people": "", "all": " anywhere"}.get(kind, f" in {kind} rooms")
            return f"No unread messages{where}."
        return clip("\n".join(groups), 14000)

    # ------------------------------------------------------------- send
    async def attachment(arguments):
        """Content for a file to send: one from a chat message (file=m:id),
        or one from the user's Nextcloud (cloud_file=path)."""
        if arguments.get("file"):
            _, message = await chat.resolve(arguments["file"])
            file = message.get("file")
            if not file:
                raise ToolError("that message carries no file")
            if file["encrypted"]:
                raise ToolError("that file is encrypted and cannot be sent on")
            msgtype = message["msgtype"] if message["msgtype"] in FILE_TYPES else "m.file"
            return {"msgtype": msgtype, "body": file["name"], "url": file["url"], "info": file["info"]}
        cloud = context.shared.get("nextcloud")
        if cloud is None:
            raise ToolError("Nextcloud is not connected to the chat tools here")
        path = str(arguments["cloud_file"]).strip().strip("/")
        data = await cloud.read_bytes(path)
        name = path.rsplit("/", 1)[-1]
        kind = sniff(data, name)
        mime = mimetypes.guess_type(name)[0] or {
            "image": "image/jpeg", "audio": "audio/mpeg", "video": "video/mp4",
            "pdf": "application/pdf"}.get(kind, "application/octet-stream")
        url = await chat.upload(data, mime, name)
        msgtype = {"image": "m.image", "audio": "m.audio", "video": "m.video"}.get(kind, "m.file")
        return {"msgtype": msgtype, "body": name, "url": url, "info": {"mimetype": mime, "size": len(data)}}

    @registry.tool(
        "chat_send",
        "Send a message as the user into one chat: a person's WhatsApp/Signal/Discord chat, "
        "an SMS thread (kind=sms and a full number can start a new one), or any room. reply_to=<m:id> answers "
        "that message. file=<m:id> sends the file of that message (a photo, a PDF) along; "
        "cloud_file=<Nextcloud path> sends a file from the user's Nextcloud. Emails go with "
        "email_send. Only when the user asked to send it, with the text they want.",
        {
            "to": {"type": "string", "description": "Room or person name, or a phone number, as chat_rooms shows"},
            "text": {"type": "string", "description": "The message"},
            "kind": {"type": "string", "enum": kinds,
                     "description": "Which bridge, when the person has several chats (e.g. sms, whatsapp)"},
            "reply_to": {"type": "string", "description": "An m:id to reply to (its room is used when to is empty)"},
            "file": {"type": "string", "description": "An m:id of a message whose file to send"},
            "cloud_file": {"type": "string", "description": "A Nextcloud path, e.g. Documents/cv.pdf, to send"},
        }, [], timeout=120, read_only=False, destructive=True)
    async def chat_send(arguments):
        await chat.wait()
        kind = choice(arguments, "kind", kinds + ["any"], "all")
        text = str(arguments.get("text") or "").strip()
        if not text and not arguments.get("file") and not arguments.get("cloud_file"):
            raise ToolError("text is required (or a file to send)")
        relates, room = None, None
        if arguments.get("reply_to"):
            room, target = await chat.resolve(arguments["reply_to"])
            relates = {"m.in_reply_to": {"event_id": target["id"]}}
            if target.get("thread"):
                relates.update({"rel_type": "m.thread", "event_id": target["thread"], "is_falling_back": False})
        dest = (arguments.get("to") or "").strip()
        file_sent = arguments.get("file") or arguments.get("cloud_file")
        if dest:
            if kind == "sms" and re.fullmatch(r"[+0-9 ()-]+", dest) and config.get("smsPrefix"):
                if room or file_sent:
                    raise ToolError("Send only text to a number. For a reply use reply_to alone.")
                named = await chat.sms_room(dest)
            else:
                named = pick(chat, dest, kind, "send")
            if room is not None and named.id != room.id:
                raise ToolError("reply_to is a message in another room than to")
            room = named
        if room is None:
            raise ToolError("to is required: the room or person to send to")
        if chat.kind_of(room) == "mail":
            raise ToolError("that is a mailbox; send or answer emails with email_send")
        if chat.kind_of(room) == "sms" and file_sent:
            raise ToolError("SMS supports text only.")
        sent = []
        if file_sent:
            content = await attachment(arguments)
            if relates and not text:
                content["m.relates_to"] = relates
            await chat.send_content(room, content)
            sent.append(f"the file {content['body']}")
        if text:
            await chat.send(room, text, relates=relates)
            sent.append(clip(text, 300))
        if chat.kind_of(room) == "sms":
            return f"Submitted to the SMS bridge in {room.label(chat.me)}. Delivery is unconfirmed."
        return f"Sent to {room.label(chat.me)} [{chat.kind_of(room)}]: " + " and ".join(sent)

    # -------------------------------------------------------- mark read
    @registry.tool(
        "chat_mark_read",
        "Mark messages as read, as the user's own clients would: one room, every room of a "
        "kind (e.g. sms, mail), or everything unread from people (everything=true). Only "
        "when the user asks for it.",
        {
            "room": {"type": "string"},
            "kind": {"type": "string", "enum": kinds},
            "everything": {"type": "boolean"},
        }, [], timeout=120, read_only=False)
    async def chat_mark_read(arguments):
        await chat.wait()
        if (arguments.get("room") or "").strip():
            rooms = [pick(chat, arguments["room"], choice(arguments, "kind", kinds + ["any"], "all"), "read")]
        elif arguments.get("kind") or flag(arguments, "everything"):
            kind = choice(arguments, "kind", kinds + ["any"], "people")
            rooms = [room for _, room in chat.match("", kind) if chat.unread(room)]
        else:
            raise ToolError("say which: room, kind, or everything=true")
        done = 0
        for room in rooms:
            if await chat.mark_read(room):
                done += 1
        names = ", ".join(room.label(chat.me) for room in rooms[:8]) + ("…" if len(rooms) > 8 else "")
        return f"Marked {done} room{'s' if done != 1 else ''} as read" + (f": {names}" if names else ".")

    # ------------------------------------------------------------ files
    @registry.tool(
        "chat_file",
        "Files in chats: photos, documents, voice messages, videos. op=read: what one says "
        "-- a document's text, a photo described with its text written out, a voice message "
        "transcribed (message=<m:id>; question=… asks something about it). op=save: put it in "
        "the user's Nextcloud (path: a folder, or a full path; default 'Chat files/'). "
        "op=list: the latest files in a room, or everywhere.",
        {
            "op": {"type": "string", "enum": ["read", "save", "list"]},
            "message": {"type": "string", "description": "The m:id of the message with the file"},
            "room": {"type": "string", "description": "For list; with a full $event id, its room"},
            "question": {"type": "string", "description": "For read: what to find out about it"},
            "path": {"type": "string", "description": "For save: Nextcloud folder or file path"},
            "limit": {"type": "integer"},
        }, ["op"], timeout=240, read_only=False)
    async def chat_file(arguments):
        await chat.wait()
        op = choice(arguments, "op", ["read", "save", "list"], "read")
        if op == "list":
            limit = number(arguments, "limit", 15, 1, 60)
            if (arguments.get("room") or "").strip():
                room = pick(chat, arguments["room"], "all", "read")
                pairs = [(room, m) for m in await chat.history(room, 120)]
            else:
                pairs = [(room, m) for room in chat.rooms.values() for m in room.messages]
            pairs = [(room, m) for room, m in pairs if m.get("file")]
            pairs.sort(key=lambda pair: -pair[1]["ts"])
            if not pairs:
                return "No files there among the recent messages."
            return "\n".join(f"[{room.label(chat.me)}] {chat.format_message(room, m, 200)}"
                             for room, m in pairs[:limit])
        room, message = await chat.resolve(need(arguments, "message", "the m:id of the message"),
                                           arguments.get("room"))
        file = message.get("file")
        if not file:
            raise ToolError("that message carries no file; its text is: " + clip(message["text"], 300))
        if file["encrypted"]:
            raise ToolError("that file is end-to-end encrypted and cannot be read here")
        data, mime = await chat.download(file["url"])
        mime = file["mime"] or mime
        if op == "read":
            return await context.reader().read(data, file["name"], mime,
                                               str(arguments.get("question") or "").strip())
        cloud = context.shared.get("nextcloud")
        if cloud is None:
            raise ToolError("Nextcloud is not connected to the chat tools here")
        path = str(arguments.get("path") or "Chat files/").strip().lstrip("/")
        stamp = datetime.datetime.fromtimestamp(message["ts"], chat.zone).strftime("%Y-%m-%d %H.%M")
        name = re.sub(r"[\\/:*?\"<>|]+", "_", file["name"]).strip() or "file"
        if path.endswith("/") or "." not in path.rsplit("/", 1)[-1]:
            path = f"{path.rstrip('/')}/{stamp} {name}".lstrip("/")
        saved = await cloud.write_bytes(path, data, mime)
        return f"Saved {file['name']} from {room.label(chat.me)} to Nextcloud: /{saved}"

    # ------------------------------------------------------------ email
    mail_kind = "mail" if "mail" in chat.kinds else None

    @registry.tool(
        "email_send",
        "Email, from one of the user's mailboxes (the mail rooms). A new email: to, subject, "
        "body (from= picks the mailbox when there are several). A reply: reply_to=<m:id> of "
        "the email being answered, and body; it goes into that email's thread, to its "
        "sender. Waits briefly for the mail bridge to confirm. Only when the user asked.",
        {
            "to": {"type": "string", "description": "Recipient address; several separated by commas"},
            "subject": {"type": "string"},
            "body": {"type": "string"},
            "from": {"type": "string", "description": "Which of the user's mailboxes to send from"},
            "reply_to": {"type": "string", "description": "The m:id of the email to answer"},
        }, ["body"], timeout=90, read_only=False, destructive=True)
    async def email_send(arguments, *, allowed_rooms=None):
        await chat.wait()
        if not mail_kind:
            raise ToolError("no mail bridge is set up")
        bridge = re.compile(config["kinds"][mail_kind])
        body = str(need(arguments, "body")).strip()
        sent_at = time.time()

        if (arguments.get("reply_to") or "").strip():
            # Postmoogle treats !pm anywhere in a reply as a room command.
            if "!pm" in body:
                raise ToolError("Remove !pm from the reply so Postmoogle treats it as email.")
            room, target = await chat.resolve(arguments["reply_to"])
            if chat.kind_of(room) != "mail" or (allowed_rooms is not None and room.id not in allowed_rooms):
                raise ToolError("reply_to must be an email, in a mailbox room; for chats use chat_send")
            root = target.get("thread") or target["id"]
            await chat.send(room, body, relates={
                "rel_type": "m.thread", "event_id": root, "is_falling_back": True,
                "m.in_reply_to": {"event_id": target["id"]},
            })
            # Postmoogle attaches its delivery notice to the thread root.
            said = await chat.answer_to(room, root, sent_at, bridge, 15, notice_only=True)
            what = f"Reply to the email from {chat.name_of(room, target['sender'])} in {room.label(chat.me)}"
            if said:
                return f"{what}: the mail bridge says: {clip(said['text'], 400)}"
            return f"{what} was handed to the mail bridge."

        recipients = [r.strip() for r in str(need(arguments, "to")).split(",") if r.strip()]
        bad = [r for r in recipients if not EMAIL.match(r)]
        if bad or not recipients:
            raise ToolError(f"not an email address: {', '.join(bad) or arguments.get('to')}")
        subject = " ".join(str(need(arguments, "subject")).split())
        boxes = [room for _, room in chat.match(arguments.get("from") or "", mail_kind)
                 if allowed_rooms is None or room.id in allowed_rooms]
        if not boxes:
            raise ChoiceRequired("Which mailbox? No mailbox matches " + repr(arguments.get("from") or ""))
        if len(boxes) > 1:
            raise ChoiceRequired("Which mailbox should it come from?\n" + "\n".join(
                f"{room.label(chat.me)} {room.topic}  id={room.id}" for room in boxes))
        room = boxes[0]
        # The recipient list must be a single space-delimited argument.
        request = await chat.send(room, f"!pm send {','.join(recipients)}\n{subject}\n{body}")
        # The bridge answers in the room (as a notice) once it has handed the
        # mail to the server, or says why it could not.
        said = await chat.answer_to(room, request, sent_at, bridge, 20, notice_only=True)
        if said:
            return (f"From {room.label(chat.me)} to {', '.join(recipients)}: the mail bridge says: "
                    f"{clip(said['text'], 400)}")
        return (f"Handed to the mail bridge in {room.label(chat.me)} for {', '.join(recipients)}; "
                "it has not confirmed yet. Check the mailbox room before resending.")

    if config.get("shellMail"):
        import shell_mail
        context.background(lambda: shell_mail.serve(chat, config["shellMail"], email_send))

    if config.get("musicBot"):
        import tools_music  # noqa: PLC0415 -- beside this file
        tools_music.register(registry, chat, config)
