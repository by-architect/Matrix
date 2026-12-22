# rss-script — the Python poller behind karakeep rss (rss.nix).
#
# Reads each feed, files new entries as bookmarks tagged with the feed (and
# its group), or in the feed's own list, and remembers them in a SQLite file.
# Inside this Nix string '' is written ''' and ${ is written ''${, so the
# Python uses double quotes only.
{ pkgs }:

pkgs.writeText "karakeep_rss.py" ''
#!/usr/bin/env python3
"""Poll feeds and file their entries into Karakeep, tagged by feed.

Karakeep has its own RSS support, and this deliberately does not use it: a
Karakeep feed has a name, a url, enabled and importTags, and cannot say which
feed (or which kind of feed) an entry came from in a way that sorts. Here each
entry is filed as an ordinary bookmark tagged "<tagPrefix><feed>" and
"<tagPrefix><group>" — or put in the list "<listPrefix><feed>", as this used
to, or both, as fileInto says.
"""

import json
import logging
import os
import sqlite3
import sys
import time

import feedparser

from karakeep_client import Karakeep

log = logging.getLogger("karakeep-rss")


def open_state(path):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    db = sqlite3.connect(path)
    db.execute(
        "CREATE TABLE IF NOT EXISTS seen ("
        "  feed TEXT NOT NULL,"
        "  entry TEXT NOT NULL,"
        "  PRIMARY KEY (feed, entry))"
    )
    db.execute("CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value TEXT)")
    db.commit()
    return db


def kv_get(db, key, default=None):
    row = db.execute("SELECT value FROM kv WHERE key = ?", (key,)).fetchone()
    return row[0] if row else default


def kv_set(db, key, value):
    db.execute(
        "INSERT INTO kv (key, value) VALUES (?, ?) "
        "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        (key, str(value)),
    )
    db.commit()


def is_seen(db, feed, entry):
    row = db.execute(
        "SELECT 1 FROM seen WHERE feed = ? AND entry = ?", (feed, entry)
    ).fetchone()
    return row is not None


def mark_seen(db, feed, entry):
    db.execute(
        "INSERT OR IGNORE INTO seen (feed, entry) VALUES (?, ?)", (feed, entry)
    )
    db.commit()


def feed_is_new(db, feed):
    row = db.execute(
        "SELECT 1 FROM seen WHERE feed = ? LIMIT 1", (feed,)
    ).fetchone()
    return row is None


def entry_key(entry):
    """What makes an entry the same entry on the next poll.

    Its id when it has one, which is what the format is for; its link
    otherwise. Titles change and dates get rewritten, so neither is safe.
    """
    return entry.get("id") or entry.get("link")


def tags_for(cfg, name):
    """The tags an entry of this feed gets: the feed's, then its groups'."""
    tags = [cfg["tagPrefix"] + name]
    for group in cfg.get("groups", {}).get(name, []):
        tag = cfg["tagPrefix"] + group
        if tag not in tags:
            tags.append(tag)
    return tags


# The problem last logged for each feed. A feed that stays broken is logged
# when it breaks and when it is readable again, not on every poll (every
# feed is polled each intervalSeconds, so that was hundreds of lines a day).
broken = {}


def report(name, problem):
    if broken.get(name) != problem:
        log.error("%s: %s (logged again only when it changes)", name, problem)
    broken[name] = problem


def readable(name):
    if broken.pop(name, None) is not None:
        log.info("%s: readable again", name)


def unreadable(url, parsed):
    """Why a feed gave nothing, in words: a web page in place of a feed is
    the site (or RSSHub, which turns the site's failure into a page) saying
    no, not a broken feed."""
    status = parsed.get("status")
    kind = parsed.get("headers", {}).get("content-type", "")
    if "html" in kind:
        why = f"the server answered with a web page, not a feed (HTTP {status})"
        if ":8007/" in url:
            why += "; RSSHub could not read the site, open the url to see its error"
        return why
    if status and status >= 400:
        return f"the server answered HTTP {status}"
    return f"could not parse ({parsed.bozo_exception}); usually a one-off bad answer"


