"""Link incoming mail to Postmoogle messages and notice replies sent from Matrix.

Postmoogle sends these through SMTP, and not every mail provider saves a copy
in Sent. Only mail.py decides which incoming messages get tasks.
"""

import json
import re
from urllib.parse import quote

import aiohttp

import mail

FIELD = "cc.etke.postmoogle."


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


def incoming(state, mailboxes, room, event_id, content):
    # rcptTo is the envelope recipient, even for forwards and renamed rooms.
    address = (content.get(FIELD + "rcptTo") or "").casefold()
    if address not in mailboxes or not event_id or (content.get("m.relates_to") or {}).get("rel_type") == "m.replace":
        return
    ids = mail.message_ids(content.get(FIELD + "messageID") or "")
    if ids:
        # Link to this message even if it belongs to a thread.
        url = "https://matrix.to/#/" + quote(room, safe="!:") + "/" + quote(event_id, safe="$:")
        state.mail_link(address, ids[0], url)


async def watch(chat, state, config, mailboxes):
    if (await chat.get("/account/whoami"))["user_id"] != config["me"]:
        raise ValueError("Unexpected Matrix session")
    messages = {"types": ["m.room.message"], "senders": [config["bot"]]}
    empty = {"types": []}
    filters = {"presence": empty, "account_data": empty, "to_device": empty, "room": {
        "state": empty, "account_data": empty, "ephemeral": empty,
        "timeline": dict(messages, limit=100),
    }}
    # Synapse answers immediately on a matching event.
    params = {"filter": json.dumps(filters), "set_presence": "offline", "timeout": "30000"}
    # The old reply-only cursor skipped incoming events. Catch up once, back
    # to the same installation date the Inbox reader uses.
    since = state.cursor("matrix/mail")
    start_ms = state.start * 1000
    while True:
        if since:
            params["since"] = since
        data = await chat.get("/sync", **params)
        for room, changes in data.get("rooms", {}).get("join", {}).items():
            path = "/rooms/" + quote(room, safe="")
            batch = changes.get("timeline", {})
            if not since and not batch.get("events"):
                continue
            for event in await timeline(chat, path, batch, since, messages, start_ms):
                if (event.get("sender") != config["bot"] or event.get("type") != "m.room.message"
                        or event["origin_server_ts"] < start_ms):
                    continue
                content = event.get("content") or {}
                if content.get("msgtype") == "m.text":
                    incoming(state, mailboxes, room, event.get("event_id"), content)
                elif (content.get("msgtype") == "m.notice" and event["origin_server_ts"] >= state.live_start_ms
                      and await my_reply(chat, path, config["me"], content)):
                    state.answered(event["origin_server_ts"], *(content.get(FIELD + name) or "" for name in
                                                                ("references", "inReplyTo", "messageID")))
        if data["next_batch"] != since:
            since = data["next_batch"]
            state.save("matrix/mail", since)
        yield
