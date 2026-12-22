#!/usr/bin/env python3
"""The assistant room: messages in, the agent, answers out.

"what is on tomorrow", "send Ayşe a text that I'm late", "what is the weather
like": a message from one of the allowed accounts goes to the agent
(agent.py: a Claude model through CLIProxyAPI, with every tool the
agent-tools server offers -- Nextcloud, chats, GitHub issues, music, the web),
and its answer is posted back. This program needs to know about none of the
tools.

Each room is its own conversation (agent.py keeps it in a file named after
the room), so "move that one to Friday" knows what "that one" was. `!reset`
forgets.

A photo, a file or a voice message is handed on too, as a note naming the
message: the agent reads it with its chat_file tool (a photo described with
its text written out, a document's text, a voice message transcribed). A
photo waits `attachmentWait` seconds for the text that usually follows it
("add this to my calendar"), so the two go as one request; a voice message
is the request itself and goes at once.

When the Claude subscription's limit is used up, the answer is "Limit
reached", with the time it resets: nobody is kept waiting for hours. Nothing
is retried by itself either: a turn that failed half-way may already have
sent a message, and running it again would send it twice.

It answers only senders named in its configuration: the agent behind it can
send messages and emails as the user, and a room invitation is not
authorisation to do that.
"""

import argparse
import asyncio
import collections
import json
import logging
import os
import sys
import urllib.parse

import aiohttp

from agent import connect, LimitReached, LLMError
from matrix_client import Matrix

log = logging.getLogger("assistant")

HELP = ("Ask about your calendar, tasks, contacts, chats, mail, Nextcloud files, "
        "GitHub, calls, apps and music on Logos, prayer times or weather. Photos, files and voice messages "
        "work too. !reset starts a fresh conversation.")

ATTACHMENTS = {"m.image": "photo", "m.file": "file", "m.audio": "recording", "m.video": "video"}
WAITING = set()   # files waiting for the words that come with them


# ---------------------------------------------------------------------------
# The rooms
# ---------------------------------------------------------------------------


