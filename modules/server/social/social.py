"""One pass over mail and project activity, followed by a Nextcloud Tasks sync.

The private accounts file has nextcloud (base_url, user, password), matrix (url,
me, bot, mailboxes mapping aliases to addresses), github (token, owners)
and gitlab (host, token). The Matrix session is a separate JSON credential.
"""

import asyncio
import json
import logging
import os
from pathlib import Path
import re
import sqlite3
import time
import uuid

import aiohttp

import mail
import projects
from nextcloud_api import (Nextcloud, main_component, new_calendar, new_todo, now_utc,
                           parse_ics, serialize, touch, utc_stamp, xml_safe)

log = logging.getLogger("social")


class State:
    """Keep the latest change per thread until Nextcloud acknowledges it."""

    def __init__(self, db):
        self.db = db
        db.row_factory = sqlite3.Row
        db.executescript("""
            PRAGMA secure_delete = ON;
            CREATE TABLE IF NOT EXISTS cursors (source TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS threads (
                uid TEXT PRIMARY KEY, stamp INTEGER, position INTEGER,
                done INTEGER, title TEXT, url TEXT
            );
        """)
        if self.cursor("start") is None:
            self.save("start", int(time.time()))
        self.start = int(self.cursor("start"))

    def cursor(self, source):
        row = self.db.execute("SELECT value FROM cursors WHERE source=?", (source,)).fetchone()
        return row[0] if row else None

    def save(self, source, value):
        with self.db:
            self.db.execute("INSERT OR REPLACE INTO cursors VALUES (?, ?)", (source, value))

    def record(self, key, stamp, position, done, title, url):
        # A repeat poll, delayed response or replay after a crash must never
        # reopen a task that a later reply (or a manual edit) already settled.
        uid = str(uuid.uuid5(uuid.NAMESPACE_URL, "matrix-social/" + key))
        # Preserve the incoming message if the answer is in this same
        # batch. A reply alone must never create a task.
        if done:
            title, url = None, None
        with self.db:
            self.db.execute("""
                INSERT INTO threads VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(uid) DO UPDATE SET
                    stamp=excluded.stamp, position=excluded.position,
                    done=excluded.done, title=coalesce(excluded.title, threads.title),
                    url=coalesce(excluded.url, threads.url)
                WHERE (excluded.stamp, excluded.position) > (threads.stamp, threads.position)
            """, (uid, stamp, position, done, title, url))

    def pending(self):
        return self.db.execute("SELECT * FROM threads WHERE done IS NOT NULL").fetchall()

    def applied(self, uid):
        # Only the ordering information and opaque task ID need to survive.
        with self.db:
            self.db.execute("UPDATE threads SET done=NULL, title=NULL, url=NULL WHERE uid=?", (uid,))


async def destination(cloud, name):
    calendars = await cloud.calendars()
    found = [c for c in calendars if c["name"].casefold() == name.casefold()
             and "VTODO" in c["components"]]
    if found:
        if len(found) != 1 or not found[0]["writable"]:
            raise ValueError("Ambiguous or read-only task list")
        return found[0]["href"]
    slug = re.sub("[^a-z0-9]+", "-", name.casefold()).strip("-") or "social"
    if any(c["href"].rstrip("/").endswith("/" + slug) for c in calendars):
        slug += "-tasks"
    return (await cloud.make_calendar(name, ("VTODO",), slug=slug))["href"]


