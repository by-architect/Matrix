"""List what still needs my answer in Nextcloud Tasks.

A message from someone else opens a task. My reply completes it, and a new
message opens it again. Failed builds and messages without a visible reply
wait to be checked by hand. Everything here follows fixed rules, without AI.

The private accounts file has nextcloud (base_url, user, password), github
(token, owners), gitlab (host, token) and mailboxes, which maps aliases to an
address, host, port, ssl and password. A mailbox with only an address is mine
but not followed. Optional are buymeacoffee (token) and matrix (url, me, bot),
which needs a separate JSON credential with the Matrix session.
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

import chat
import coffee
import mail
import projects
from nextcloud_api import (Nextcloud, main_component, new_calendar, new_todo, now_utc,
                           parse_ics, serialize, touch, utc_stamp, xml_safe)

log = logging.getLogger("social")


def identifier(key):
    # A task read back from the list already has its identifier.
    return str(key if isinstance(key, uuid.UUID) else uuid.uuid5(uuid.NAMESPACE_URL, "matrix-social/" + key))


def mail_key(address, message_id):
    # Match one delivery, not the conversation or a copy in another mailbox.
    return identifier(f"delivery/{address.casefold()}/{message_id}") if message_id else None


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
            CREATE TABLE IF NOT EXISTS mail_ids (id TEXT PRIMARY KEY, thread TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS mail_links (message TEXT PRIMARY KEY, url TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS mail_tasks (
                uid TEXT PRIMARY KEY, message TEXT, description TEXT,
                last_title TEXT, last_description TEXT, last_url TEXT
            );
            -- Discard pending work from the old room-only importer.
            UPDATE threads SET done=NULL, title=NULL, url=NULL WHERE url LIKE 'https://matrix.to/%'
                AND uid NOT IN (SELECT uid FROM mail_tasks);
        """)
        if self.cursor("start") is None:
            self.save("start", int(time.time()))
        self.start = int(self.cursor("start"))
        # Sources added after the first installation start here, then catch
        # up on later restarts.
        if self.cursor("live_start_ms") is None:
            self.save("live_start_ms", int(time.time() * 1000))
        self.live_start_ms = int(self.cursor("live_start_ms"))

    def cursor(self, source):
        row = self.db.execute("SELECT value FROM cursors WHERE source=?", (source,)).fetchone()
        return row[0] if row else None

    def save(self, source, value):
        with self.db:
            self.db.execute("INSERT OR REPLACE INTO cursors VALUES (?, ?)", (source, value))

    def conversation(self, ids):
        """The conversation these Message-IDs belong to, oldest first."""
        ids = [identifier("mail/" + ident) for ident in ids]
        known = dict(self.db.execute(
            f"SELECT id, thread FROM mail_ids WHERE id IN ({','.join('?' * len(ids))})", ids).fetchall())
        thread = next((known[ident] for ident in ids if ident in known), ids[0])
        with self.db:
            self.db.executemany("INSERT OR IGNORE INTO mail_ids VALUES (?, ?)", [(ident, thread) for ident in ids])
        return thread

    def answered(self, stamp, *headers):
        """A reply sent from Matrix, by the headers of the mail."""
        ids = mail.message_ids(*headers)
        if ids:
            self.record("mail/" + self.conversation(ids), stamp, 1, True, None, None)

    def needs_mail(self, key, stamp):
        """Skip body downloads on replay, except for old tasks missing their details."""
        row = self.db.execute("""
            SELECT stamp, position, mail_tasks.uid FROM threads LEFT JOIN mail_tasks USING (uid)
            WHERE threads.uid=?
        """, (identifier(key),)).fetchone()
        return (not row or stamp > row["stamp"]
                or (stamp == row["stamp"] and row["position"] == 0 and row["uid"] is None))

    def mail_link(self, address, message_id, url):
        # Either source can arrive first. A room event alone never opens a task.
        with self.db:
            result = self.db.execute("INSERT OR IGNORE INTO mail_links VALUES (?, ?)",
                                     (mail_key(address, message_id), url))
        if result.rowcount:
            self.changed.set()

    def known(self, key):
        return self.db.execute("SELECT 1 FROM threads WHERE uid=?", (identifier(key),)).fetchone() is not None

    def record(self, key, stamp, position, done, title, url, *, message=None, description=None):
        # A repeat poll, delayed response or replay after a crash must never
        # reopen a task that a later reply (or a manual edit) already settled.
        uid = identifier(key)
        # Preserve the incoming message if the answer is in this same
        # batch. A reply alone must never create a task.
        if done:
            title, url = None, None
        elif title is not None:
            title = " ".join(xml_safe(title).split())[:350]
        with self.db:
            result = self.db.execute("""
                INSERT INTO threads VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(uid) DO UPDATE SET
                    stamp=excluded.stamp, position=excluded.position,
                    done=excluded.done, title=coalesce(excluded.title, threads.title),
                    url=coalesce(excluded.url, threads.url)
                WHERE (excluded.stamp, excluded.position) > (threads.stamp, threads.position)
            """, (uid, stamp, position, done, title, url))
            if message is not None:
                if not result.rowcount:
                    # The last mail is unchanged. Fill in its old task without
                    # changing its status or recreating a task deleted by hand.
                    result = self.db.execute("""
                        UPDATE threads SET title=?, url=? WHERE uid=? AND stamp=? AND position=?
                        AND uid NOT IN (SELECT uid FROM mail_tasks)
                    """, (title, url, uid, stamp, position))
                if result.rowcount:
                    self.db.execute("""
                        INSERT INTO mail_tasks (uid, message, description) VALUES (?, ?, ?)
                        ON CONFLICT(uid) DO UPDATE SET message=excluded.message, description=excluded.description
                    """, (uid, mail_key(*message), xml_safe(description)))
        if result.rowcount:
            self.changed.set()

    def pending(self):
        return self.db.execute("""
            SELECT t.uid, t.stamp, t.position, t.done, t.title, coalesce(l.url, t.url) AS url,
                   m.uid IS NOT NULL AS mail, m.description, m.last_title, m.last_description, m.last_url
            FROM threads t LEFT JOIN mail_tasks m USING (uid) LEFT JOIN mail_links l USING (message)
            WHERE t.done IS NOT NULL OR m.description IS NOT NULL
               OR (l.url IS NOT NULL AND l.url IS NOT m.last_url)
        """).fetchall()

    def applied(self, change):
        # A newer message may have arrived while Nextcloud was writing.
        with self.db:
            result = self.db.execute("""
                UPDATE threads SET done=NULL, title=NULL, url=NULL
                WHERE uid=:uid AND stamp=:stamp AND position=:position
            """, dict(change))
            if change["mail"]:
                # Retain fingerprints to recognize user edits, not a copy of
                # the email. A new link or message during the write stays due.
                self.db.execute("""
                    UPDATE mail_tasks SET description=CASE WHEN ? THEN NULL ELSE description END,
                        last_title=coalesce(?, last_title), last_description=coalesce(?, last_description),
                        last_url=coalesce(?, last_url) WHERE uid=?
                """, (result.rowcount, identifier(change["title"]) if change["title"] is not None else None,
                      identifier(change["description"]) if change["description"] is not None else None,
                      change["url"], change["uid"]))


