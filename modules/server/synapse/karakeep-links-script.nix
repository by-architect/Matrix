# Matrix link collector, the program — files room links into Karakeep.
#
# How it works:
#   1. Reads new Matrix messages from Synapse's database, after its own cursor.
#   2. Bookmarks links and files, using private Nextcloud links when configured.
#   3. Tags the bookmark with the room's name, or lists it, or both (fileInto).
#   4. With migrateLists on, tags what the old per-room lists hold, once.
#
# Settings:  a JSON file written by karakeep-links.nix, given as argument 1.
# Escaping:  the Python sits in a Nix string, so '' is written ''' and ${ is
#            written ''${. The code uses double quotes to avoid both.
{ pkgs }:

pkgs.writeText "karakeep_links.py" ''
#!/usr/bin/env python3
"""Collect every link and attachment Synapse stores into Karakeep.

Read from Postgres with our own cursor, for the same reasons message-log does:
the events are already in the database, tailing has no failure mode while this
side is off, and nothing has to be reachable from Synapse. This reads only, and
keeps its cursor in its own sqlite file, so it can be stopped, moved or
restarted without touching the chat log's.

Each bookmark is tagged "<tagPrefix><room>", put in the list
"<listPrefix><room>", or both, as fileInto says. Karakeep itself does the
fetching, titling and archiving.
"""

import json
import logging
import os
import re
import sqlite3
import sys
import time

import psycopg2

from karakeep_client import Karakeep
from message_log import MXC, media_store_path, safe
from nextcloud_media import archived_link

log = logging.getLogger("karakeep-links")

# Deliberately permissive: every http(s) URL is a candidate. Deciding which
# links are "worth" keeping is the kind of filter that quietly drops the one
# you wanted — Karakeep is the place to sort them out, not this.
URL_RE = re.compile(r"https?://[^\s<>\"'\]\)]+")

MESSAGE_SQL = """
    SELECT e.stream_ordering, e.event_id, e.room_id, e.sender, ej.json,
           rss.name AS room_name, rss.canonical_alias, e.origin_server_ts
    FROM events e
    JOIN event_json ej ON ej.event_id = e.event_id
    LEFT JOIN room_stats_state rss ON rss.room_id = e.room_id
    WHERE e.type = 'm.room.message'
      AND e.rejection_reason IS NULL
"""

EVENTS_SQL = MESSAGE_SQL + """
      AND e.stream_ordering > %s
    ORDER BY e.stream_ordering
    LIMIT %s
"""

LOCAL_MEDIA_SQL = """
    SELECT media_type, upload_name
    FROM local_media_repository WHERE media_id = %s
"""

REMOTE_MEDIA_SQL = """
    SELECT media_type, upload_name, filesystem_id
    FROM remote_media_cache WHERE media_origin = %s AND media_id = %s
"""


# ------------------------------------------------------------------ cursor


def open_state(path):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    db = sqlite3.connect(path)
    db.execute("CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value TEXT)")
    db.execute("CREATE TABLE IF NOT EXISTS pending_media (ordering INTEGER PRIMARY KEY, due INTEGER)")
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


def retry_media(cfg, db, conn, karakeep, seen):
    """Re-read only failed attachments. Keep private message bodies out of state."""
    due = db.execute(
        "SELECT ordering FROM pending_media WHERE due <= ? ORDER BY due LIMIT 10",
        (int(time.time()),),
    ).fetchall()
    if not due:
        return
    with conn.cursor() as cursor:
        cursor.execute(MESSAGE_SQL + " AND e.stream_ordering = ANY(%s)", ([n for n, in due],))
        rows = {row[0]: row for row in cursor.fetchall()}
    for ordering, in due:
        row = rows.get(ordering)
        with db:
            db.execute("DELETE FROM pending_media WHERE ordering = ?", (ordering,))
            if row:
                handle_event(cfg, conn, karakeep, seen, row, db, media_only=True)


# ------------------------------------------------------------------ the run


def room_label(room_name, canonical_alias, room_id):
    """What to call the room in a tag or list name.

    Its name if it has one, then its alias, then the opaque id — which is ugly
    but unique, and better than filing several unnamed rooms together.
    """
    return room_name or canonical_alias or room_id


