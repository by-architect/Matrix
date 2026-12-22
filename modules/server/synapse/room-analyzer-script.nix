# room-analyzer-script — the Python program behind room-analyzer.nix.
#
# Sends each new message in a chosen room through that room's prompt and
# posts the answer back. An empty answer, or the skip word, posts nothing.
# Inside this Nix string, '' is written ''' and ${ is written ''${.
{ pkgs }:

pkgs.writeText "room_analyzer.py" ''
#!/usr/bin/env python3
"""Run each message in a selected room through a prompt chosen for that room.

Not a chat bot. Every message a room receives is rewritten by the prompt that
room is configured with -- a mailbox room summarising each mail in a line, an
SMS room reducing a message to the verification code in it -- and the result
goes back to the same room.

Which is to say the interesting part is not the model, it is deciding what to
leave alone. A prompt that finds nothing worth saying returns the skip word
and nothing is posted, because a room that answers every message with "no code
here" is worse than one that stays quiet.
"""

import argparse
import asyncio
import json
import logging
import re
import sys

import aiohttp

from llm_client import ask_once
from matrix_client import Matrix

log = logging.getLogger("room-analyzer")

# Reasoning models emit this around their working. It is not an answer.
THINKING = re.compile(r"<think>.*?</think>", re.S)


def clean(answer):
    return THINKING.sub("", answer).strip()


def is_skip(answer, skip_word):
    """Whether an answer means "nothing worth posting".

    Exact equality is too strict for what models actually return. Asked to
    reply with one word and nothing else, qwen3 answers a message with no
    code in it by explaining at length why there is no code, ending in the
    word in bold. That means the same as the word alone, and posting the
    explanation into the room is precisely the noise this exists to avoid.

    So: the word by itself once punctuation is discounted, or the last word
    of whatever was said.
    """
    if not answer:
        return True

    plain = re.sub(r"[^A-Za-z0-9]+", " ", answer).strip()
    if not plain:
        return True
    if plain.casefold() == skip_word.casefold():
        return True

    return plain.split()[-1].casefold() == skip_word.casefold()


def rule_for(rooms, name, alias, room_id):
    """The rule governing a room, or None if it is not one we touch.

    Exact entries match a room's name, canonical alias or id, the same three
    things karakeep-links matches on. The other two match the name only, and
    each exists for a set of rooms that cannot be listed one by one:

    - prefix, for the SMS bridge, which names a room per phone number and
      titles every one of them "SMS: something".
    - contains, for Postmoogle, which does not name its rooms at all -- you
      make the room and claim it, so it ends up named after the address it
      carries, "someone@example.com". The mark of a mailbox is the @ in the
      middle, which is exactly what a prefix cannot see.

    First match wins, so a more specific rule belongs above a looser one.
    """
    for rule in rooms:
        if rule.get("prefix"):
            if name and name.startswith(rule["match"]):
                return rule
        elif rule.get("contains"):
            if name and rule["match"] in name:
                return rule
        elif rule["match"] in (name, alias, room_id):
            return rule
    return None


class RoomNames:
    """Room names, looked up once and kept until the room is renamed."""

    def __init__(self, matrix):
        self.matrix = matrix
        self.cache = {}

    def forget(self, room_id):
        self.cache.pop(room_id, None)

    async def get(self, room_id):
        if room_id in self.cache:
            return self.cache[room_id]

        name = await self.matrix.get_state_event(room_id, "m.room.name")
        alias = await self.matrix.get_state_event(room_id, "m.room.canonical_alias")
        pair = (
            (name or {}).get("name"),
            (alias or {}).get("alias"),
        )
        self.cache[room_id] = pair
        return pair


async def accept_invites(matrix, cfg, batch):
    """Join rooms we have been invited to, if a rule names them.

    This is how the bot gets into a room at all. /sync only reports rooms it
    has joined, so an uninvited bot watches nothing -- which is what it did
    at first.

    The admin API looks like it should serve instead, and does not: joining a
    user to a private room requires the *requester* to already be in it, so a
    server admin cannot walk into a room it was never asked into. Synapse
    answers M_FORBIDDEN. An invitation is the only way in, so the bridge
    creating the room has to extend one.
    """
    invited = (batch.get("rooms") or {}).get("invite") or {}

    for room_id, room in invited.items():
        # The invite carries stripped state rather than a full room, so the
        # name comes from there: we cannot read state in a room we are not
        # in yet.
        events = (room.get("invite_state") or {}).get("events") or []
        name = next(
            (e.get("content", {}).get("name") for e in events
             if e.get("type") == "m.room.name"),
            None,
        )
        alias = next(
            (e.get("content", {}).get("alias") for e in events
             if e.get("type") == "m.room.canonical_alias"),
            None,
        )

        if rule_for(cfg["rooms"], name, alias, room_id) is None:
            log.info("declining %s: no rule names it", name or room_id)
            continue

        try:
            await matrix.join(room_id)
            log.info("joined %s (%s)", name or room_id, room_id)
        except Exception as error:
            log.error("could not join %s: %s", room_id, error)