def plain(name):
    """"Response List" and "response" name the same list."""
    return re.sub(r"\s+list$", "", " ".join(name.casefold().split()))


async def destination(cloud, name, state):
    # Remember the list itself, so renaming it in Nextcloud changes nothing.
    key = "list/" + plain(name)
    lists = [c for c in await cloud.calendars() if "VTODO" in c["components"]]
    found = ([c for c in lists if c["href"] == state.cursor(key)]
             or [c for c in lists if c["name"].casefold() == name.casefold()]
             or [c for c in lists if plain(c["name"]) == plain(name)])
    if found:
        if len(found) != 1 or not found[0]["writable"]:
            raise ValueError("Ambiguous or read-only task list")
        href = found[0]["href"]
    else:
        slug = re.sub("[^a-z0-9]+", "-", name.casefold()).strip("-") or "response"
        if any(c["href"].rstrip("/").endswith("/" + slug) for c in await cloud.calendars()):
            slug += "-tasks"
        href = (await cloud.make_calendar(name, ("VTODO",), slug=slug))["href"]
    if state.cursor(key) != href:
        state.save(key, href)
    return href


async def open_tasks(cloud, name, state):
    """The unchecked tasks in the list, as (identifier, link)."""
    folder = state.cursor("list/" + plain(name))
    if not folder:
        return []  # write_tasks() is still making the list.
    found = []
    for item in await cloud.calendar_query(folder, "VTODO", open_only=True):
        todo = main_component(parse_ics(item["ics"]), "VTODO")
        try:
            uid = uuid.UUID(todo.value("UID"))
        except (AttributeError, TypeError, ValueError):
            continue  # Somebody else's task.
        if todo.value("STATUS") != "COMPLETED":
            found.append((uid, todo.value("URL") or ""))
    return found


