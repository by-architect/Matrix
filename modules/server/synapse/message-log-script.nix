# message-log-script — the Python program behind message-log.nix.
#
# Reads new messages straight from Synapse's database and appends them to a
# JSON-lines log. Attachments are copied from Synapse's media folder.
# Inside this Nix string, '' is written ''' and ${ is written ''${.
{ pkgs }:

pkgs.writeText "message-log.py" ''
#!/usr/bin/env python3
"""Write every message Synapse stores to a JSON log, read from its database.

Pull rather than push. Synapse will happily deliver events to an appservice
and queues them reliably when one is down, but an appservice has to be
*reached*, and it can deliver the same transaction twice. Reading the events
table has neither problem: the events are already there, the cursor belongs to
this reader, and being switched off for a week costs nothing but a longer
first pass.

`stream_ordering` is the cursor. It is monotonic and assigned when an event is
persisted, so resuming from the last one seen cannot skip or repeat.

Each record keeps the thirteen fields every log in this repo has, so
`matrix log` and log-reporter read it like any other, and adds the chat-specific
ones alongside — room, bridge, sender name, msgtype, reply and thread ids,
and where the attachment was saved.

Media is copied out of Synapse's own media store rather than downloaded over
HTTP: the files are already on this disk, laid out by media id, so there is no
request to authenticate and no second copy of the transfer.
"""

import argparse
import json
import os
import re
import shutil
import sqlite3
import sys
import tempfile
import time

import psycopg2


# Rooms are matched, not senders. A message you send into a WhatsApp room
# comes from your own account, so filtering on the bridge's users would keep
# only the other half of every conversation.
ROOM_SOURCE_SQL = "SELECT DISTINCT room_id FROM events WHERE sender ~ %s"

EVENTS_SQL = """
    SELECT e.stream_ordering, e.event_id, e.room_id, e.sender, e.type,
           e.origin_server_ts, ej.json,
           rss.name AS room_name, rss.canonical_alias,
           rm.display_name AS sender_name
    FROM events e
    JOIN event_json ej ON ej.event_id = e.event_id
    LEFT JOIN room_stats_state rss ON rss.room_id = e.room_id
    LEFT JOIN current_state_events cse
           ON cse.room_id = e.room_id
          AND cse.type = 'm.room.member'
          AND cse.state_key = e.sender
    LEFT JOIN room_memberships rm ON rm.event_id = cse.event_id
    WHERE e.stream_ordering > %s
      AND e.type IN ('m.room.message', 'm.room.encrypted')
      AND e.rejection_reason IS NULL
    ORDER BY e.stream_ordering
    LIMIT %s
"""

LOCAL_MEDIA_SQL = """
    SELECT media_type, media_length, upload_name
    FROM local_media_repository WHERE media_id = %s
"""

REMOTE_MEDIA_SQL = """
    SELECT media_type, media_length, upload_name, filesystem_id
    FROM remote_media_cache WHERE media_origin = %s AND media_id = %s
"""

MXC = re.compile(r"^mxc://([^/]+)/([A-Za-z0-9_-]+)$")
UNSAFE = re.compile(r"[^A-Za-z0-9._-]+")


# --------------------------------------------------------------------------- state