def room_selected(cfg, room_name, canonical_alias, room_id):
    """Whether this is one of the rooms we collect from.

    An empty list is every room, which is what this did before the option
    existed. Otherwise a room matches on any of the three things it can be
    called, so the config can name whichever of them is stable for that room.

    Filtered here rather than in the SQL on purpose. A WHERE clause would
    return short batches while a backlog of unselected events drains, and the
    loop reads a short batch as "caught up" and sleeps — so a busy homeserver
    with one selected room would crawl. Every row still moves the cursor.
    """
    wanted = cfg["rooms"]
    if not wanted:
        return True
    return any(
        name in wanted
        for name in (room_name, canonical_alias, room_id)
        if name
    )


def handle_event(cfg, conn, karakeep, seen, row, db, *, media_only=False):
    (stream_ordering, event_id, room_id, sender, raw,
     room_name, canonical_alias, timestamp) = row

    if not room_selected(cfg, room_name, canonical_alias, room_id):
        return

    event = json.loads(raw)
    content = event.get("content") or {}
    msgtype = content.get("msgtype")
    body = content.get("body")
    if not isinstance(body, str):
        body = ""

    targets = []

    # An attachment carries its mxc under `url`, or under `file` when the room
    # is encrypted — in which case the bytes on disk are ciphertext and there
    # is nothing useful to upload.
    mxc = content.get("url")
    if "file" in content:
        log.debug("skipping encrypted attachment in %s", room_id)
    elif (isinstance(mxc, str) and MXC.fullmatch(mxc)
          and msgtype in ("m.image", "m.video", "m.audio", "m.file")):
        targets.append(("media", mxc))

    if not media_only:
        for url in URL_RE.findall(body):
            targets.append(("link", url))

    if not targets:
        return

    label = room_label(room_name, canonical_alias, room_id)
    tag_name = cfg["tagPrefix"] + label
    list_name = cfg["listPrefix"] + label
    use_tag = cfg["fileInto"] in ("tag", "both")
    use_list = cfg["fileInto"] in ("list", "both")
    where = " and ".join(
        ([f"tag {tag_name}"] if use_tag else [])
        + ([f"list {list_name}"] if use_list else [])
    )

    for kind, value in targets:
        key = f"{event_id}:{value}"
        if key in seen:
            continue

        try:
            # Found or made before the bookmark, as it always was: if the list
            # cannot be made, no bookmark is made either.
            list_id = karakeep.list_id(list_name) if use_list else None

            if kind == "link":
                # A link Karakeep already has comes back as that same
                # bookmark, so it still gets this room's tag below.
                bookmark_id = karakeep.add_link(value)
            elif cfg.get("nextcloudUrl"):
                url, upload_name, fallback = archived_link(
                    cfg, conn, content, event_id, room_id, room_name, timestamp
                )
                name, note = attachment_text(content.get("filename"), upload_name, body)
                title = name or body.strip()
                # A malformed filename must not make this retry forever.
                if not title or len(title.encode("utf-16-le")) > 2_000:
                    title = fallback
                bookmark_id = karakeep.add_link(url, title=title, note=note)
            else:
                bookmark_id = handle_media(
                    cfg, conn, karakeep, value, content.get("filename"), body
                )
                if bookmark_id is None:
                    continue

            if use_tag:
                karakeep.attach_tags(bookmark_id, [tag_name])
            if use_list:
                karakeep.put_in_list(list_id, bookmark_id)
            seen.add(key)
            log.info("%s -> %s", kind, where)
        except Exception as exc:
            if kind == "media" and cfg.get("nextcloudUrl"):
                # A delayed download, index or server must not lose the file,
                # block later links or cause a direct upload on the next pass.
                db.execute("INSERT OR REPLACE INTO pending_media VALUES (?, ?)",
                           (stream_ordering, int(time.time()) + cfg["intervalSeconds"]))
                log.warning("will retry Nextcloud attachment (%s)", type(exc).__name__)
            else:
                log.error("could not file %s (%s)", kind, type(exc).__name__)


def attachment_text(filename, upload_name, body):
    """Matrix puts the caption in body. Some bridges name only the upload."""
    if not isinstance(filename, str) or not filename.strip():
        filename = upload_name
    caption = body.strip()
    note = caption if filename and caption and caption != filename.strip() else None
    return filename, note