def update_mail(todo, change, create):
    """Refresh each generated field only while the user has left it alone."""
    modified = False
    url = todo.value("URL", "")
    legacy = url.startswith(("mid:", "https://mail.google.com/mail/#search/rfc822msgid:"))
    if change["title"] is not None:
        title, body = todo.value("SUMMARY", ""), todo.value("DESCRIPTION", "")
        if change["last_title"] is None:
            # The old reader left the first subject in place on later replies.
            original_title = title == ("Mail · " + change["title"])[:350] or (
                legacy and body == url and re.fullmatch(r"Mail · (?:\S+@\S+|Unknown sender) · .+", title))
            original_body = body == (url if legacy else "")
        else:
            original_title = identifier(title) == change["last_title"]
            original_body = identifier(body) == change["last_description"]
        if (create or original_title) and title != change["title"]:
            todo.set_text("SUMMARY", change["title"])
            modified = True
        if (create or original_body) and body != change["description"]:
            todo.set_text("DESCRIPTION", change["description"])
            modified = True
    if change["url"] is not None and url != change["url"]:
        managed = url == change["last_url"] if change["last_url"] is not None else not url or legacy
        if create or managed:
            if change["url"]:
                todo.set("URL", change["url"])
            else:
                todo.remove("URL")
            modified = True
    return modified


async def apply(cloud, folder, change):
    uid = change["uid"]
    href = folder.rstrip("/") + "/" + uid + ".ics"
    obj = await cloud.calendar_object(folder, href)
    create = obj is None
    if create:
        if change["title"] is None or change["done"] is None:
            return
        todo = new_todo(uid)
        calendar = new_calendar(todo)
        if not change["mail"]:
            todo.set_text("SUMMARY", change["title"])
            if change["url"]:
                todo.set_text("DESCRIPTION", change["url"])
                todo.set("URL", change["url"])
    else:
        calendar = parse_ics(obj["ics"])
        todo = main_component(calendar, "VTODO")
        if not todo or todo.value("UID") != uid or not obj.get("etag"):
            raise ValueError("Unexpected task or missing version")
    modified = change["mail"] and update_mail(todo, change, create)
    done = todo.value("STATUS") == "COMPLETED" or todo.get("COMPLETED") is not None
    if change["done"] is None or (not create and done == bool(change["done"])):
        if not modified:
            return
    elif change["done"]:
        todo.set("STATUS", "COMPLETED")
        todo.set("PERCENT-COMPLETE", "100")
        todo.set("COMPLETED", utc_stamp(now_utc()))
    else:
        todo.set("STATUS", "NEEDS-ACTION")
        todo.set("PERCENT-COMPLETE", "0")
        todo.remove("COMPLETED")
    touch(todo)
    await cloud.put_object(href, serialize(calendar), create=create, etag=obj and obj["etag"])


