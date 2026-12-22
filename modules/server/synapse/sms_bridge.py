#!/usr/bin/env python3
"""SMS bridge: the texts of every phone Nixup configures, as Matrix rooms.

How it works:
  1. An appservice. Each phone number is a Matrix user of its own
     (@sms_<number>), each conversation a room ("SMS: <number>") made for the
     phone's owner. Synapse hands it what is said in those rooms.
  2. The phones (modules/android/services/sms-bridge) call in over the
     tailnet with the phones' key: they hand over each new text, and ask for
     the texts to send (a long poll, so nothing has to reach the phone). Any
     phone with the key is taken, under its own name; none is listed here.
  3. A message the owner writes in a room becomes a job for the phone the
     conversation was last on (or another phone of theirs), which sends it and
     says how it went. What could not be sent is said in the room.
  4. Inviting @sms_<number> to a room starts a conversation with a number the
     phone has never had a text from.
  5. A conversation is its owner and the other person's number, compared the
     way Android does, not a phone's thread: the rooms of the KDE Connect
     bridge before this one are taken over, and a phone that is replaced keeps
     its rooms.

It runs on the host and listens on one port, for Synapse (/_matrix/app/...)
and for the phones (/phone/v1/...).
"""

import argparse
import asyncio
import hmac
import json
import logging
import os
import re
import time
import urllib.parse
import uuid

import aiohttp
from aiohttp import web

from matrix_client import Matrix

log = logging.getLogger("sms")

DEVICE_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")

# A phone that asked for texts this recently is there.
ONLINE_SECONDS = 150

# A text handed to a phone that never said how it went is offered again
# (an answer lost with a dropped connection). The phone remembers what it
# sent, so it does not send the same one twice.
RETAKE_SECONDS = 60

# Per phone: how many of its texts are remembered as already posted.
SEEN_LIMIT = 20000


# ------------------------------------------------------------------ numbers

def number_key(address):
    """A number as Android compares it, for filing conversations.

    The phone files "+90 555 123 45 67" and "0555 123 45 67" into one thread,
    because they reach the same line; their digits differ in front, so a room
    per exact number would split that conversation in two. Of a long number
    only the last ten digits count (the national number in most countries).
    Short codes and named senders ("BANK") are kept whole.
    """
    compact = re.sub(r"[^0-9A-Za-z]", "", address or "").upper()
    return compact[-10:] if re.fullmatch(r"[0-9]{11,}", compact) else compact


def localpart_for(prefix, address):
    """The ghost's name: the number's letters and digits, as they are written.

    Exactly the KDE Connect bridge's rule, capitals kept: its users
    (@sms_EDEVLET, @sms_TURKCELL) are the members of its rooms, and a ghost
    named any other way is a stranger there that may not post. Synapse lets an
    appservice register such names.
    """
    return prefix + re.sub(r"[^0-9A-Za-z]", "", address or "")


def address_for(localpart_rest):
    """A number back from a ghost's name, for one invited by hand."""
    if re.fullmatch(r"[0-9]{11,}", localpart_rest) and not localpart_rest.startswith("0"):
        return "+" + localpart_rest
    return localpart_rest


def conversation_key(owner, address):
    return f"{owner}|{number_key(address)}"


def room_name_for(address):
    # Prefixed, because a room list mixes these with every other room and a
    # bare number says nothing about where it came from.
    return f"SMS: {address}"


def strip_reply_fallback(body):
    """A reply's text without the "> " lines of the message it answers."""
    lines = body.split("\n")
    start = 0
    while start < len(lines) and lines[start].startswith(">"):
        start += 1
    if start and start < len(lines) and lines[start] == "":
        start += 1
    return "\n".join(lines[start:]) if start else body


# -------------------------------------------------------------------- state