def settings_for(cfg, rule):
    """The module's settings with this room's overrides on top.

    A room may name its own model and its own endpoint: a bigger Claude for a
    room that needs more thought, or another OpenAI-style server altogether,
    while every other room carries on asking CLIProxyAPI.

    apiKey is tested against None rather than for truthiness, and that is the
    one subtle line here. A room whose endpoint wants no authentication says
    so with the empty string; reading that as "unset" would fall back to the
    module default and send CLIProxyAPI's key to a server that is not it.
    """
    settings = dict(cfg)
    settings["model"] = rule.get("model") or cfg["model"]
    if rule.get("endpoint"):
        settings["endpoint"] = rule["endpoint"]
    if rule.get("apiKey") is not None:
        settings["apiKey"] = rule["apiKey"]
    return settings


async def ask(session, cfg, rule, body):
    """The room's prompt applied to one message."""
    return await ask_once(session, settings_for(cfg, rule), rule["prompt"], body)


async def handle(matrix, session, cfg, names, room_id, event):
    if event.get("type") != "m.room.message":
        return
    if event.get("sender") == matrix.user_id:
        # Our own output. Reading it back would be a loop.
        return

    content = event.get("content") or {}
    if content.get("msgtype") != "m.text":
        return

    body = (content.get("body") or "").strip()
    if not body:
        return

    name, alias = await names.get(room_id)
    rule = rule_for(cfg["rooms"], name, alias, room_id)
    if rule is None:
        return

    answer = clean(await ask(session, cfg, rule, body))
    if is_skip(answer, rule["skipWhen"]):
        log.info("%s: nothing to add", room_id)
        return

    if rule["replaceOriginal"]:
        # The original and the answer as one message, then the original goes.
        # Posting before redacting means a failure here leaves the room with
        # the message it already had, rather than with neither.
        combined = body + "\n" + cfg["separator"] + "\n" + answer
        await matrix.send_text(room_id, combined)
        await matrix.redact(
            room_id, event["event_id"], reason="replaced with its summary"
        )
    else:
        await matrix.send_text(room_id, answer)

    log.info("%s: answered %d chars", room_id, len(answer))


async def run(cfg):
    async with aiohttp.ClientSession() as session:
        matrix = await Matrix.login(
            session, cfg["homeserver"], cfg["login"], cfg["password"]
        )
        names = RoomNames(matrix)

        # The first sync is for its position only. Everything it returns is
        # backlog, and a bridge that answers its own history every time it
        # restarts would repost the lot.
        #
        # Its invitations are the exception, and have to be taken from here or
        # they are lost. Synapse reports a pending invite in a full sync and
        # then never again, so one that arrived while this was down -- or that
        # an earlier version declined because no rule covered the room yet --
        # would sit unanswered forever while the room waits for a bot that has
        # already decided. Joining is idempotent, so re-reading them costs
        # nothing.
        first = await matrix.sync()
        since = first.get("next_batch")
        await accept_invites(matrix, cfg, first)
        log.info("watching from %s", since)

        while True:
            try:
                batch = await matrix.sync(since=since)
            except Exception as error:
                log.error("sync failed: %s", error)
                await asyncio.sleep(10)
                continue

            since = batch.get("next_batch", since)
            await accept_invites(matrix, cfg, batch)
            joined = (batch.get("rooms") or {}).get("join") or {}

            for room_id, room in joined.items():
                events = (room.get("timeline") or {}).get("events") or []

                # A rename changes which rule applies, so the cached name goes
                # before the messages in the same batch are judged against it.
                if any(e.get("type") == "m.room.name" for e in events):
                    names.forget(room_id)

                for event in events:
                    try:
                        await handle(matrix, session, cfg, names, room_id, event)
                    except Exception as error:
                        # One bad message must not stop the room, let alone
                        # every other room.
                        log.error("%s: %s", room_id, error)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", required=True)
    args = parser.parse_args()

    logging.basicConfig(
        level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s"
    )

    with open(args.config, encoding="utf-8") as handle_:
        cfg = json.load(handle_)

    try:
        asyncio.run(run(cfg))
    except KeyboardInterrupt:
        sys.exit(0)


if __name__ == "__main__":
    main()
''