def open_state(path):
    db = sqlite3.connect(path)
    db.execute("CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
    db.commit()
    return db


def kv_get(db, key, default=None):
    row = db.execute("SELECT value FROM kv WHERE key = ?", (key,)).fetchone()
    return row[0] if row else default


def kv_set(db, key, value):
    db.execute("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)", (key, str(value)))
    db.commit()


# --------------------------------------------------------------------------- media


def media_store_path(store, server, media_id, local_servers, filesystem_id=None):
    """Where Synapse keeps a piece of media on disk.

    The layout is the media id fanned out two characters at a time —
    `PLjfnURc…` lives at `local_content/PL/jf/nURc…` — which is why this can
    be resolved without asking Synapse anything. Remote media is filed under
    the origin server and by its own filesystem id, which is not the media id.
    """
    ident = filesystem_id or media_id
    if len(ident) < 5:
        return None
    fan = os.path.join(ident[0:2], ident[2:4], ident[4:])

    if server in local_servers:
        return os.path.join(store, "local_content", fan)
    return os.path.join(store, "remote_content", server, fan)


def safe(text, fallback="unknown"):
    cleaned = UNSAFE.sub("_", (text or "").strip()).strip("._")
    return cleaned[:80] or fallback


def save_media(cfg, conn, content, record):
    """Copy an attachment out of the media store, and say where it went.

    Returns the destination path, or None when there is nothing to copy.
    Failures are reported by the caller rather than raised: an attachment that
    cannot be found must not cost the message it belongs to.
    """
    url = content.get("url")
    if not url:
        # An encrypted attachment carries the mxc under `file` instead. The
        # bytes are useless without the key, which lives only on the clients,
        # so it is recorded and not copied.
        encrypted_file = content.get("file") or {}
        return None, encrypted_file.get("url"), None, None, None

    match = MXC.match(url)
    if not match:
        return None, url, None, None, None
    server, media_id = match.group(1), match.group(2)

    media_type = media_length = upload_name = None
    filesystem_id = None
    with conn.cursor() as cur:
        if server in cfg["localServers"]:
            cur.execute(LOCAL_MEDIA_SQL, (media_id,))
            row = cur.fetchone()
            if row:
                media_type, media_length, upload_name = row
        else:
            cur.execute(REMOTE_MEDIA_SQL, (server, media_id))
            row = cur.fetchone()
            if row:
                media_type, media_length, upload_name, filesystem_id = row

    if not cfg.get("mediaPath"):
        return None, url, upload_name, media_type, media_length

    # Grouped by bridge and room so the tree is browsable on its own, and
    # named with the date and event id so it stays unique and sorts.
    day = time.strftime("%Y-%m-%d", time.localtime((record["epoch"] and int(record["epoch"])) or 0))
    prefix = f"{day}_{safe(record['event_id'][:12])}_"
    directory = os.path.join(cfg["mediaPath"], safe(record["bridge"]),
                             safe(record["room"] or record["room_id"]))
    name = safe(upload_name, media_id)
    # Older copies of unnamed uploads used just the media id. Preserve them,
    # but give new copies an extension so Nextcloud can select a viewer.
    legacy = not upload_name and os.path.isfile(os.path.join(directory, prefix + media_id))
    if not upload_name and not legacy:
        filename = content.get("filename")
        if isinstance(filename, str):
            name = safe(filename, media_id)
    if not legacy and "." not in name:
        name += guess_extension(media_type)
    dest = os.path.join(directory, prefix + name)
    root = os.path.realpath(cfg["mediaPath"])
    if os.path.commonpath([root, os.path.realpath(dest)]) != root:
        raise ValueError("attachment outside the media folder")

    if not os.path.isfile(dest):
        if not row:
            return None, url, upload_name, media_type, media_length
        src = media_store_path(cfg["mediaStore"], server, media_id,
                               cfg["localServers"], filesystem_id)
        if not src or not os.path.isfile(src):
            return None, url, upload_name, media_type, media_length

        # The log and Karakeep can reach this event in either order. Publish
        # only a complete file and never overwrite the other worker's copy.
        os.makedirs(directory, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=directory, prefix=".media-") as tmp:
            shutil.copy2(src, tmp.name)
            try:
                os.link(tmp.name, dest)
            except FileExistsError:
                if not os.path.isfile(dest):
                    raise
    return dest, url, upload_name, media_type, media_length


def guess_extension(media_type):
    if not media_type:
        return ""
    import mimetypes
    return mimetypes.guess_extension(media_type.split(";")[0].strip()) or ""


# --------------------------------------------------------------------------- records


def relation_of(content):
    """Reply, edit and thread ids, as Matrix models them."""
    relates = content.get("m.relates_to") or {}
    reply_to = ((relates.get("m.in_reply_to") or {}).get("event_id"))
    rel_type = relates.get("rel_type")
    return {
        "reply_to": reply_to,
        "edits": relates.get("event_id") if rel_type == "m.replace" else None,
        "thread_id": relates.get("event_id") if rel_type == "m.thread" else None,
    }


def build_record(row, sources, cfg, conn):
    (stream_ordering, event_id, room_id, sender, event_type,
     origin_server_ts, raw, room_name, canonical_alias, sender_name) = row

    try:
        parsed = json.loads(raw) if isinstance(raw, str) else raw
        content = parsed.get("content") or {}
    except (ValueError, AttributeError):
        content = {}

    encrypted = event_type == "m.room.encrypted"
    seconds = (origin_server_ts or 0) / 1000
    relation = relation_of(content)

    if encrypted:
        # Synapse never holds the plaintext of an encrypted room, whatever
        # this is configured to do. Saying so is more useful than an empty
        # field that reads like a message with no text.
        message = "<encrypted — this server cannot read it>"
    elif not cfg["includeBodies"]:
        message = f"<{len(content.get('body') or ''')} characters, bodies not logged>"
    else:
        body = content.get("body")
        message = body if isinstance(body, str) else (
            "" if body is None else json.dumps(body, ensure_ascii=False))

    record = {
        # The thirteen every log here has, so the existing readers work.
        "host": cfg["host"],
        "date": time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(seconds)),
        "service": "synapse",
        "command": ",".join(sorted(sources)),
        "status": "warn" if encrypted else "success",
        "name": room_name,
        "source": sender,
        "target": room_id,
        "total": None,
        "size": None,
        "data": None,
        "log": message,
        "epoch": str(int(seconds)),

        # And the chat-specific ones.
        "event_id": event_id,
        "bridge": ",".join(sorted(sources)),
        "room": room_name,
        "room_id": room_id,
        "room_alias": canonical_alias,
        "sender": sender,
        "sender_name": sender_name,
        "message": message,
        "msgtype": content.get("msgtype"),
        "datetime": time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(seconds)),
        "encrypted": encrypted,
        "reply_to": relation["reply_to"],
        "edits": relation["edits"],
        "thread_id": relation["thread_id"],
        "media_url": None,
        "media_name": None,
        "media_type": None,
        "media_size": None,
        "path": None,
    }

    if content.get("url") or content.get("file"):
        try:
            dest, url, name, mtype, length = save_media(cfg, conn, content, record)
            record.update({
                "path": dest, "media_url": url, "media_name": name,
                "media_type": mtype, "media_size": length,
            })
            record["size"] = length
            if dest is None and url and cfg.get("mediaPath"):
                record["status"] = "warn"
        except Exception as exc:
            record["status"] = "warn"
            record["data"] = f"media_error={exc}"

    parts = []
    if record["msgtype"]:
        parts.append(f"msgtype={record['msgtype']}")
    if record["encrypted"]:
        parts.append("encrypted=true")
    if record["edits"]:
        parts.append("edit=true")
    if record["thread_id"]:
        parts.append(f"thread={record['thread_id']}")
    if record["reply_to"]:
        parts.append(f"reply={record['reply_to']}")
    if record["path"]:
        parts.append(f"media={os.path.basename(record['path'])}")
    if parts and not record["data"]:
        record["data"] = " ".join(parts)

    return record, stream_ordering


