# rss-bridge-script — the Python program behind rss.nix.
#
# Logs in as a normal Matrix user, makes one room per feed ("Rss: <name>")
# and posts the items it has not posted before.
# Inside this Nix string, '' is written ''' and ${ is written ''${.
{ pkgs }:

pkgs.writeText "bridge.py" ''
#!/usr/bin/env python3
"""Post RSS and Atom feeds into Matrix, one room per feed.

One-directional, so unlike the SMS bridge there is no /sync loop: nothing said
in an RSS room means anything, and reading the timeline back would only cost
requests. The bridge logs in, makes sure a room exists per feed, and posts
what it has not posted before.

Rooms are named `Rss: <name>`, where the name is the key in its `feeds` rather
than whatever the feed calls itself — a feed's own title changes under you,
and the room it maps to should not.
"""

import argparse
import asyncio
import calendar
import hashlib
import json
import logging
import os
import sqlite3
import sys
import time

from html.parser import HTMLParser

import aiohttp
import feedparser

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from matrix_client import Matrix

log = logging.getLogger("rss-bridge")


# --------------------------------------------------------------------------- state


def open_state(path):
    db = sqlite3.connect(path)
    db.executescript(
        """
        CREATE TABLE IF NOT EXISTS feeds (
            name    TEXT PRIMARY KEY,
            room_id TEXT NOT NULL
        );

        -- One row per entry ever posted. Feeds re-serve their whole current
        -- contents on every fetch, so this is what makes a poll idempotent
        -- rather than a re-post of everything.
        CREATE TABLE IF NOT EXISTS seen (
            feed     TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            at       INTEGER NOT NULL,
            PRIMARY KEY (feed, entry_id)
        );
        """
    )
    db.commit()
    return db


def entry_id(entry):
    """A stable identity for an entry.

    `id`/`guid` is what the format provides for exactly this and is used when
    present. Plenty of feeds omit it, so the link is the next best thing, and
    a hash of title plus date is the last resort — deliberately not the
    summary, which some feeds rewrite (ad slots, view counters) between
    fetches and which would then read as a new entry every poll.
    """
    for key in ("id", "guid"):
        value = entry.get(key)
        if value:
            return str(value)

    link = entry.get("link")
    if link:
        return link

    basis = f"{entry.get('title', ''')}\x00{entry.get('published', ''')}"
    return "sha1:" + hashlib.sha1(basis.encode("utf-8", "replace")).hexdigest()


def entry_timestamp(entry):
    """Publication time in milliseconds, or None to let the server decide."""
    for key in ("published_parsed", "updated_parsed"):
        parsed = entry.get(key)
        if parsed:
            try:
                return calendar.timegm(parsed) * 1000
            except Exception:
                pass
    return None


class TextExtractor(HTMLParser):
    """Plain text and the first image out of a fragment of feed HTML.

    A parser rather than a regular expression because feed HTML is written by
    everyone and is frequently malformed; a regex that looks right against one
    feed quietly mangles the next.
    """

    SKIP = {"script", "style"}

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.parts = []
        self.image = None
        self._skipping = 0

    def handle_starttag(self, tag, attrs):
        if tag in self.SKIP:
            self._skipping += 1
        if tag == "img" and self.image is None:
            attributes = dict(attrs)
            self.image = attributes.get("src") or attributes.get("data-src")
        if tag in ("p", "br", "div", "li"):
            self.parts.append("\n")

    def handle_endtag(self, tag):
        if tag in self.SKIP and self._skipping:
            self._skipping -= 1

    def handle_data(self, data):
        if not self._skipping:
            self.parts.append(data)

    @property
    def text(self):
        joined = "".join(self.parts)
        # Collapse the whitespace feed HTML is full of, without losing
        # paragraph breaks entirely.
        lines = [" ".join(line.split()) for line in joined.splitlines()]
        return "\n".join(line for line in lines if line).strip()


def entry_html(entry):
    """The richest body the entry offers."""
    contents = entry.get("content") or []
    for item in contents:
        value = item.get("value")
        if value:
            return value
    return entry.get("summary") or ""


def entry_summary(entry, limit):
    if limit <= 0:
        return ""
    parser = TextExtractor()
    try:
        parser.feed(entry_html(entry))
    except Exception:
        return ""
    text = parser.text
    if len(text) > limit:
        # Cut on a word boundary so the excerpt does not end mid-word.
        text = text[:limit].rsplit(" ", 1)[0] + "…"
    return text


