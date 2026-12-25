"""Write Nextcloud tasks as mail and project changes arrive.

The private accounts file has nextcloud (base_url, user, password), matrix (url,
me, bot, mailboxes mapping aliases to addresses), github (token, owners)
and gitlab (host, token). The Matrix session is a separate JSON credential.
"""

import asyncio
from functools import partial
import json
import logging
import os
from pathlib import Path
import re
import socket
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
        self.changed = asyncio.Event()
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
        # An old installation can have a stale Matrix cursor and no build
        # cursors. Start those feeds here, then catch up on later restarts.
        if self.cursor("live_start_ms") is None:
            self.save("live_start_ms", int(time.time() * 1000))
        self.live_start_ms = int(self.cursor("live_start_ms"))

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
            result = self.db.execute("""
                INSERT INTO threads VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(uid) DO UPDATE SET
                    stamp=excluded.stamp, position=excluded.position,
                    done=excluded.done, title=coalesce(excluded.title, threads.title),
                    url=coalesce(excluded.url, threads.url)
                WHERE (excluded.stamp, excluded.position) > (threads.stamp, threads.position)
            """, (uid, stamp, position, done, title, url))
        if result.rowcount:
            self.changed.set()

    def pending(self):
        return self.db.execute("SELECT * FROM threads WHERE done IS NOT NULL").fetchall()

    def applied(self, change):
        # A newer message may have arrived while Nextcloud was writing.
        with self.db:
            self.db.execute("""
                UPDATE threads SET done=NULL, title=NULL, url=NULL
                WHERE uid=:uid AND stamp=:stamp AND position=:position
            """, dict(change))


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


async def apply(cloud, folder, change, live_start_ms):
    uid = change["uid"]
    href = folder.rstrip("/") + "/" + uid + ".ics"
    obj = await cloud.calendar_object(folder, href)
    if obj is None:
        if change["title"] is None:
            return
        # An undelivered mail task can also be in the old timer's outbox.
        # Keep updates to existing tasks, but don't create a historical one.
        if change["stamp"] < live_start_ms and change["url"].startswith("https://matrix.to/#/"):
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
            await apply(cloud, folder, change, state.live_start_ms)
        except Exception as error:
            failed += 1
            warning("Task update", error)
        else:
            state.applied(change)
    return failed


async def write_tasks(cloud, name, state):
    # Create the list and drain any durable work left by the previous process.
    # Only this coroutine writes, including while the readers are catching up.
    delay = 5
    while True:
        state.changed.clear()
        try:
            failed = await flush(cloud, name, state)
        except Exception as error:
            warning("Nextcloud", error)
            failed = True
        if failed:
            try:
                await asyncio.wait_for(state.changed.wait(), delay)
            except TimeoutError:
                delay = min(300, 2 * delay)
        else:
            delay = 5
            await state.changed.wait()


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
    while True:
        try:
            token = json.loads((credentials / "session").read_text())["token"]
            chat = Reader(session, matrix["url"] + "/_matrix/client/v3", {"Authorization": "Bearer " + token})
            await mail.watch(chat, state, matrix, mailboxes)
        except Exception as error:
            warning("Mail", error)
            await asyncio.sleep(5)


async def watch_projects(site, queue, discover):
    # The authenticated listings decide what we can follow. A check hint
    # can select an existing project but never supply a request URL.
    checks = {}
    checked = set()
    queue.put_nowait(None)
    while True:
        project = await queue.get()
        try:
            if project is None:
                checks.clear()
                await discover(checks, checked)
            elif project in checks:
                await checks[project]()
                checked.add(project)
        except Exception as error:
            warning(site, error)
        finally:
            if project is None:
                checked.clear()


async def listen(sock, state, queues, gitlab_host):
    sock.setblocking(False)
    loop = asyncio.get_running_loop()
    while True:
        data = await loop.sock_recv(sock, 16384)
        try:
            event = json.loads(data)
            site = event["site"]
            if site == "all":
                for queue in queues.values():
                    queue.put_nowait(None)
                continue
            name = event["project"]
            host = event["host"]
            if site == "gitlab" and "pipeline" in event:
                projects.failed_pipeline(state, host, name, int(event["pipeline"]), event["ref"], event["url"])
            elif site == "github" and "run" in event:
                projects.failed_run(state, name, int(event["run"]))
            elif site == "github" or (site == "gitlab" and host == gitlab_host):
                queues[site].put_nowait(name.casefold())
        except (KeyError, ValueError, TypeError, AttributeError):
            log.warning("Ignored invalid project notification")


async def run(session, accounts, credentials, state, name, mailboxes, sock):
    cloud = Nextcloud(session, **accounts["nextcloud"])
    github, gitlab = accounts["github"], accounts["gitlab"]
    gh = Reader(session, "https://api.github.com", {"Authorization": "Bearer " + github["token"]})
    gl = Reader(session, "https://" + gitlab["host"] + "/api/v4", {"PRIVATE-TOKEN": gitlab["token"]})
    queues = {"github": asyncio.Queue(), "gitlab": asyncio.Queue()}
    async with asyncio.TaskGroup() as group:
        group.create_task(write_tasks(cloud, name, state))
        group.create_task(listen(sock, state, queues, gitlab["host"]))
        group.create_task(watch_projects("GitHub", queues["github"],
                                         partial(projects.github, gh, state, github["owners"])))
        group.create_task(watch_projects("GitLab", queues["gitlab"],
                                         partial(projects.gitlab, gl, state, gitlab["host"])))
        if mailboxes:
            group.create_task(read_mail(session, credentials, state, accounts["matrix"], mailboxes))


async def main():
    credentials = Path(os.environ["CREDENTIALS_DIRECTORY"])
    accounts = json.loads((credentials / "accounts").read_text())
    if os.getenv("LISTEN_PID") != str(os.getpid()) or os.getenv("LISTEN_FDS") != "1":
        raise RuntimeError("Expected the project notification socket from systemd")
    db = sqlite3.connect(Path(os.environ["STATE_DIRECTORY"]) / "social.sqlite3")
    try:
        with socket.socket(fileno=3) as sock:
            async with aiohttp.ClientSession(cookie_jar=aiohttp.DummyCookieJar()) as session:
                await run(session, accounts, credentials, State(db), os.environ["SOCIAL_LIST"],
                          json.loads(os.environ["SOCIAL_MAILBOXES"]), sock)
    finally:
        db.close()


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    try:
        raise SystemExit(asyncio.run(main()))
    except Exception as error:
        warning("Social sync", error)
        raise SystemExit(1) from None