class State:
    """Everything kept between starts, as one JSON file.

    rooms: conversation key -> {roomId, owner, address, device}
    seen:  phone -> ids of its texts already posted (each phone numbers its own)
    jobs:  texts written in Matrix, until their phone says how they went
    phones: phone -> when it was last in touch
    ghosts: users already registered with Synapse
    """

    def __init__(self, path, import_path, owner):
        self.path = path
        data = self._read(path)
        if data is None:
            data = {"rooms": self._import(import_path, owner)}
        self.rooms = data.get("rooms", {})
        self.seen = {d: list(ids) for d, ids in data.get("seen", {}).items()}
        self.jobs = data.get("jobs", {})
        self.phones = data.get("phones", {})
        self.ghosts = set(data.get("ghosts", []))
        self._seen_sets = {d: set(ids) for d, ids in self.seen.items()}
        self.by_room = {room["roomId"]: key for key, room in self.rooms.items()}
        self.save()

    @staticmethod
    def _read(path):
        try:
            with open(path) as fh:
                return json.load(fh)
        except (OSError, ValueError):
            return None

    @classmethod
    def _import(cls, path, owner):
        """The rooms of the KDE Connect bridge, so its conversations go on.

        Its first layout filed rooms by thread ({"threads": {id: {roomId,
        address}}}), its second by conversation ({"rooms": {key: {...}}}).
        Either way each becomes a room of `owner` for that number.
        """
        old = cls._read(path) if path else None
        if not old:
            return {}
        entries = list(old.get("threads", {}).values()) + list(old.get("rooms", {}).values())
        rooms = {}
        for entry in entries:
            address = entry.get("address")
            if not address or not entry.get("roomId"):
                continue
            key = conversation_key(entry.get("owner", owner), address)
            if key not in rooms:
                rooms[key] = {"roomId": entry["roomId"], "owner": entry.get("owner", owner),
                              "address": address, "device": None}
        log.info("took over %d rooms of the KDE Connect bridge from %s", len(rooms), path)
        return rooms

    def save(self):
        data = {
            "version": 3,
            "rooms": self.rooms,
            "seen": {d: ids[-SEEN_LIMIT:] for d, ids in self.seen.items()},
            "jobs": self.jobs,
            "phones": self.phones,
            "ghosts": sorted(self.ghosts),
        }
        # A temporary file renamed over the old one: a crash mid-write cannot
        # leave half a file that forgets every room.
        temporary = self.path + ".tmp"
        with open(temporary, "w") as fh:
            json.dump(data, fh)
        os.replace(temporary, self.path)

    def has_seen(self, phone, text_id):
        return text_id in self._seen_sets.get(phone, ())

    def mark_seen(self, phone, text_id):
        if not self.has_seen(phone, text_id):
            self.seen.setdefault(phone, []).append(text_id)
            self._seen_sets.setdefault(phone, set()).add(text_id)
            if len(self.seen[phone]) > SEEN_LIMIT * 2:
                self.seen[phone] = self.seen[phone][-SEEN_LIMIT:]
                self._seen_sets[phone] = set(self.seen[phone])

    def add_room(self, key, room):
        self.rooms[key] = room
        self.by_room[room["roomId"]] = key


# ------------------------------------------------------------------- matrix

class Puppet(Matrix):
    """The appservice acting as one of its users (?user_id=), as github does."""

    def __init__(self, bot, user_id):
        super().__init__(bot.session, bot.homeserver, user_id, bot.token)
        self.next_txn = bot.next_txn

    def _url(self, path, **params):
        return super()._url(path, user_id=self.user_id, **params)

    async def send(self, room_id, content, timestamp=None):
        params = {"ts": int(timestamp)} if timestamp else {}
        return await self._request(
            "PUT", f"rooms/{urllib.parse.quote(room_id)}/send/m.room.message/{self.next_txn()}",
            json_body=content, **params)

    async def set_name(self, room_id, name):
        return await self._request(
            "PUT", f"rooms/{urllib.parse.quote(room_id)}/state/m.room.name/", json_body={"name": name})

    async def invite(self, room_id, user_id):
        return await self._request(
            "POST", f"rooms/{urllib.parse.quote(room_id)}/invite", json_body={"user_id": user_id})

    async def leave(self, room_id):
        return await self._request("POST", f"rooms/{urllib.parse.quote(room_id)}/leave", json_body={})


# ------------------------------------------------------------------- bridge