def reason(error):
    # HTTP errors can contain a token, a private URL or a message body.
    status = getattr(error, "status", None)
    return f"HTTP {status}" if isinstance(status, int) else type(error).__name__


def warning(source, error):
    log.warning("%s failed (%s), will retry", source, reason(error))


async def flush(cloud, name, state):
    folder = await destination(cloud, name, state)
    failed = 0
    for change in state.pending():
        try:
            await apply(cloud, folder, change)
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
    """Read only from the configured origin. Never follow a link elsewhere with a token."""

    def __init__(self, session, base, headers):
        self.session, self.base = session, base.rstrip("/")
        self.headers = {"Accept": "application/json", "User-Agent": "matrix-social", **headers}
        self.kept = {}

    async def request(self, path, params, etag=None):
        url = self.base + path
        headers = dict(self.headers, **{"If-None-Match": etag} if etag else {})
        for _ in range(3):
            async with self.session.get(url, params=params, headers=headers,
                                        timeout=aiohttp.ClientTimeout(total=60), allow_redirects=False) as response:
                status = response.status
                if status == 200:
                    return await response.json(), response.headers.get("ETag")
                if status == 304 and etag:
                    return None, etag
                # A renamed repository moves within the same site.
                moved = response.headers.get("Location", "")
                if status in (301, 302, 307, 308) and moved.startswith(self.base + "/"):
                    url, params = moved, None
                    continue
                if status == 403 and "rate limit" in (await response.text()).casefold():
                    status = 429
                break
        raise aiohttp.ClientResponseError(response.request_info, (), status=status, headers=response.headers)

    async def get(self, path, **params):
        return (await self.request(path, params))[0]

    async def cached(self, path, keep, **params):
        """What keep() picks from the answer, and whether it changed since the last call."""
        key = (path, *sorted(params.items()))
        etag, before = self.kept.get(key, (None, None))
        data, new_etag = await self.request(path, params, etag)
        if data is None:
            return before, False
        value = keep(data)
        changed = key not in self.kept or bool(new_etag) or value != before
        self.kept[key] = new_etag, value
        return value, changed

    def forget(self, path):
        self.kept.pop((path,), None)


class Trouble:
    """Log a problem once, not on every check until it is solved."""

    def __init__(self, source):
        self.source, self.last = source, None

    def failed(self, error):
        if reason(error) != self.last:
            self.last = reason(error)
            warning(self.source, error)

    def worked(self):
        if self.last:
            self.last = None
            log.info("%s works again", self.source)


async def every(seconds, source, check, wake):
    """Check at once, then again after each interval or as soon as someone asks."""
    trouble = Trouble(source)
    while True:
        wake.clear()
        try:
            await check()
        except Exception as error:
            trouble.failed(error)
            # Asking sooner would only make the site's limit last longer.
            await asyncio.sleep(projects.retry_after(error))
        else:
            trouble.worked()
        try:
            await asyncio.wait_for(wake.wait(), seconds)
        except TimeoutError:
            pass


async def reconnect(source, follow):
    """Keep a live connection open."""
    trouble = Trouble(source)
    delay = 5
    while True:
        try:
            async for _ in follow():
                trouble.worked()
                delay = 5
        except Exception as error:
            trouble.failed(error)
        # Mail providers lock accounts that log in too often.
        await asyncio.sleep(delay)
        delay = min(600, 2 * delay)


async def matrix_mail(session, credentials, state, matrix, mailboxes):
    token = json.loads((credentials / "session").read_text())["token"]
    api = Reader(session, matrix["url"] + "/_matrix/client/v3", {"Authorization": "Bearer " + token})
    async for _ in chat.watch(api, state, matrix, mailboxes):
        yield