async def apply(cloud, folder, change):
    uid = change["uid"]
    href = folder.rstrip("/") + "/" + uid + ".ics"
    obj = await cloud.calendar_object(folder, href)
    if obj is None:
        if change["title"] is None:
            return
        todo = new_todo(uid)
        calendar = new_calendar(todo)
        title = " ".join(xml_safe(change["title"]).split())[:350]
        todo.set_text("SUMMARY", title)
        todo.set_text("DESCRIPTION", change["url"])
        todo.set("URL", change["url"])
    else:
        calendar = parse_ics(obj["ics"])
        todo = main_component(calendar, "VTODO")
        if not todo or todo.value("UID") != uid or not obj.get("etag"):
            raise ValueError("Unexpected task or missing version")
        done = todo.value("STATUS") == "COMPLETED" or todo.get("COMPLETED") is not None
        if done == bool(change["done"]):
            return
    if change["done"]:
        todo.set("STATUS", "COMPLETED")
        todo.set("PERCENT-COMPLETE", "100")
        todo.set("COMPLETED", utc_stamp(now_utc()))
    else:
        todo.set("STATUS", "NEEDS-ACTION")
        todo.set("PERCENT-COMPLETE", "0")
        todo.remove("COMPLETED")
    touch(todo)
    await cloud.put_object(href, serialize(calendar), create=obj is None, etag=obj and obj["etag"])


def warning(source, error):
    # HTTP errors can contain a token, a private URL or a message body.
    status = getattr(error, "status", None)
    reason = f"HTTP {status}" if isinstance(status, int) else type(error).__name__
    log.warning("%s failed (%s), will retry", source, reason)


async def flush(cloud, name, state):
    folder = await destination(cloud, name)
    failed = 0
    for change in state.pending():
        try:
            await apply(cloud, folder, change)
        except Exception as error:
            failed += 1
            warning("Task update", error)
        else:
            state.applied(change["uid"])
    return failed


class Reader:
    """Read only from the configured origin. Never follow a link with a token."""

    def __init__(self, session, base, headers):
        self.session, self.base, self.headers = session, base.rstrip("/"), headers

    async def get(self, path, **params):
        async with self.session.get(self.base + path, params=params, headers=self.headers,
                                    timeout=aiohttp.ClientTimeout(total=60), allow_redirects=False) as response:
            if response.status != 200:
                raise aiohttp.ClientResponseError(response.request_info, (), status=response.status,
                                                  headers=response.headers)
            return await response.json()


async def read_mail(session, credentials, state, matrix, mailboxes):
    token = json.loads((credentials / "session").read_text())["token"]
    chat = Reader(session, matrix["url"] + "/_matrix/client/v3", {"Authorization": "Bearer " + token})
    await mail.sync(chat, state, matrix, mailboxes)


async def run(session, accounts, credentials, state, name, mailboxes):
    cloud = Nextcloud(session, **accounts["nextcloud"])
    github, gitlab = accounts["github"], accounts["gitlab"]
    gh = Reader(session, "https://api.github.com", {"Authorization": "Bearer " + github["token"]})
    gl = Reader(session, "https://" + gitlab["host"] + "/api/v4", {"PRIVATE-TOKEN": gitlab["token"]})
    sources = {
        "GitHub": projects.github(gh, state, github["owners"]),
        "GitLab": projects.gitlab(gl, state, gitlab["host"]),
    }
    if mailboxes:
        sources["Mail"] = read_mail(session, credentials, state, accounts["matrix"], mailboxes)
    # Leave time for the Nextcloud writes even if one source is stuck.
    results = await asyncio.gather(*(asyncio.wait_for(job, 900) for job in sources.values()),
                                   return_exceptions=True)
    failed = 0
    for source, result in zip(sources, results):
        if isinstance(result, Exception):
            warning(source, result)
            failed += 1
    failed += await flush(cloud, name, state)
    return int(bool(failed))


async def main():
    credentials = Path(os.environ["CREDENTIALS_DIRECTORY"])
    accounts = json.loads((credentials / "accounts").read_text())
    db = sqlite3.connect(Path(os.environ["STATE_DIRECTORY"]) / "social.sqlite3")
    try:
        async with aiohttp.ClientSession(cookie_jar=aiohttp.DummyCookieJar()) as session:
            return await run(session, accounts, credentials, State(db), os.environ["SOCIAL_LIST"],
                             json.loads(os.environ["SOCIAL_MAILBOXES"]))
    finally:
        db.close()


if __name__ == "__main__":
    try:
        raise SystemExit(asyncio.run(main()))
    except Exception as error:
        warning("Social sync", error)
        raise SystemExit(1) from None