def entry_image(entry):
    """A representative image URL, or None.

    Checked in order of how deliberate the choice is: media:thumbnail and
    media:content are the feed explicitly nominating an image, an enclosure is
    an attachment that happens to be one, and the first <img> in the body is a
    guess.
    """
    # Feeds commonly offer the same image at several sizes; take the biggest
    # declared one, since the first listed is usually a tiny thumbnail.
    candidates = []
    for key in ("media_thumbnail", "media_content"):
        for item in entry.get(key) or []:
            url = item.get("url")
            if not url or not str(item.get("type", "image")).startswith("image"):
                continue
            try:
                width = int(item.get("width") or 0)
            except (TypeError, ValueError):
                width = 0
            candidates.append((width, url))

    if candidates:
        return max(candidates, key=lambda c: c[0])[1]

    for item in entry.get("enclosures") or []:
        if str(item.get("type", "")).startswith("image") and item.get("href"):
            return item["href"]

    parser = TextExtractor()
    try:
        parser.feed(entry_html(entry))
    except Exception:
        return None
    return parser.image


# --------------------------------------------------------------------------- bridge


class RssBridge:
    def __init__(self, cfg, db, matrix, session):
        self.cfg = cfg
        self.db = db
        self.matrix = matrix
        self.session = session

    async def room_for(self, name):
        row = self.db.execute(
            "SELECT room_id FROM feeds WHERE name = ?", (name,)
        ).fetchone()
        if row:
            return row[0]

        room_id = await self.matrix.create_room(f"Rss: {name}", self.cfg["owners"])
        self.db.execute(
            "INSERT INTO feeds (name, room_id) VALUES (?, ?)", (name, room_id)
        )
        self.db.commit()
        log.info("created %s for feed %r", room_id, name)
        return room_id

    async def promote_owners(self):
        """Make sure the owners are administrators in rooms already created.

        The bridge creates the room, so it holds power level 100 and everyone
        else starts at 0 — unable to rename the room or change any setting.
        New rooms get this at creation; this repairs any made before.
        """
        fixed = 0
        for (room_id,) in self.db.execute("SELECT room_id FROM feeds").fetchall():
            try:
                levels = await self.matrix.get_power_levels(room_id)
                users = levels.setdefault("users", {})
                if all(users.get(owner) == 100 for owner in self.cfg["owners"]):
                    continue
                for owner in self.cfg["owners"]:
                    users[owner] = 100
                await self.matrix.set_power_levels(room_id, levels)
                fixed += 1
            except Exception as exc:
                log.error("could not set power levels in %s: %s", room_id, exc)
        if fixed:
            log.info("promoted owners to admin in %d existing room(s)", fixed)

    async def fetch(self, url):
        # Parsed from bytes fetched here rather than by handing feedparser the
        # URL: feedparser would do its own blocking fetch, which stalls every
        # other feed in the event loop.
        timeout = aiohttp.ClientTimeout(total=self.cfg["fetchTimeout"])
        async with self.session.get(url, timeout=timeout) as response:
            response.raise_for_status()
            raw = await response.read()
        return feedparser.parse(raw)

    async def poll_feed(self, name, url):
        parsed = await self.fetch(url)

        if parsed.bozo and not parsed.entries:
            raise RuntimeError(f"could not parse: {parsed.bozo_exception}")

        # Oldest first, so a room reads in the order things happened.
        entries = list(reversed(parsed.entries))

        known = {
            row[0] for row in
            self.db.execute("SELECT entry_id FROM seen WHERE feed = ?", (name,))
        }
        fresh = [e for e in entries if entry_id(e) not in known]
        if not fresh:
            return 0

        if not known:
            # A feed's current contents are its latest N items rather than a
            # history, but posting all of them into a brand new room is still
            # a wall of text across every feed at once. Keep the most recent
            # few so the room is visibly working, and record the rest as seen.
            keep = self.cfg["initialItems"]
            skipped = fresh[:-keep] if keep else fresh
            fresh = fresh[-keep:] if keep else []

            for entry in skipped:
                self.mark_seen(name, entry)
            if skipped:
                log.info("%s: first run, recorded %d existing item(s) without posting",
                         name, len(skipped))

        room_id = await self.room_for(name)
        posted = 0
        for entry in fresh:
            await self.post(room_id, name, entry)
            self.mark_seen(name, entry)
            posted += 1

        return posted

    def mark_seen(self, name, entry):
        self.db.execute(
            "INSERT OR REPLACE INTO seen (feed, entry_id, at) VALUES (?, ?, ?)",
            (name, entry_id(entry), int(time.time())),
        )
        self.db.commit()

    async def post(self, room_id, name, entry):
        title = (entry.get("title") or "(untitled)").strip()
        link = entry.get("link") or ""
        summary = entry_summary(entry, self.cfg["summaryChars"])
        timestamp = entry_timestamp(entry)

        heading = (f'<b><a href="{escape_attr(link)}">{escape(title)}</a></b>'
                   if link else f"<b>{escape(title)}</b>")

        body = title
        formatted = heading
        if summary:
            body += "\n\n" + summary
            formatted += "<br/>" + escape(summary).replace("\n", "<br/>")
        if link:
            body += "\n\n" + link

        await self.matrix.send_html(room_id, body, formatted, timestamp=timestamp)

        image_url = entry_image(entry)
        if image_url:
            try:
                await self.post_image(room_id, title, image_url, timestamp)
            except Exception as exc:
                # An image is decoration; losing it must not lose the item.
                log.warning("%s: could not attach image %s: %s", name, image_url, exc)

    async def post_image(self, room_id, title, url, timestamp):
        timeout = aiohttp.ClientTimeout(total=self.cfg["fetchTimeout"])
        async with self.session.get(url, timeout=timeout) as response:
            response.raise_for_status()
            content_type = (response.headers.get("Content-Type") or "").split(";")[0]
            if not content_type.startswith("image/"):
                raise RuntimeError(f"not an image ({content_type or 'no content-type'})")

            limit = self.cfg["maxImageBytes"]
            data = await response.content.read(limit + 1)
            if len(data) > limit:
                raise RuntimeError(f"larger than {limit} bytes")

        filename = os.path.basename(url.split("?")[0]) or "image"
        mxc = await self.matrix.upload(data, content_type, filename)
        await self.matrix.send_image(
            room_id, title, mxc,
            info={"mimetype": content_type, "size": len(data)},
            timestamp=timestamp,
        )

    async def poll_once(self):
        for name, url in sorted(self.cfg["feeds"].items()):
            try:
                posted = await self.poll_feed(name, url)
                if posted:
                    log.info("%s: posted %d new item(s)", name, posted)
            except Exception as exc:
                # One broken feed must not stop the rest; it is retried on the
                # next pass anyway.
                log.error("%s: %s", name, exc)

    async def run(self):
        while True:
            await self.poll_once()
            await asyncio.sleep(self.cfg["intervalSeconds"])


