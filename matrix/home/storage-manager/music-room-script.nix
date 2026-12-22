# music-room-script — the Matrix room bot that finds and installs music for
# what is posted to it. Returns the Python program as a store file;
# default.nix runs it.
# Inside this Nix string, '' is written ''' and ${ is written ''${, so the
# Python uses double quotes only (an empty '' would end the string).
{ pkgs }:

pkgs.writeText "music_room.py" ''
#!/usr/bin/env python3
"""Find and install music for what is posted to a Matrix room.

Runs beside `sm`, not beside Synapse. The storage manager is the thing that
knows where the music goes — it files each song into the library and knows
what is already owned, and the library's mirror carries it on to the phone —
so the bot belongs on the machine that has `sm`, and reaches the homeserver
over the tailnet. matrix-client-lib only ever dials out, which is what makes
that possible.

What a message can be:

  a Deezer or YouTube link   `sm music install` on it: a track, an album, a
                             playlist, an artist, exactly as sm does it
  search <words>             what Deezer and YouTube have (sm music search),
  search album: <words>      and what of it is already in the library
  get <artist - song>        the closest match installed: Deezer first, and
  (or just the song)         YouTube when Deezer has nothing close enough

"Closest" follows sm: a result with the same artist and the same title, as
sm compares them (accents, brackets, "feat." and "- Remastered" left out), is
the song itself; Deezer is asked first and only believed when it has that,
then YouTube under the same rule. A request that does not split into artist
and title, or that nothing matches exactly, goes by how many of its words a
result carries, against versions nobody asked for (live, remix, cover…).
Nothing near enough is installed at all: a wrong song is worse than none.

Every answer replies to the message it answers, and carries what was found
and done as data beside its text (org.matrix.agent.music), so the agent
tools, which post here as the user, can read the outcome of their request.
"""

import asyncio
import html
import json
import logging
import os
import re
import sys
import tempfile
import unicodedata
import urllib.parse

import aiohttp

from matrix_client import Matrix

log = logging.getLogger("music-room")

# Matrix rejects events over roughly 64 KiB, and sm is chatty: a playlist
# install prints a line per track. Past this the head is dropped rather than
# the tail, because the failure is usually at the end.
MAX_REPLY = 30000

DATA_KEY = "org.matrix.agent.music"
SEARCH_LIMIT = "10"


def load_state(path):
    try:
        with open(path) as handle:
            return json.load(handle)
    except (FileNotFoundError, json.JSONDecodeError):
        return {}


def save_state(path, state):
    # Written through a temporary file in the same directory and renamed, so a
    # crash mid-write cannot leave a truncated state file that loses the room
    # id and makes the next start create a second room.
    os.makedirs(os.path.dirname(path), exist_ok=True)
    handle = tempfile.NamedTemporaryFile(
        "w", dir=os.path.dirname(path), delete=False
    )
    try:
        json.dump(state, handle)
        handle.flush()
        os.fsync(handle.fileno())
    finally:
        handle.close()
    os.replace(handle.name, path)


# A shared link almost never arrives alone. Every phone share sheet wraps it in
# a sentence -- "Listen to X by Y on Deezer <link>" -- and sm takes one link as
# its entire argument, so the sentence has to come off before it is handed
# over. Without this the room answers every share with "not a Deezer or YouTube
# link" and names the whole sentence back at you.
#
# What is deliberately NOT here is any judgement about which links are worth
# trying. An earlier version of this file had a host whitelist and rejected
# link.deezer.com, a perfectly good Deezer share link, because it only allowed
# deezer.com and www.deezer.com. This finds links and stops; sm still decides
# what it accepts, and its answer is the one worth having.
LINK = re.compile(r"https?://[^\s<>\"]+", re.IGNORECASE)
HREF = re.compile(r"href=[\"\u0027]([^\"\u0027]+)[\"\u0027]", re.IGNORECASE)