def load_rooms(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except FileNotFoundError:
        return {}


def save_rooms(path, rooms):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    temporary = path + ".tmp"
    with open(temporary, "w", encoding="utf-8") as handle:
        json.dump(rooms, handle, indent=2)
    os.replace(temporary, path)


async def ensure_rooms(matrix, config):
    """The rooms this answers in, created on first start.

    It makes them itself: a bot cannot invite itself into a room somebody
    else made, but a room it creates is one it is already in. Everyone allowed
    to talk to it is invited and made an administrator, so the room does not
    belong to a robot.
    """
    rooms = load_rooms(config["statePath"])
    for name in config["rooms"]:
        if name in rooms:
            continue
        room_id = await matrix.create_room(name, config["allowedSenders"])
        rooms[name] = room_id
        save_rooms(config["statePath"], rooms)
        log.info("created %s (%s)", name, room_id)
    return rooms


async def accept_invites(matrix, config, rooms, batch):
    """Join a room we were invited to when its name is one of ours, which is
    how a lost room is replaced: make one by hand with that name, invite."""
    invited = (batch.get("rooms") or {}).get("invite") or {}
    for room_id, room in invited.items():
        events = (room.get("invite_state") or {}).get("events") or []
        inviter = next((e.get("sender") for e in events if e.get("type") == "m.room.member"
                        and e.get("state_key") == matrix.user_id
                        and e.get("content", {}).get("membership") == "invite"), None)
        if inviter not in config["allowedSenders"]:
            continue
        name = next((e.get("content", {}).get("name") for e in events
                     if e.get("type") == "m.room.name"), None)
        if name not in config["rooms"] and room_id not in rooms.values():
            log.info("declining %s: not a room I answer in", name or room_id)
            continue
        try:
            await matrix.join(room_id)
            if name in config["rooms"] and rooms.get(name) != room_id:
                rooms[name] = room_id
                save_rooms(config["statePath"], rooms)
            log.info("joined %s (%s)", name or room_id, room_id)
        except Exception as error:  # noqa: BLE001 -- logged, next invite goes on
            log.error("could not join %s: %s", room_id, error)


async def typing(matrix, room_id, on):
    try:
        await matrix._request(
            "PUT", f"rooms/{urllib.parse.quote(room_id)}/typing/{urllib.parse.quote(matrix.user_id)}",
            json_body={"typing": on, "timeout": 30000} if on else {"typing": False})
    except Exception:  # noqa: BLE001 -- a missing dot is not worth a failure
        pass


async def keep_typing(matrix, room_id):
    while True:
        await typing(matrix, room_id, True)
        await asyncio.sleep(25)


def attachment_note(room_id, event):
    """What the agent is told about a file the user sent, and whether it
    is the request itself (a voice message is)."""
    content = event.get("content") or {}
    kind = ATTACHMENTS[content["msgtype"]]
    voice = kind == "recording" and "org.matrix.msc3245.voice" in content
    if voice:
        kind = "voice message"
    name = content.get("filename") or content.get("body") or kind
    size = (content.get("info") or {}).get("size")
    said = f" ({size // 1024} KB)" if isinstance(size, int) and size else ""
    note = (f"[The user sent a {kind}, \"{name}\"{said}. Read it first: chat_file op=read "
            f"message={event['event_id']} room={room_id}"
            + (". It is what the user said: do what it asks.]" if voice else ".]"))
    return note, voice


def caption_of(content):
    """The text sent with a file, when the client put one in the same message."""
    body = (content.get("body") or "").strip()
    name = content.get("filename")
    return body if name and body and body != name else ""


async def handle(matrix, agent, config, warned, locks, pending, room_id, event):
    if event.get("type") != "m.room.message" or event.get("sender") == matrix.user_id:
        return
    content = event.get("content") or {}
    if content.get("org.matrix.agent.outgoing"):
        return
    msgtype = content.get("msgtype")
    if msgtype != "m.text" and msgtype not in ATTACHMENTS:
        return
    body = (content.get("body") or "").strip() if msgtype == "m.text" else caption_of(content)
    if not body and msgtype == "m.text":
        return

    if event["sender"] not in config["allowedSenders"]:
        # Said once per room rather than per message.
        log.warning("ignoring %s in %s", event["sender"], room_id)
        if warned.get(room_id) != event["sender"]:
            warned[room_id] = event["sender"]
            await matrix.send_text(room_id, "I only take instructions from the accounts "
                                            "this server was configured with.")
        return

    if msgtype in ATTACHMENTS:
        note, voice = attachment_note(room_id, event)
        pending[room_id].append(note)
        if not body and not voice:
            # A photo alone: the words about it usually come next. With a
            # prefix set, it waits for the next request instead.
            if not config["prefix"]:
                task = asyncio.create_task(flush_later(matrix, agent, config, locks, pending,
                                                       room_id, note, config["attachmentWait"]))
                # Held here: asyncio keeps only a weak reference to a task.
                WAITING.add(task)
                task.add_done_callback(WAITING.discard)
            return
    elif config["prefix"]:
        if not body.startswith(config["prefix"]):
            return
        body = body[len(config["prefix"]):].strip()

    if body.lower() in ("!help", "help"):
        await matrix.send_text(room_id, HELP)
        return
    reset = body.lower() == "!reset"
    notes = pending.pop(room_id, [])
    if reset:
        notes = []   # forgotten with the conversation
    text = "\n\n".join(part for part in [body] + notes if part)

    # One question at a time per room, answered in the order asked.
    async with locks[room_id]:
        await answer(matrix, agent, config, room_id, text, reset)


async def flush_later(matrix, agent, config, locks, pending, room_id, note, wait):
    """A file that no text followed goes on alone, after `wait` seconds."""
    await asyncio.sleep(wait)
    if note not in pending.get(room_id, []):
        return  # a message took it along
    notes = pending.pop(room_id, [])
    text = "\n\n".join(notes + ["[Describe the attachment briefly and ask what to do with it.]"])
    async with locks[room_id]:
        await answer(matrix, agent, config, room_id, text, False)


async def answer(matrix, agent, config, room_id, body, reset):
    dots = asyncio.create_task(keep_typing(matrix, room_id))
    try:
        if reset:
            await agent.reset(room_id)
            reply = "Fresh start: I have forgotten this room's conversation."
        else:
            reply = await agent.ask(room_id, body)
    except LimitReached as limit:
        until = f" until {limit.reset_text()}" if limit.reset_known else ""
        log.warning("%s: limit reached%s", room_id, until)
        reply = (f"Claude limit reached{until}. Stopped without retrying. "
                 "Check any earlier actions before repeating them.")
    except asyncio.TimeoutError:
        reply = (f"The agent did not answer within {config['agent']['httpTimeout'] // 60} minutes. "
                 "Check for changes before repeating the request.")
    except (LLMError, aiohttp.ClientError) as error:
        log.error("%s: %s", room_id, error)
        reply = f"That went wrong: {error}"
    except Exception as error:  # noqa: BLE001 -- said in the room
        log.exception("%s: unexpected failure", room_id)
        reply = f"That went wrong: {error.__class__.__name__}: {error}"
    finally:
        dots.cancel()
        await typing(matrix, room_id, False)

    await matrix.send_text(room_id, reply)
    log.info("%s: answered %d chars", room_id, len(reply))


async def run(config):
    warned = {}
    locks = collections.defaultdict(asyncio.Lock)
    pending = collections.defaultdict(list)   # room -> notes of files not yet passed on
    async with aiohttp.ClientSession() as session:
        matrix = await Matrix.login(session, config["homeserver"], config["login"], config["password"])
        agent = connect(session, config["agent"],
                        os.path.join(os.path.dirname(config["statePath"]), "conversations"))
        rooms = await ensure_rooms(matrix, config)
        log.info("answering in %s as %s, with %s",
                 ", ".join(config["rooms"]), matrix.user_id, config["agent"]["model"])

        # The first sync is for its position only: everything in it is
        # backlog, and a restart must not re-run yesterday's instructions.
        since = (await matrix.sync()).get("next_batch")
        busy = set()

        while True:
            try:
                batch = await matrix.sync(since=since)
            except Exception as error:  # noqa: BLE001 -- retried
                log.error("sync failed: %s", error)
                await asyncio.sleep(10)
                continue
            since = batch.get("next_batch", since)
            await accept_invites(matrix, config, rooms, batch)

            for room_id, room in ((batch.get("rooms") or {}).get("join") or {}).items():
                if room_id not in rooms.values():
                    continue
                for event in (room.get("timeline") or {}).get("events") or []:
                    # An agent call takes a while; each runs on its own so the
                    # room (and the others) keep being read meanwhile.
                    task = asyncio.create_task(
                        handle(matrix, agent, config, warned, locks, pending, room_id, event))
                    busy.add(task)
                    task.add_done_callback(busy.discard)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--config", required=True)
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
    with open(args.config, encoding="utf-8") as handle:
        config = json.load(handle)
    try:
        asyncio.run(run(config))
    except KeyboardInterrupt:
        sys.exit(0)


if __name__ == "__main__":
    main()