def escape(text):
    return (text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;"))


def escape_attr(text):
    return escape(text).replace('"', "&quot;")


# --------------------------------------------------------------------------- main


async def run(cfg):
    db = open_state(cfg["statePath"])

    async with aiohttp.ClientSession(
        headers={"User-Agent": cfg.get("userAgent", "matrix-rss-bridge")}
    ) as session:
        matrix = await Matrix.login(
            session, cfg["homeserver"], cfg["login"], cfg["password"]
        )
        log.info("logged in as %s", matrix.user_id)
        log.info("%d feed(s): %s", len(cfg["feeds"]), ", ".join(sorted(cfg["feeds"])))

        bridge = RssBridge(cfg, db, matrix, session)
        await bridge.promote_owners()
        await bridge.run()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True)
    parser.add_argument("--once", action="store_true",
                        help="poll every feed once and exit")
    args = parser.parse_args()

    logging.basicConfig(format="%(levelname)s %(message)s", level=logging.INFO,
                        stream=sys.stdout)
    cfg = json.load(open(args.config))

    if args.once:
        async def once():
            db = open_state(cfg["statePath"])
            async with aiohttp.ClientSession() as session:
                matrix = await Matrix.login(
                    session, cfg["homeserver"], cfg["login"], cfg["password"]
                )
                bridge = RssBridge(cfg, db, matrix, session)
                await bridge.promote_owners()
                await bridge.poll_once()
        asyncio.run(once())
        return 0

    try:
        asyncio.run(run(cfg))
    except KeyboardInterrupt:
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
''
