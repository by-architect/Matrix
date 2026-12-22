"""Mail-only access to the existing Synapse session through a private systemd socket."""

import asyncio
import json
import logging
import os
import socket
from urllib.parse import quote

from agent_common import ToolError, clip, local_time, need, number
from tools_chat import REF, record_of, short_ref


def display(chat, room, message, full=False):
    sender = chat.name_of(room, message["sender"])
    when = local_time(message["ts"], chat.zone)
    parent = message.get("thread") or message.get("reply_to")
    link = f" ↩ m:{short_ref(parent)}" if parent else ""
    text = message["text"] if full else clip(message["text"], 600)
    return f"[{room.name}] {when} {sender} [m:{short_ref(message['id'])}]{link}\n{text}"


async def thread(chat, room, message, limit):
    # A reply can be newer than the entire cached timeline of its parent.
    root = message.get("thread") or message["id"]
    first = message if root == message["id"] else await chat.event(room, root)
    path = f"rooms/{quote(room.id, safe='')}/relations/{quote(root, safe='')}/m.thread"
    replies = []
    params = {"dir": "b", "limit": str(limit)}
    while True:
        page = await chat.request("GET", path, params=params, version="v1")
        for event in page.get("chunk", []):
            if event.get("room_id", room.id) != room.id or event.get("type") != "m.room.message":
                continue
            reply = record_of(event)
            if reply["thread"] == root:
                chat.remember(room.id, reply)
                replies.append(reply)
        token = page.get("next_batch")
        if not token or token == params.get("from") or len(replies) >= limit:
            break
        params = {"dir": "b", "limit": str(limit - len(replies)), "from": token}
    return "\n\n".join(display(chat, room, item, full=True) for item in [first, *reversed(replies[:limit])])


async def dispatch(chat, config, email_send, query):
    # Treat the caller as untrusted. Never forward an arbitrary tool, room
    # selector or request to the general agent or the Matrix client.
    if not isinstance(query, dict) or not all(isinstance(v, (str, int)) for v in query.values()):
        raise ToolError("Invalid mail request.")
    action = query.get("action")
    limit = number(query, "limit", 20, 1, 100)
    await chat.wait()
    names = {address.casefold() for address in config["mailboxes"]}
    rooms = {room.id: room for room in chat.rooms.values()
             if room.name.casefold() in names and chat.kind_of(room) == "mail"
             and (config["bot"] in room.senders or config["bot"] in room.heroes)}
    if not rooms:
        raise ToolError("No configured Postmoogle mailboxes are available in Synapse.")
    if action == "rooms":
        return "\n".join(chat.describe(room) for room in rooms.values())

    if action == "send" or query.get("room"):
        address = str(need(query, "room")).casefold()
        rooms = {key: room for key, room in rooms.items() if room.name.casefold() == address}
        if len(rooms) != 1:
            raise ToolError("Specify one exact mailbox address from matrix synapse rooms.")

    if action == "send":
        return await email_send({"from": next(iter(rooms)), "to": need(query, "to"),
                                 "subject": need(query, "subject"), "body": need(query, "body")},
                                allowed_rooms=rooms)
    if action in ("show", "thread", "reply"):
        match = REF.fullmatch(str(need(query, "message")))
        ref = chat.refs.get(match[1].lower()) if match else None
        if not ref or ref[0] not in rooms:
            raise ToolError("Use a mail reference like m:abc234 from a recent listing or search.")
        room = rooms[ref[0]]
        if action == "reply":
            return await email_send({"reply_to": query["message"], "body": need(query, "body")},
                                    allowed_rooms=rooms)
        message = await chat.event(room, ref[1])
        if action == "thread":
            return await thread(chat, room, message, limit)
        return display(chat, room, message, full=True)

    if action == "search":
        found, _ = await chat.search(str(need(query, "words")), rooms=list(rooms), limit=limit)
        pairs = [(room, item) for room, item in found if room.id in rooms]
    elif action == "messages":
        if query.get("unread"):
            histories = [chat.unread(room) for room in rooms.values()]
        else:
            histories = await asyncio.gather(*(chat.history(room, limit) for room in rooms.values()))
        pairs = [(room, item) for room, items in zip(rooms.values(), histories) for item in items]
        pairs.sort(key=lambda pair: pair[1]["ts"], reverse=True)
    else:
        raise ToolError("Unknown mail action.")
    return "\n\n".join(display(chat, room, item) for room, item in pairs[:limit]) or "No messages."


def activation_socket():
    # systemd passes the first listening socket as file descriptor 3.
    if os.getenv("LISTEN_PID") != str(os.getpid()) or os.getenv("LISTEN_FDS") != "1":
        raise RuntimeError("Expected the systemd Synapse mailbox socket")
    return socket.socket(fileno=3)


async def serve(chat, config, email_send):
    async def handle(reader, writer):
        try:
            try:
                request = json.loads(await asyncio.wait_for(reader.readline(), 10))
                result = await asyncio.wait_for(dispatch(chat, config, email_send, request), 120)
                response = {"output": result}
            except ToolError as error:
                response = {"error": str(error)}
            except (ValueError, RecursionError):
                response = {"error": "Invalid or oversized mail request."}
            except Exception:
                logging.exception("Synapse mailbox request failed")
                response = {"error": "Synapse mailbox request failed. Check the room before resending."}
            writer.write(json.dumps(response).encode() + b"\n")
            await asyncio.wait_for(writer.drain(), 15)
        except (ConnectionError, TimeoutError):
            pass
        finally:
            writer.close()

    async with await asyncio.start_unix_server(handle, sock=activation_socket()) as server:
        await server.serve_forever()