async def listen(sock, state, wakes, mail_wakes=()):
    sock.setblocking(False)
    loop = asyncio.get_running_loop()
    while True:
        data = await loop.sock_recv(sock, 16384)
        try:
            event = json.loads(data)
            site = event["site"]
            if site == "all":
                for wake in wakes:
                    wake.set()
                # The project watcher also sends "all" after every round.
                if event.get("rescanMail") is True:
                    for wake in mail_wakes:
                        wake.set()
            elif site == "gitlab" and "pipeline" in event:
                projects.failed_pipeline(state, event["host"], event["project"], int(event["pipeline"]),
                                         event["ref"], event["url"])
            elif site == "github" and "run" in event:
                projects.failed_run(state, event["project"], int(event["run"]))
            # The watcher also says when it looked at a project. The checks
            # here cover those, so that needs nothing more.
        except (KeyError, ValueError, TypeError, AttributeError):
            log.warning("Ignored invalid project notification")


async def run(session, accounts, credentials, state, settings, sock):
    name, seconds = settings["listName"], settings["interval"]
    cloud = Nextcloud(session, **accounts["nextcloud"])
    github, gitlab = accounts["github"], accounts["gitlab"]
    host = gitlab["host"]
    gh = Reader(session, "https://api.github.com", {"Authorization": "Bearer " + github["token"]})
    gl = Reader(session, f"https://{host}/api/v4", {"PRIVATE-TOKEN": gitlab["token"]})
    tasks = partial(open_tasks, cloud, name, state)
    checks = {
        "GitHub": partial(projects.github, gh, state, tasks),
        "GitHub builds": partial(projects.github_builds, gh, state, github["owners"]),
        "GitLab": partial(projects.gitlab, gl, state, host, tasks),
        "GitLab builds": partial(projects.gitlab_builds, gl, state, host),
    }
    if accounts.get("buymeacoffee"):
        bmc = Reader(session, "https://developers.buymeacoffee.com/api/v1",
                     {"Authorization": "Bearer " + accounts["buymeacoffee"]["token"]})
        checks["Buy Me a Coffee"] = partial(coffee.check, bmc, state)
    else:
        log.info("Buy Me a Coffee donation and membership checks are off because the accounts file has no token")
    wakes = [asyncio.Event() for _ in checks]
    mailboxes = accounts["mailboxes"]
    mine = {account["address"].casefold() for account in mailboxes.values()}
    following = mail.selected(mailboxes, settings["mailboxes"])
    mail_wakes = [asyncio.Event() for _ in following]
    matrix = accounts.get("matrix") if (credentials / "session").exists() else None
    log.info("Following %d mailbox(es)", len(following))
    async with asyncio.TaskGroup() as group:
        group.create_task(write_tasks(cloud, name, state))
        group.create_task(listen(sock, state, wakes, mail_wakes))
        for (source, check), wake in zip(checks.items(), wakes):
            group.create_task(every(seconds, source, check, wake))
        for number, (account, wake) in enumerate(zip(following.values(), mail_wakes), 1):
            group.create_task(reconnect(f"Mailbox {number}", partial(
                mail.watch, state, account, mine, settings["skipAutomaticMail"], seconds, wake=wake,
                matrix=bool(matrix))))
        if following and matrix:
            group.create_task(reconnect("Matrix mail", partial(
                matrix_mail, session, credentials, state, matrix, following)))


async def main():
    credentials = Path(os.environ["CREDENTIALS_DIRECTORY"])
    accounts = json.loads((credentials / "accounts").read_text())
    if os.getenv("LISTEN_PID") != str(os.getpid()) or os.getenv("LISTEN_FDS") != "1":
        raise RuntimeError("Expected the project notification socket from systemd")
    db = sqlite3.connect(Path(os.environ["STATE_DIRECTORY"]) / "social.sqlite3")
    try:
        with socket.socket(fileno=3) as sock:
            async with aiohttp.ClientSession(cookie_jar=aiohttp.DummyCookieJar()) as session:
                await run(session, accounts, credentials, State(db),
                          json.loads(os.environ["SOCIAL_SETTINGS"]), sock)
    finally:
        db.close()


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    try:
        raise SystemExit(asyncio.run(main()))
    except Exception as error:
        warning("Social sync", error)
        raise SystemExit(1) from None