# --------------------------------------------------------------------------- loop


def room_sources(conn, patterns, room_id=None):
    """Map room id to the source names that have posted in it.

    Recomputed each pass rather than cached: a room becomes a WhatsApp room
    the moment the bridge first speaks in it, and a stale cache would miss
    every message until something invalidated it.
    """
    mapping = {}
    with conn.cursor() as cur:
        for name, pattern in patterns.items():
            if room_id is None:
                cur.execute(ROOM_SOURCE_SQL, (pattern,))
            else:
                # A single attachment needs only its room, including messages
                # sent by the owner instead of the bridge.
                cur.execute(ROOM_SOURCE_SQL + " AND room_id = %s LIMIT 1", (pattern, room_id))
            for (matched_room,) in cur.fetchall():
                mapping.setdefault(matched_room, set()).add(name)
    return mapping


def run_once(conn, db, cfg, out):
    if not cfg["sources"]:
        return 0

    mapping = room_sources(conn, cfg["sources"])
    cursor = int(kv_get(db, "stream_ordering", "0"))

    with conn.cursor() as cur:
        cur.execute(EVENTS_SQL, (cursor, cfg["batchSize"]))
        rows = cur.fetchall()

    written = 0
    for row in rows:
        cursor = row[0]
        sources = mapping.get(row[2])
        if not sources:
            continue  # a room no configured source owns

        record, _ = build_record(row, sources, cfg, conn)
        out.write(json.dumps(record, ensure_ascii=False) + "\n")
        written += 1

    if rows:
        out.flush()
        # Advanced only after the batch is on disk, so a crash re-reads it
        # rather than skipping it. Re-reading costs a duplicate line at worst;
        # skipping loses a message.
        kv_set(db, "stream_ordering", cursor)

    return written


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True)
    parser.add_argument("--once", action="store_true")
    parser.add_argument("--from-start", action="store_true",
                        help="reset the cursor and read the whole history")
    args = parser.parse_args()

    cfg = json.load(open(args.config))
    db = open_state(cfg["statePath"])

    if args.from_start:
        kv_set(db, "stream_ordering", 0)
        print("cursor reset; the next pass starts from the first event", file=sys.stderr)

    if kv_get(db, "stream_ordering") is None:
        # A first run records the position of the newest event and logs
        # nothing before it, rather than dumping the server's whole history
        # into the file the moment this is switched on.
        with psycopg2.connect(**cfg["database"]) as conn, conn.cursor() as cur:
            cur.execute("SELECT COALESCE(MAX(stream_ordering), 0) FROM events")
            latest = cur.fetchone()[0]
        kv_set(db, "stream_ordering", latest)
        print(f"first run: starting after event {latest}; "
              f"pass --from-start to log the history too", file=sys.stderr)

    while True:
        try:
            with psycopg2.connect(**cfg["database"]) as conn:
                conn.set_session(readonly=True, autocommit=True)
                with open(cfg["logPath"], "a", encoding="utf-8") as out:
                    written = run_once(conn, db, cfg, out)
            if written:
                print(f"wrote {written} message(s)", flush=True)
        except Exception as exc:
            print(f"error: {exc}", file=sys.stderr, flush=True)

        if args.once:
            return 0
        time.sleep(cfg["intervalSeconds"])


if __name__ == "__main__":
    sys.exit(main())
''
