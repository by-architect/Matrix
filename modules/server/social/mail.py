"""Follow Postmoogle's structured mail events using an independent sync cursor."""

from email.utils import parseaddr
import json
import logging
import re
from urllib.parse import quote

import aiohttp

FIELD = "cc.etke.postmoogle."


def selected(accounts, names):
    addresses = set()
    for name in names:
        # A configured alias wins. Never match part of a room name or pick
        # an arbitrary domain when several accounts share a local part.
        matches = [addr for alias, addr in accounts.items() if alias.casefold() == name.casefold()]
        if not matches:
            matches = [addr for addr in accounts.values()
                       if addr.partition("@")[0].casefold() == name.casefold()]
        if len(matches) != 1:
            raise ValueError("Unknown or ambiguous mailbox")
        addresses.add(matches[0].casefold())
    return addresses


def root(content):
    relation = content.get("m.relates_to") or {}
    if relation.get("rel_type") == "m.thread":
        return relation.get("event_id")
    return (relation.get("m.in_reply_to") or {}).get("event_id")


async def my_reply(chat, path, me, content):
    # Postmoogle constructs the outgoing Message-ID from the Matrix event
    # that triggered the send. A queued notice, autoreply, failed send or
    # another room member's reply must not count as my answer.
    if not content.get("body", "").startswith("Email has been sent to "):
        return False
    match = re.fullmatch(r"<(\$[^@<>\s]+)@[^<>\s]+>", content.get(FIELD + "messageID", ""))
    if not match or not root(content):
        return False
    try:
        reply = await chat.get(path + "/event/" + quote(match[1], safe=""))
    except aiohttp.ClientResponseError as error:
        if error.status == 404:
            return False
        raise
    return (reply.get("sender") == me and reply.get("type") == "m.room.message"
            and root(reply["content"]) == root(content))


async def timeline(chat, path, data, since, filters, start_ms):
    events = data.get("events", [])
    token = data.get("prev_batch") if data.get("limited") else None
    # /sync can omit the oldest part of a busy room after a long outage.
    while token and token != since:
        if events and events[0]["origin_server_ts"] < start_ms:
            break
        params = {"dir": "b", "from": token, "limit": "100", "filter": json.dumps(filters)}
        if since:
            params["to"] = since
        page = await chat.get(path + "/messages", **params)
        events = list(reversed(page.get("chunk", []))) + events
        if page.get("end") == token:
            break
        token = page.get("end")
    return events


async def watch(chat, state, config, names):
    if (await chat.get("/account/whoami"))["user_id"] != config["me"]:
        raise ValueError("Unexpected Matrix session")
    wanted = selected(config["mailboxes"], names)
    mine = {address.casefold() for address in config["mailboxes"].values()}
    logging.getLogger("social").info("Following %d Postmoogle mailbox(es)", len(wanted))
    messages = {"types": ["m.room.message"], "senders": [config["bot"]]}
    empty = {"types": []}
    filters = {"presence": empty, "account_data": empty, "to_device": empty, "room": {
        "state": empty, "account_data": empty, "ephemeral": empty,
        "timeline": dict(messages, limit=100),
    }}
    # Synapse answers immediately on a matching event. Renew an idle
    # connection without waking the task writer or project readers.
    params = {"filter": json.dumps(filters), "set_presence": "offline", "timeout": "30000"}
    since = state.cursor("matrix")
    while True:
        if since:
            params["since"] = since
        data = await chat.get("/sync", **params)
        for room, changes in data.get("rooms", {}).get("join", {}).items():
            path = "/rooms/" + quote(room, safe="")
            batch = changes.get("timeline", {})
            if not since and not batch.get("events"):
                continue
            events = await timeline(chat, path, batch, since, messages, state.live_start_ms)
            room_name = None
            for event in events:
                if event.get("sender") != config["bot"] or event.get("type") != "m.room.message":
                    continue
                if event["origin_server_ts"] < state.live_start_ms:
                    continue
                content = event.get("content") or {}
                if FIELD + "from" not in content or FIELD + "subject" not in content:
                    continue  # Room commands, attachment posts and delivery errors.
                sender = parseaddr(content[FIELD + "from"])[1].casefold()
                if content.get("msgtype") == "m.notice":
                    if sender not in wanted or not await my_reply(chat, path, config["me"], content):
                        continue
                    done = True
                elif content.get("msgtype") == "m.text":
                    # Postmoogle records the actual envelope recipient even
                    # for forwarded mail and rooms the owner has renamed.
                    recipient = content.get(FIELD + "rcptTo")
                    if sender in mine or (content.get("m.relates_to") or {}).get("rel_type") == "m.replace":
                        continue
                    if not recipient and room_name is None:
                        room_name = (await chat.get(path + "/state/m.room.name")).get("name", "")
                    if (recipient or room_name).casefold() not in wanted:
                        continue
                    done = False
                else:
                    continue
                thread = root(content) or event["event_id"]
                url = "https://matrix.to/#/" + quote(room, safe="!:") + "/" + quote(thread, safe="$:")
                title = f"Mail · {sender or 'Unknown sender'} · {content[FIELD + 'subject'] or '(no subject)'}"
                state.record(f"mail/{room}/{thread}", event["origin_server_ts"], int(done), done, title, url)
        if data["next_batch"] != since:
            since = data["next_batch"]
            state.save("matrix", since)