# What a link picks up from the prose around it. The zero-width space is in
# here because share sheets emit them and they are not whitespace, so they ride
# along on the end of the URL and produce a 404 nothing can explain.
TRAILING = ".,;:!?)]}>\"\u2018\u2019\u201c\u201d\u200b\u0027"

SEARCH = re.compile(r"^(?:search|ara)\s+(?:(track|album|artist|playlist)\s*:\s*)?(.+)$", re.IGNORECASE | re.DOTALL)
GET = re.compile(r"^(?:get|install|indir|kur)\s+(.+)$", re.IGNORECASE | re.DOTALL)


def tidy(url):
    """A link as it survives having been written inside a sentence."""
    url = url.strip()
    while url and url[-1] in TRAILING:
        # A closing bracket with its opener inside the URL belongs to the URL.
        if url[-1] == ")" and url.count("(") >= url.count(")"):
            break
        url = url[:-1]
    return url


def find_links(content):
    """Every link in a message, in the order they were written.

    The plain body first, because that is where a pasted or shared link is.
    The HTML is read only when the body holds none: a markdown link typed as
    [Song](https://...) arrives with the title as the body and the URL only in
    formatted_body, and that message plainly means the link.
    """
    links = [tidy(found) for found in LINK.findall(content.get("body") or "")]

    if not any(links):
        formatted = content.get("formatted_body") or ""
        links = [tidy(html.unescape(found)) for found in HREF.findall(formatted)]

    seen, unique = set(), []
    for link in links:
        if link and link not in seen:
            seen.add(link)
            unique.append(link)
    return unique


# --- what counts as the same song: sm's keyify, in Python -------------------

BRACKETS = re.compile(r"\([^)]*\)|\[[^\]]*\]")
FEAT = re.compile(r"\b(feat|ft|featuring)\b\.?.*")
SUFFIX = re.compile(r"\s-\s(remaster|remastered|radio edit|single version|album version|"
                    r"mono version|stereo version|live|explicit|clean|bonus track|deluxe).*$")
NOISE = {"the", "and", "ve", "by", "song", "sarki", "sarkisi", "music", "muzik", "official",
         "video", "audio", "lyrics", "lyric", "klip", "hd", "hq", "full"}
VERSIONS = {"live", "canli", "remix", "rmx", "cover", "karaoke", "instrumental", "enstrumantal",
            "acoustic", "akustik", "sped", "slowed", "nightcore", "reverb", "mashup", "8d", "bootleg"}


def fold(text):
    text = str(text or "").replace("ı", "i").replace("İ", "i")
    text = unicodedata.normalize("NFKD", text)
    text = "".join(char for char in text if not unicodedata.combining(char)).lower()
    for old, new in (("ß", "ss"), ("æ", "ae"), ("ø", "o"), ("đ", "d"),
                     ("þ", "th"), ("ł", "l")):
        text = text.replace(old, new)
    return text


def keyify(text):
    text = SUFFIX.sub(" ", FEAT.sub(" ", BRACKETS.sub(" ", fold(text))))
    return re.sub(r"[^a-z0-9]+", "", text)


def artist_keys(text):
    names = [str(text or "")] + [part.strip() for part in re.split(r";|,\s", str(text or ""))]
    return {keyify(name) for name in names} - {""}


def words(text):
    return {word for word in re.findall(r"[a-z0-9]+", fold(text)) if word not in NOISE}


def split_request(text):
    """("artist", "title") when written as "artist - title", else None."""
    parts = re.split(r"\s+[-–—]\s+", text.strip(), maxsplit=1)
    return (parts[0], parts[1]) if len(parts) == 2 and parts[0] and parts[1] else None