def handle_media(cfg, conn, karakeep, mxc, filename, body):
    match = MXC.match(mxc)
    if not match:
        return None
    server, media_id = match.group(1), match.group(2)

    with conn.cursor() as cursor:
        if server in cfg["localServers"]:
            cursor.execute(LOCAL_MEDIA_SQL, (media_id,))
            row = cursor.fetchone()
            filesystem_id = None
        else:
            cursor.execute(REMOTE_MEDIA_SQL, (server, media_id))
            row = cursor.fetchone()
            filesystem_id = row[2] if row else None

    if not row:
        log.warning("no media row for %s", mxc)
        return None

    media_type, upload_name = row[0], row[1]
    path = media_store_path(
        cfg["mediaStore"], server, media_id, cfg["localServers"], filesystem_id
    )
    if not path or not os.path.exists(path):
        log.warning("media missing on disk for %s", mxc)
        return None

    note = None
    if media_type and media_type.startswith("image/"):
        filename, note = attachment_text(filename, upload_name, body)
        upload_name = upload_name or filename

    return karakeep.add_asset(path, safe(upload_name, "attachment"), media_type, note=note)


# ------------------------------------------------------------------ lists to tags


def migrate_lists(cfg, db, karakeep):
    """Tag what the old per-room lists hold, so the tags cover the past too.

    Every list this account owns whose name starts with listPrefix is read
    (smart lists aside), and each bookmark in it gets tagPrefix plus the rest
    of the list's name. Lists are only read, never changed or deleted.

    Runs until it gets through once, then a note in the state file stops it.
    The note names both prefixes, so changing either runs it again. Bookmarks
    that already have the tag are skipped, which makes a retry cheap.
    """
    done_key = "migrated lists " + json.dumps([cfg["listPrefix"], cfg["tagPrefix"]])
    if kv_get(db, done_key):
        return

    prefix = cfg["listPrefix"]
    tagged = 0
    for entry in karakeep.all_lists():
        name = entry.get("name") or ""
        # A smart list is a saved search, not somewhere links were filed; a
        # list someone shared with us holds bookmarks we may not tag.
        if (not name.startswith(prefix)
                or entry.get("type", "manual") != "manual"
                or entry.get("userRole", "owner") != "owner"):
            continue

        tag_name = cfg["tagPrefix"] + name[len(prefix):]
        for bookmark in karakeep.list_bookmarks(entry["id"]):
            if any(tag.get("name") == tag_name for tag in bookmark.get("tags") or []):
                continue
            karakeep.attach_tags(bookmark["id"], [tag_name])
            tagged += 1
        log.info("list %s: bookmarks tagged %s", name, tag_name)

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

    db = open_state(cfg["statePath"])
    karakeep = Karakeep(cfg["karakeepUrl"], cfg["apiKey"], cfg["httpTimeout"])
    seen = set()

    while True:
        if cfg["migrateLists"]:
            try:
                migrate_lists(cfg, db, karakeep)
            except Exception as exc:
                # Most likely Karakeep is still starting. New links are still
                # collected below, and the move is tried again next round.
                log.error("could not move lists to tags yet: %s", exc)

        cursor_value = int(kv_get(db, "stream_ordering", 0))

        try:
            conn = psycopg2.connect(**cfg["database"])
        except Exception as exc:
            log.error("database unavailable: %s", exc)
            time.sleep(cfg["intervalSeconds"])
            continue

        # Bound before the try: a failed query must not leave the batch-size
        # check below reading an unassigned name.
        rows = []

        try:
            with conn.cursor() as cursor:
                cursor.execute(EVENTS_SQL, (cursor_value, cfg["batchSize"]))
                rows = cursor.fetchall()

            for row in rows:
                handle_event(cfg, conn, karakeep, seen, row, db)
                # After each event, not after the batch: a crash should cost
                # at most a repeat of one event, and Karakeep de-duplicates
                # links by URL anyway.
                kv_set(db, "stream_ordering", row[0])
            if cfg.get("nextcloudUrl"):
                retry_media(cfg, db, conn, karakeep, seen)
        except Exception as exc:
            log.error("batch failed: %s", exc)
        finally:
            conn.close()

        # A full batch means there is more waiting; only idle when caught up.
        if len(rows) < cfg["batchSize"]:
            time.sleep(cfg["intervalSeconds"])


if __name__ == "__main__":
    main()
''