class SmsBridge:
    def __init__(self, cfg, session):
        self.cfg = cfg
        self.prefix = cfg["userPrefix"]
        self.domain = cfg["domain"]
        self.bot = Matrix(session, cfg["homeserver"], f"@{cfg['botLocalpart']}:{self.domain}", cfg["asToken"])
        self.state = State(cfg["statePath"], cfg.get("importStatePath"), cfg["owner"])
        self.lock = asyncio.Lock()
        self.wakeups = {}
        self.transactions = []
        self.ghost_re = re.compile(rf"^@{re.escape(self.prefix)}([0-9A-Za-z]+):{re.escape(self.domain)}$")

    # ---------------------------------------------------------- who is who

    def owner_for(self, phone):
        return self.cfg.get("deviceOwners", {}).get(phone, self.cfg["owner"])

    def user_id_for(self, address):
        return f"@{localpart_for(self.prefix, address)}:{self.domain}"

    def is_ours(self, user_id):
        return user_id.startswith(f"@{self.prefix}")

    async def ghost(self, address):
        """The user that speaks for a number, registered on first use."""
        user_id = self.user_id_for(address)
        puppet = Puppet(self.bot, user_id)
        if user_id not in self.state.ghosts:
            try:
                await self.bot._request("POST", "register", json_body={
                    "type": "m.login.application_service",
                    "username": user_id[1:].split(":")[0],
                })
            except RuntimeError as error:
                if "M_USER_IN_USE" not in str(error):
                    raise
            try:
                await puppet._request("PUT", f"profile/{urllib.parse.quote(user_id)}/displayname",
                                      json_body={"displayname": address})
            except RuntimeError as error:
                log.warning("could not name %s: %s", user_id, error)
            self.state.ghosts.add(user_id)
            self.state.save()
        return puppet

    # --------------------------------------------------------------- rooms

    async def room_for(self, owner, address, phone):
        key = conversation_key(owner, address)
        room = self.state.rooms.get(key)
        if room:
            return key, room
        ghost = await self.ghost(address)
        invite = [owner] + [o for o in self.cfg.get("observers", []) if o != owner]
        created = await ghost._request("POST", "createRoom", json_body={
            "name": room_name_for(address),
            "topic": f"SMS with {address}",
            "preset": "private_chat",
            "invite": invite,
            # The owner may rename and arrange the room, not only the ghost
            # that made it.
            "power_level_content_override": {"users": {ghost.user_id: 100, owner: 100}},
        })
        room = {"roomId": created["room_id"], "owner": owner, "address": address, "device": phone}
        self.state.add_room(key, room)
        self.state.save()
        log.info("%s (%s): new room %s", room_name_for(address), phone, room["roomId"])
        return key, room

    async def say(self, room, body, msgtype="m.text", timestamp=None):
        ghost = await self.ghost(room["address"])
        await ghost.send(room["roomId"], {"msgtype": msgtype, "body": body}, timestamp)

    async def notice(self, room, body):
        try:
            await self.say(room, body, "m.notice")
        except (RuntimeError, aiohttp.ClientError, asyncio.TimeoutError) as error:
            log.error("could not tell %s: %s", room["roomId"], error)

    async def reconcile(self):
        """Every room titled as now, and the observers invited, once a start.

        An observer who was in a room and left is not asked back.
        """
        for room in list(self.state.rooms.values()):
            try:
                ghost = await self.ghost(room["address"])
                wanted = room_name_for(room["address"])
                current = await ghost.get_state_event(room["roomId"], "m.room.name")
                if (current or {}).get("name") != wanted:
                    await ghost.set_name(room["roomId"], wanted)
                for observer in self.cfg.get("observers", []):
                    if observer == room["owner"]:
                        continue
                    if await ghost.get_state_event(room["roomId"], "m.room.member", observer) is None:
                        await ghost.invite(room["roomId"], observer)
            except (RuntimeError, aiohttp.ClientError, asyncio.TimeoutError) as error:
                log.warning("could not tidy %s: %s", room["roomId"], error)

    # -------------------------------------------------------------- phones

    def phone_seen(self, phone):
        self.state.phones[phone] = time.time()

    def online(self, phone):
        return time.time() - self.state.phones.get(phone, 0) < ONLINE_SECONDS

    def phone_for(self, room):
        """The conversation's own phone when it is there, else the owner's newest."""
        mine = [p for p in self.state.phones if self.owner_for(p) == room["owner"]]
        if not mine:
            return None
        online = [p for p in mine if self.online(p)]
        if room.get("device") in online:
            return room["device"]
        if online:
            return max(online, key=lambda p: self.state.phones[p])
        if room.get("device") in mine:
            return room["device"]
        return max(mine, key=lambda p: self.state.phones[p])

    def wakeup(self, phone):
        return self.wakeups.setdefault(phone, asyncio.Event())

    async def take(self, phone, text):
        """One text a phone hands over. Raises when it could not be posted."""
        text_id = text["id"]
        if self.state.has_seen(phone, text_id):
            return
        owner = self.owner_for(phone)
        kind, address, body = text.get("kind"), text.get("address") or "unknown", text.get("body") or ""
        job = self.state.jobs.get(text.get("job") or "")

        if kind == "received":
            key, room = await self.room_for(owner, address, phone)
            await self.say(room, body, timestamp=text.get("date"))
        elif kind == "sent":
            key, room = await self.room_for(owner, address, phone)
            if job:
                # The text written in Matrix, now on the phone: nothing to post.
                self.state.jobs.pop(job["id"], None)
            elif text.get("job") is None:
                # Typed on the phone itself. The ghost posting it is the other
                # person's, so it is a notice that says whose it is.
                await self.say(room, f"You: {body}", "m.notice", timestamp=text.get("date"))
        elif kind == "failed":
            key, room = await self.room_for(owner, address, phone)
            self.state.jobs.pop((job or {}).get("id", ""), None)
            await self.notice(room, f"Not sent: {phone} could not send “{body}”.")
        else:
            return
        room["device"] = phone
        self.state.mark_seen(phone, text_id)

    # --------------------------------------------------------- from Matrix

    async def on_event(self, event):
        kind = event.get("type")
        if kind == "m.room.member":
            await self.on_member(event)
        elif kind == "m.room.message":
            await self.on_message(event)

    async def on_member(self, event):
        """Someone invited @sms_<number>: a conversation with that number."""
        target = event.get("state_key", "")
        content = event.get("content", {})
        match = self.ghost_re.match(target)
        sender = event.get("sender", "")
        if content.get("membership") != "invite" or not match or self.is_ours(sender):
            return
        if not sender.endswith(f":{self.domain}"):
            return   # only this server's users text from its phones
        room_id = event["room_id"]
        if room_id in self.state.by_room:
            return
        address = address_for(match.group(1))
        ghost = await self.ghost(address)
        await ghost.join(room_id)
        key = conversation_key(sender, address)
        existing = self.state.rooms.get(key)
        if existing:
            await ghost.send(room_id, {"msgtype": "m.notice", "body":
                f"{address} has a room already: https://matrix.to/#/{existing['roomId']} — write there."})
            await ghost.leave(room_id)
            return
        room = {"roomId": room_id, "owner": sender, "address": address, "device": None}
        self.state.add_room(key, room)
        self.state.save()
        await ghost.send(room_id, {"msgtype": "m.notice", "body":
            f"Texts to {address} go out from your phone; its answers come here."})
        log.info("%s: started from Matrix in %s", room_name_for(address), room_id)

    async def on_message(self, event):
        room_id = event.get("room_id")
        key = self.state.by_room.get(room_id)
        if key is None or self.is_ours(event.get("sender", "")):
            return
        room = self.state.rooms[key]
        # Only the room's owner texts from their phones; observers watch.
        if event["sender"] != room["owner"]:
            return
        content = event.get("content", {})
        relates = content.get("m.relates_to") or {}
        if relates.get("rel_type") == "m.replace":
            return   # an edit: a text cannot be changed once sent
        msgtype = content.get("msgtype")
        if msgtype in ("m.image", "m.file", "m.video", "m.audio"):
            await self.notice(room, "Not sent: a text message carries text only.")
            return
        if msgtype not in ("m.text", "m.emote") or not content.get("body"):
            return
        text = content["body"]
        if relates.get("m.in_reply_to"):
            text = strip_reply_fallback(text)
        if msgtype == "m.emote":
            text = f"* {text}"
        if not text.strip():
            return
        if number_key(room["address"]) in ("", "UNKNOWN"):
            await self.notice(room, "Not sent: this conversation has no number to send to.")
            return

        phone = self.phone_for(room)
        if phone is None:
            await self.notice(room, "Not sent: none of your phones has been in touch with the bridge.")
            return
        job = {"id": uuid.uuid4().hex, "phone": phone, "room": room_id, "to": [room["address"]],
               "text": text, "created": time.time(), "taken": None}
        self.state.jobs[job["id"]] = job
        self.state.save()
        self.wakeup(phone).set()
        if not self.online(phone):
            minutes = self.cfg["jobTimeoutSeconds"] // 60
            await self.notice(room, f"Waiting for {phone}: it is not in touch right now. "
                                    f"The text goes out when it is, or not at all after {minutes} minutes.")

    async def expire_jobs(self):
        while True:
            await asyncio.sleep(30)
            now = time.time()
            async with self.lock:
                for job in list(self.state.jobs.values()):
                    if now - job["created"] < self.cfg["jobTimeoutSeconds"]:
                        continue
                    self.state.jobs.pop(job["id"], None)
                    if job.get("sent"):
                        # Android took it; only its row was never matched.
                        continue
                    room = self.state.rooms.get(self.state.by_room.get(job["room"], ""))
                    if room and not job.get("taken"):
                        await self.notice(room, f"Not sent: {job['phone']} did not come to take it.")
                    elif room:
                        await self.notice(room, f"Not sent, or not known: {job['phone']} took it but never said.")
                self.state.save()

    # ------------------------------------------------------------ HTTP: Synapse

    def from_synapse(self, request):
        given = request.headers.get("Authorization", "").removeprefix("Bearer ")
        given = given or request.query.get("access_token", "")
        return hmac.compare_digest(given.encode(), self.cfg["hsToken"].encode())

    async def transaction(self, request):
        if not self.from_synapse(request):
            return web.json_response({"errcode": "M_FORBIDDEN"}, status=403)
        txn = request.match_info["txn"]
        if txn not in self.transactions:
            body = await self.body_of(request) or {}
            async with self.lock:
                for event in body.get("events", []):
                    try:
                        await self.on_event(event)
                    except Exception:   # one bad event must not hold up the rest
                        log.exception("event %s", event.get("event_id"))
            self.transactions = (self.transactions + [txn])[-100:]
        return web.json_response({})

    async def query_user(self, request):
        """Synapse asks before an invite to a ghost that does not exist yet."""
        if not self.from_synapse(request):
            return web.json_response({"errcode": "M_FORBIDDEN"}, status=403)
        match = self.ghost_re.match(request.match_info["user"])
        if not match:
            return web.json_response({"errcode": "M_NOT_FOUND"}, status=404)
        async with self.lock:
            await self.ghost(address_for(match.group(1)))
        return web.json_response({})

    async def not_found(self, request):
        if not self.from_synapse(request):
            return web.json_response({"errcode": "M_FORBIDDEN"}, status=403)
        return web.json_response({"errcode": "M_NOT_FOUND"}, status=404)

    async def ping(self, request):
        if not self.from_synapse(request):
            return web.json_response({"errcode": "M_FORBIDDEN"}, status=403)
        return web.json_response({})

    # ------------------------------------------------------------- HTTP: phones

    def phone_of(self, request, body=None):
        """The calling phone's name, or None when it may not call."""
        given = request.headers.get("Authorization", "").removeprefix("Bearer ")
        if not hmac.compare_digest(given.encode(), self.cfg["phoneKey"].encode()):
            return None
        name = (body or {}).get("device") or request.query.get("device", "")
        return name if DEVICE_NAME.match(name) else None

    @staticmethod
    async def body_of(request):
        try:
            body = await request.json()
        except ValueError:
            return None
        return body if isinstance(body, dict) else None

    async def phone_messages(self, request):
        body = await self.body_of(request)
        phone = self.phone_of(request, body) if body is not None else None
        if phone is None:
            return web.json_response({"error": "forbidden"}, status=403)
        accepted = []
        async with self.lock:
            if phone not in self.state.phones:
                log.info("phone %s: new, its texts are bridged from now on", phone)
            self.phone_seen(phone)
            for text in body.get("messages", []):
                try:
                    await self.take(phone, text)
                except (RuntimeError, aiohttp.ClientError, asyncio.TimeoutError, KeyError) as error:
                    # The rest come again: the phone keeps what was not taken.
                    log.error("phone %s, text %s: %s", phone, text.get("id"), error)
                    break
                accepted.append(text["id"])
            self.state.save()
        return web.json_response({"accepted": accepted})

    def jobs_for(self, phone):
        now = time.time()
        # One handed to Android is never offered again, whatever came after.
        return [j for j in self.state.jobs.values()
                if j["phone"] == phone and not j.get("sent")
                and (not j["taken"] or now - j["taken"] > RETAKE_SECONDS)]

    async def phone_outbox(self, request):
        phone = self.phone_of(request)
        if phone is None:
            return web.json_response({"error": "forbidden"}, status=403)
        wait = min(float(request.query.get("wait", 0) or 0), 55)
        async with self.lock:
            if phone not in self.state.phones:
                log.info("phone %s: new, its texts are bridged from now on", phone)
            self.phone_seen(phone)
        event = self.wakeup(phone)
        if not self.jobs_for(phone) and wait > 0:
            event.clear()
            try:
                await asyncio.wait_for(event.wait(), timeout=wait)
            except asyncio.TimeoutError:
                pass
        async with self.lock:
            self.phone_seen(phone)
            if request.transport is None or request.transport.is_closing():
                return web.Response(status=499)   # the phone has gone: keep them
            jobs = self.jobs_for(phone)
            for job in jobs:
                job["taken"] = time.time()
            self.state.save()
        return web.json_response({"jobs": [{"id": j["id"], "to": j["to"], "text": j["text"]} for j in jobs]})

    async def phone_ack(self, request):
        body = await self.body_of(request)
        phone = self.phone_of(request, body) if body is not None else None
        if phone is None:
            return web.json_response({"error": "forbidden"}, status=403)
        async with self.lock:
            self.phone_seen(phone)
            for result in body.get("results", []):
                job = self.state.jobs.get(result.get("id"))
                if not job or job["phone"] != phone:
                    continue
                room = self.state.rooms.get(self.state.by_room.get(job["room"], ""))
                if room:
                    room["device"] = phone
                if result.get("ok"):
                    # Kept until the phone's database shows it sent (or
                    # failed), which the phone reports as that text.
                    job["sent"] = time.time()
                else:
                    self.state.jobs.pop(job["id"], None)
                    if room:
                        await self.notice(room, f"Not sent: {phone} could not send it ({result.get('error')}).")
            self.state.save()
        return web.json_response({})

    # --------------------------------------------------------------------- run

    def app(self):
        app = web.Application(client_max_size=4 * 1024 * 1024)
        app.add_routes([
            web.put("/_matrix/app/v1/transactions/{txn}", self.transaction),
            web.put("/transactions/{txn}", self.transaction),
            web.get("/_matrix/app/v1/users/{user}", self.query_user),
            web.get("/users/{user}", self.query_user),
            web.get("/_matrix/app/v1/rooms/{alias}", self.not_found),
            web.post("/_matrix/app/v1/ping", self.ping),
            web.post("/phone/v1/messages", self.phone_messages),
            web.get("/phone/v1/outbox", self.phone_outbox),
            web.post("/phone/v1/outbox/ack", self.phone_ack),
        ])
        return app