def closeness(row, request):
    """0..1: how much of the request a result carries, less versions not asked for."""
    wanted = words(request)
    if not wanted:
        return 0.0
    have = words(" ".join([str(row.get("artist") or ""), str(row.get("title") or "")]))
    shared = wanted & have
    score = 0.8 * len(shared) / len(wanted) + 0.2 * (len(shared) / len(have) if have else 0)
    unasked = (have & VERSIONS) - wanted
    return max(0.0, score - 0.5 * min(len(unasked), 2))


def choose(rows, request):
    """(row, how) of the result to install, or (None, why)."""
    tracks = [row for row in rows if (row.get("kind") or "track") == "track" and row.get("link")]
    deezer = [row for row in tracks if row.get("src") == "deezer"]
    youtube = [row for row in tracks if row.get("src") == "youtube"]
    split = split_request(request)
    if split:
        artist, title = split
        # sm calls "X (Remix)" the same song as X, which is right for "do I
        # own it" and wrong for "what to install": a version nobody asked
        # for is not the song.
        unasked = lambda row: (words(row.get("title")) & VERSIONS) - words(request)
        for group in (deezer, youtube):
            for row in group:
                if (not unasked(row) and keyify(row.get("title")) == keyify(title)
                        and artist_keys(row.get("artist")) & artist_keys(artist)):
                    return row, "the same song"
    best = {}
    for source, group in (("deezer", deezer), ("youtube", youtube)):
        scored = [(closeness(row, request), -index, row) for index, row in enumerate(group)]
        best[source] = max(scored, key=lambda item: (item[0], item[1])) if scored else (0.0, 0, None)
    if best["deezer"][0] >= 0.8:
        return best["deezer"][2], "the closest on Deezer"
    if best["youtube"][0] >= 0.6:
        return best["youtube"][2], "the closest, on YouTube (Deezer had nothing close enough)"
    if best["deezer"][0] >= 0.6:
        return best["deezer"][2], "the closest on Deezer"
    return None, "nothing found is close enough to install"


def row_line(index, row):
    mark = {"installed": "in the library", "maybe": "same title, other artist in the library",
            "list": row.get("kind") or "list"}.get(row.get("state"), "new")
    seconds = int(row.get("duration") or 0)
    length = f" {seconds // 60}:{seconds % 60:02d}" if seconds else ""
    album = row.get("album")
    album = f" [{album}]" if album else ""
    source = "dz" if row.get("src") == "deezer" else "yt"
    artist, title, link = row.get("artist"), row.get("title"), row.get("link")
    return f"{index}. {source} {artist} — {title}{album}{length} ({mark})\n   {link}"


def short(row):
    return {key: row.get(key) for key in ("src", "kind", "artist", "title", "album", "duration",
                                         "link", "state")}


