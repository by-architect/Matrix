#!/usr/bin/env python3
"""The music tool: the user's music library, through the music room.

`sm` (the storage manager) is what knows music: it searches Deezer and
YouTube, knows which songs are already in the library, downloads and files
them as Artist/Album/Track. It runs as the user, on the machine that holds the
library, and the music room bot (storage-manager's music room) runs it for
messages posted to its room.

The agent tools act as the user's own Matrix account, which owns that room,
so this tool asks the bot as the user would: it posts the request and reads
the bot's answer to it -- each answer is a reply to its request, and carries
what was found and done as data next to its text. Whatever the agent asks for
is in the room for the user to see.

    search <words>              what Deezer and YouTube have
    get <artist - title>        the closest match installed: Deezer first,
                                YouTube when Deezer has nothing close
    <a Deezer or YouTube link>  exactly that track, album, playlist or artist
"""

import re
import time

from agent_common import ToolError, choice, clip, local_time, need, number

LINK = re.compile(r"https?://\S+", re.I)


def row_line(row):
    where = {"installed": "already in the library", "maybe": "same title, other artist in the library",
             "list": row.get("kind") or "list"}.get(row.get("state"), "not in the library")
    album = f" ({row['album']})" if row.get("album") else ""
    length = ""
    if row.get("duration"):
        length = f" {int(row['duration']) // 60}:{int(row['duration']) % 60:02d}"
    return (f"[{'deezer' if row.get('src') == 'deezer' else row.get('src', '?')}] {row.get('artist', '')} — "
            f"{row.get('title', '')}{album}{length}, {where}: {row.get('link', '')}")


def register(registry, chat, config):
    bot = config["musicBot"]
    from_bot = re.compile("^" + re.escape(bot) + "$")

    def music_room():
        rooms = [room for room in chat.rooms.values() if bot in room.members or bot in room.senders]
        if not rooms:
            raise ToolError(f"the user's account is not in the music room ({bot} has not invited it, "
                            "or the invitation was not accepted yet); try again in a minute")
        rooms.sort(key=lambda room: -room.last_ts())
        return rooms[0]

    async def ask(command, timeout):
        room = music_room()
        sent_at = time.time()
        request = await chat.send(room, command)
        return room, await chat.answer_to(room, request, sent_at, from_bot, timeout)

    @registry.tool(
        "music",
        "The user's music library (the `sm` storage manager, through the music room). "
        "op=install: query = what to install, best as 'artist - song' (or artist and title "
        "apart): the closest match is downloaded and filed, from Deezer, or from YouTube when "
        "Deezer has nothing close; a song already in the library is not downloaded again. "
        "query = a Deezer or YouTube link (track, album, playlist, artist): exactly that is "
        "downloaded, as `sm music install` does. op=search: what Deezer and YouTube have for "
        "query (type album/artist/playlist for those), and which are already in the library. "
        "op=status: the music room's latest answers (a long album or playlist finishes later).",
        {
            "op": {"type": "string", "enum": ["install", "search", "status"]},
            "query": {"type": "string", "description": "'artist - song', words, or a Deezer/YouTube link"},
            "artist": {"type": "string"},
            "title": {"type": "string", "description": "The song's title"},
            "type": {"type": "string", "enum": ["track", "album", "artist", "playlist"],
                     "description": "For search (default track)"},
            "limit": {"type": "integer", "description": "For status: how many answers (default 5)"},
        }, ["op"], timeout=175, read_only=False)
    async def music(arguments):
        await chat.wait()
        op = choice(arguments, "op", ["install", "search", "status"], "install")

        if op == "status":
            room = music_room()
            answers = [m for m in room.messages if from_bot.search(m["sender"])][-number(arguments, "limit", 5, 1, 20):]
            if not answers:
                return "The music room has no answers yet."
            return "\n\n".join(f"{local_time(m['ts'], chat.zone)}: {clip(m['text'].strip(), 900)}"
                               for m in answers)

        query = str(arguments.get("query") or "").strip()
        artist = str(arguments.get("artist") or "").strip()
        title = str(arguments.get("title") or "").strip()
        if not query and title:
            query = f"{artist} - {title}" if artist else title
        if not query:
            need(arguments, "query", "what to look for, 'artist - song', or a link")

        if op == "search":
            kind = choice(arguments, "type", ["track", "album", "artist", "playlist"], "track")
            _, answer = await ask(f"search {kind}: {query}" if kind != "track" else f"search {query}", 110)
            if answer is None:
                raise ToolError("the music bot did not answer within 110 seconds; is it running?")
            data = answer.get("data") or {}
            if data.get("error"):
                raise ToolError(f"sm music search: {data['error']}")
            rows = data.get("results")
            if rows is None:
                return clip(answer["text"], 4000)
            if not rows:
                return f"Nothing found for {query!r}."
            return f"Found for {query!r} (install one with op=install query=<its link>):\n" + "\n".join(
                row_line(row) for row in rows[:12])

        link = LINK.search(query)
        command = link.group(0) if link else f"get {query}"
        _, answer = await ask(command, 150)
        if answer is None:
            return ("The music bot is still at it (an album or a playlist takes minutes); the music room "
                    "will show how it went, and music op=status reads it.")
        data = answer.get("data") or {}
        if data.get("error"):
            lines = [f"Not installed: {data['error']}"]
            if data.get("results"):
                lines.append("What there was (install one with op=install query=<its link>):")
                lines += [row_line(row) for row in data["results"][:8]]
            return "\n".join(lines)
        if data.get("op") == "get" and data.get("picked"):
            picked = data["picked"]
            said = (f"{picked.get('artist')} — {picked.get('title')}"
                    + (f" ({picked['album']})" if picked.get("album") else "")
                    + f", from {picked.get('src')}: {picked.get('link')}")
            if data.get("already"):
                return f"Already in the library: {said}"
            outcome = "Installed" if data.get("exit") == 0 else "Could not install"
            return f"{outcome} {said}\n" + clip(answer["text"].strip(), 1500)
        outcome = "Done" if data.get("exit", 0) == 0 else "It failed"
        return f"{outcome}. The music bot says:\n" + clip(answer["text"].strip(), 2500)