async def wait_for_synapse(session, homeserver):
    while True:
        try:
            async with session.get(f"{homeserver}/_matrix/client/versions",
                                   timeout=aiohttp.ClientTimeout(total=10)) as response:
                if response.status == 200:
                    return
        except (aiohttp.ClientError, asyncio.TimeoutError):
            pass
        log.info("waiting for Synapse")
        await asyncio.sleep(10)


async def ping_synapse(session, cfg):
    """Ask Synapse to check on this bridge.

    Synapse backs off from an appservice it could not reach, for minutes after
    a restart; a text written meanwhile would wait that long. A good ping makes
    it send what it holds at once.
    """
    url = (f"{cfg['homeserver']}/_matrix/client/v1/appservice/"
           f"{urllib.parse.quote(cfg['appserviceId'])}/ping")
    try:
        async with session.post(url, json={"transaction_id": uuid.uuid4().hex},
                                headers={"Authorization": f"Bearer {cfg['asToken']}"},
                                timeout=aiohttp.ClientTimeout(total=30)) as response:
            if response.status != 200:
                log.warning("Synapse's ping answered %s: %s", response.status, await response.text())
    except (aiohttp.ClientError, asyncio.TimeoutError) as error:
        log.warning("could not ping Synapse: %s", error)


async def main(cfg):
    async with aiohttp.ClientSession(cookie_jar=aiohttp.DummyCookieJar()) as session:
        bridge = SmsBridge(cfg, session)
        runner = web.AppRunner(bridge.app())
        await runner.setup()
        # Listening first: Synapse retries its transactions, and the phones
        # come back to the same address.
        await web.TCPSite(runner, cfg["listenHost"], cfg["listenPort"]).start()
        log.info("listening on %s:%s", cfg["listenHost"], cfg["listenPort"])
        await wait_for_synapse(session, cfg["homeserver"])
        await ping_synapse(session, cfg)
        async with bridge.lock:
            await bridge.reconcile()
        await bridge.expire_jobs()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--config", required=True)
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    with open(args.config) as fh:
        config = json.load(fh)
    config.setdefault("jobTimeoutSeconds", 600)
    asyncio.run(main(config))