def poll(cfg, db, karakeep, name, url):
    parsed = feedparser.parse(url)

    if parsed.bozo and not parsed.entries:
        # bozo with entries is usually a mild encoding complaint and the feed
        # is still readable; bozo with nothing is a feed we could not read.
        report(name, unreadable(url, parsed))
        return
    readable(name)

    entries = parsed.entries

    # First sight of a feed takes only the newest few. Without this, adding a
    # feed dumps its entire retained history into Karakeep, which is not what
    # anyone means by "follow this".
    first_time = feed_is_new(db, name)
    if first_time:
        entries = entries[: cfg["initialItems"]]
        log.info("%s: first poll, taking %d newest", name, len(entries))

    use_tag = cfg["fileInto"] in ("tag", "both")
    use_list = cfg["fileInto"] in ("list", "both")
    tags = tags_for(cfg, name)
    list_name = cfg["listPrefix"] + name
    where = ", ".join(
        (tags if use_tag else []) + ([f"list {list_name}"] if use_list else [])
    )

    # Oldest first, so Karakeep's timeline reads in the order things were
    # published.
    for entry in reversed(entries):
        key = entry_key(entry)
        link = entry.get("link")

        if not key or not link:
            continue
        if is_seen(db, name, key):
            continue

        try:
            # Found or made before the bookmark: if the list cannot be made,
            # no bookmark is made either, and the next poll tries again.
            list_id = karakeep.list_id(list_name) if use_list else None
            # A link Karakeep already has comes back as that same bookmark,
            # so it still gets this feed's tags.
            bookmark_id = karakeep.add_link(link, entry.get("title"))
            if use_tag:
                karakeep.attach_tags(bookmark_id, tags)
            if use_list:
                karakeep.put_in_list(list_id, bookmark_id)
            mark_seen(db, name, key)
            log.info("%s -> %s", (entry.get("title") or link)[:70], where)
        except Exception as exc:
            # One entry failing must not stop the feed, and must not be marked
            # seen — the next poll should try it again.
            log.error("%s: could not file %s: %s", name, link[:70], exc)


# ------------------------------------------------------------------ lists to tags


def migrate_lists(cfg, db, karakeep):
    """Tag what the old per-feed lists hold, so the tags cover the past too.

    Every list this account owns whose name starts with listPrefix is read
    (smart lists aside), and each bookmark in it gets the tags an entry of
    that feed gets now. Lists are only read, never changed or deleted.

    Runs until it gets through once, then a note in the state file stops it.
    The note names both prefixes, so changing either runs it again. Bookmarks
    that already have every tag are skipped, which makes a retry cheap.
    """
    done_key = "migrated lists " + json.dumps([cfg["listPrefix"], cfg["tagPrefix"]])
    if kv_get(db, done_key):
        return

    prefix = cfg["listPrefix"]
    tagged = 0
    for entry in karakeep.all_lists():
        name = entry.get("name") or ""
        # A smart list is a saved search, not somewhere entries were filed; a
        # list someone shared with us holds bookmarks we may not tag.
        if (not name.startswith(prefix)
                or entry.get("type", "manual") != "manual"
                or entry.get("userRole", "owner") != "owner"):
            continue

        tags = tags_for(cfg, name[len(prefix):])
        for bookmark in karakeep.list_bookmarks(entry["id"]):
            have = {tag.get("name") for tag in bookmark.get("tags") or []}
            missing = [tag for tag in tags if tag not in have]
            if not missing:
                continue
            karakeep.attach_tags(bookmark["id"], missing)
            tagged += 1
        log.info("list %s: bookmarks tagged %s", name, ", ".join(tags))

    kv_set(db, done_key, int(time.time()))
    log.info("lists moved to tags: %d bookmarks newly tagged", tagged)


def main():
    logging.basicConfig(
        level=logging.INFO, format="%(levelname)s %(name)s: %(message)s"
    )

    with open(sys.argv[1]) as handle:
        cfg = json.load(handle)

    if not cfg["apiKey"]:
        raise SystemExit(
            "karakeep apiKey is empty — create one in Karakeep under "
            "Settings, API Keys, and set services.karakeep.apiKey to it in the host file (from the vault)"
        )

    if not cfg["feeds"]:
        raise SystemExit("no feeds configured; there is nothing to poll")

    db = open_state(cfg["statePath"])
    karakeep = Karakeep(cfg["karakeepUrl"], cfg["apiKey"], cfg["httpTimeout"])

    while True:
        if cfg.get("migrateLists"):
            try:
                migrate_lists(cfg, db, karakeep)
            except Exception as exc:
                # Most likely Karakeep is still starting. New entries are
                # still filed below, and the move is tried again next round.
                log.error("could not move lists to tags yet: %s", exc)

        for name, url in sorted(cfg["feeds"].items()):
            try:
                poll(cfg, db, karakeep, name, url)
            except Exception as exc:
                # A feed that is down, or a Karakeep that is restarting, is a
                # wait rather than a fault: the rest of the feeds are still
                # worth polling and this one is tried again next round.
                report(name, f"poll failed: {exc}")

        time.sleep(cfg["intervalSeconds"])


if __name__ == "__main__":
    main()
''