class MusicRoom:
    def __init__(self, matrix, config, state):
        self.matrix = matrix
        self.config = config
        self.state = state
        self.owners = set(config["owners"])
        # One sm at a time. sm writes into a staging directory and re-indexes
        # when it finishes; two concurrent runs would race over both, and the
        # second would be deciding "do I already own this" against an index
        # the first is rewriting.
        self.lock = asyncio.Lock()

    async def ensure_room(self):
        room_id = self.state.get("room_id")
        if room_id:
            await self.matrix.join(room_id)
            log.info("using existing room %s", room_id)
            return room_id

        room_id = await self.matrix.create_room(
            self.config["roomName"], sorted(self.owners)
        )
        self.state["room_id"] = room_id
        save_state(self.config["statePath"], self.state)
        log.info("created room %s", room_id)

        await self.matrix.send_text(
            room_id,
            "Paste a Deezer or YouTube link here and I will run `sm music install` on it. "
            "`search <words>` lists what there is; `get <artist - song>` (or just the song) "
            "installs the closest match, from Deezer, or YouTube when Deezer has nothing close.",
        )
        return room_id

    async def reply(self, room_id, request_id, text, data=None):
        """One answer: what sm printed (or what was found), in a code block,
        as a reply to the request, with `data` beside it for the agent."""
        text = text or "(no output)"
        if len(text) > MAX_REPLY:
            dropped = len(text) - MAX_REPLY
            text = (
                f"[{dropped} earlier characters dropped; "
                f"the whole run is in the journal]\n" + text[-MAX_REPLY:]
            )
        content = {
            "msgtype": "m.text",
            "body": text,
            "format": "org.matrix.custom.html",
            "formatted_body": f"<pre><code>{html.escape(text)}</code></pre>",
        }
        if request_id:
            content["m.relates_to"] = {"m.in_reply_to": {"event_id": request_id}}
        if data is not None:
            content[DATA_KEY] = data
        await self.matrix._request(
            "PUT",
            f"rooms/{urllib.parse.quote(room_id)}/send/m.room.message/{self.matrix.next_txn()}",
            json_body=content,
        )

    async def sm(self, arguments, timeout):
        """(exit status, stdout, stderr) of one sm run; status None on a timeout."""
        argv = self.config["smCommand"] + arguments
        log.info("running: %s", " ".join(argv))
        process = await asyncio.create_subprocess_exec(
            *argv, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
        )
        try:
            out, err = await asyncio.wait_for(process.communicate(), timeout=timeout)
        except asyncio.TimeoutError:
            process.kill()
            await process.wait()
            return None, "", ""
        return process.returncode, out.decode("utf-8", "replace"), err.decode("utf-8", "replace")

    def tail(self, output):
        # replyLines = 0 means the whole thing; anything else keeps that
        # many trailing lines, for when the room is read on a phone.
        output = output.strip()
        limit = self.config["replyLines"]
        if limit > 0:
            output = "\n".join(output.splitlines()[-limit:])
        return output

    async def install(self, room_id, request_id, argument, picked=None, how=None):
        async with self.lock:
            code, out, err = await self.sm(["music", "install", argument], self.config["installTimeout"])
        if code is None:
            # sm printed nothing conclusive because it was killed, so this
            # one line is ours; there is no output to pass on.
            seconds = self.config["installTimeout"]
            text = f"killed after {seconds}s: {argument}"
            await self.reply(room_id, request_id, text, {"op": "get" if picked else "install",
                                                         "link": argument, "exit": None,
                                                         "error": "it took too long and was stopped"})
            return
        output = self.tail((out + ("\n" + err if err.strip() else "")))
        data = {"op": "get" if picked else "install", "link": argument, "exit": code}
        if picked:
            data["picked"] = short(picked)
            data["how"] = how
            artist, title, source = picked.get("artist"), picked.get("title"), picked.get("src")
            output = f"Picked {how}: {artist} — {title} ({source})\n{argument}\n\n{output}"
        await self.reply(room_id, request_id, output, data)

    async def search_rows(self, request, kind="track"):
        """(rows, problem) from sm music search --json."""
        async with self.lock:
            code, out, err = await self.sm(["music", "search", "--json", "--limit", SEARCH_LIMIT,
                                            "--source", "both", "--type", kind, "--", request], 150)
        if code is None:
            return None, "the search took too long and was stopped"
        try:
            found = json.loads(out[out.find("{"):]) if "{" in out else None
        except ValueError:
            found = None
        if code != 0 or found is None:
            return None, (err or out).strip()[-400:] or f"sm music search failed ({code})"
        return found.get("results") or [], None

    async def search(self, room_id, request_id, request, kind):
        rows, problem = await self.search_rows(request, kind)
        if problem:
            await self.reply(room_id, request_id, f"search failed: {problem}",
                             {"op": "search", "query": request, "error": problem})
            return
        text = "\n".join(row_line(index, row) for index, row in enumerate(rows, 1)) or f"nothing found for: {request}"
        await self.reply(room_id, request_id, text,
                         {"op": "search", "query": request, "results": [short(row) for row in rows]})

    async def get(self, room_id, request_id, request):
        rows, problem = await self.search_rows(request)
        if problem:
            await self.reply(room_id, request_id, f"search failed: {problem}",
                             {"op": "get", "query": request, "error": problem})
            return
        picked, how = choose(rows, request)
        if picked is None:
            text = f"{how}: {request}\n\n" + "\n".join(row_line(i, row) for i, row in enumerate(rows, 1))
            await self.reply(room_id, request_id, text.strip(), {
                "op": "get", "query": request, "error": how,
                "results": [short(row) for row in rows]})
            return
        if picked.get("state") == "installed":
            artist, title = picked.get("artist"), picked.get("title")
            text = f"already in the library: {artist} — {title}"
            await self.reply(room_id, request_id, text, {
                "op": "get", "query": request, "picked": short(picked), "how": how,
                "already": True, "exit": 0})
            return
        await self.install(room_id, request_id, picked["link"], picked, how)

    async def on_event(self, room_id, event):
        if event.get("type") != "m.room.message":
            return
        if room_id != self.state.get("room_id"):
            return

        sender = event.get("sender")
        # Without this the bot answers its own "installing ..." notice and
        # loops.
        if sender == self.matrix.user_id:
            return
        if sender not in self.owners:
            log.warning("ignoring message from %s", sender)
            return

        content = event.get("content") or {}
        if content.get("msgtype") != "m.text":
            return

        body = (content.get("body") or "").strip()
        if not body:
            return
        request_id = event.get("event_id")

        searched = SEARCH.match(body)
        if searched:
            await self.search(room_id, request_id, searched.group(2).strip(),
                              (searched.group(1) or "track").lower())
            return

        links = find_links(content)

        if not links:
            # Nothing link-shaped: the name of a song, to find and install.
            wanted = GET.match(body)
            await self.get(room_id, request_id, (wanted.group(1) if wanted else body).strip())
            return

        limit = self.config["maxLinks"]
        if 0 < limit < len(links):
            # One line of ours, because the alternative is a wall of installs
            # nobody asked for out of a pasted article.
            await self.matrix.send_text(
                room_id,
                f"{len(links)} links in that message; taking the first {limit}.",
            )
            links = links[:limit]

        for link in links:
            await self.install(room_id, request_id, link)

    async def run(self):
        room_id = await self.ensure_room()
        since = self.state.get("since")

        if since is None:
            # Take a token without acting on it, so whatever is already in the
            # room is not replayed as a queue of installs on first start.
            first = await self.matrix.sync(timeout_ms=0)
            since = first["next_batch"]
            self.state["since"] = since
            save_state(self.config["statePath"], self.state)
            log.info("initial sync complete; watching for new messages only")

        while True:
            try:
                data = await self.matrix.sync(since=since)
            except Exception as exc:
                log.error("sync failed: %s", exc)
                await asyncio.sleep(10)
                continue

            since = data["next_batch"]
            joined = (data.get("rooms") or {}).get("join") or {}
            for rid, room in joined.items():
                for event in ((room.get("timeline") or {}).get("events") or []):
                    try:
                        await self.on_event(rid, event)
                    except Exception as exc:
                        log.error("event in %s failed: %s", rid, exc)

            # Only after the batch is handled, so a crash re-delivers it rather
            # than dropping an install on the floor.
            self.state["since"] = since
            save_state(self.config["statePath"], self.state)


async def main():
    logging.basicConfig(
        level=logging.INFO, format="%(levelname)s %(name)s: %(message)s"
    )

    with open(sys.argv[1]) as handle:
        config = json.load(handle)

    state = load_state(config["statePath"])

    async with aiohttp.ClientSession() as session:
        matrix = await Matrix.login(
            session,
            config["homeserver"],
            config["login"],
            config["password"],
        )
        log.info("logged in as %s", matrix.user_id)
        await MusicRoom(matrix, config, state).run()


if __name__ == "__main__":
    asyncio.run(main())
''
