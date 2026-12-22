"""Private Matrix change feed and durable work queue for the OpenShell planner."""

import asyncio
from datetime import datetime
import hashlib
from html.parser import HTMLParser
import json
import logging
from pathlib import Path
import re
import sqlite3
import time
from urllib.parse import quote
import uuid

from agent_common import ToolError
from planner_cloud import PlannerCloud, validate
from shell_socket import activation_socket, serve
from tools_chat import text_of

log = logging.getLogger("agent-tools.planner")
MESSAGE_TYPES = ["m.room.message", "m.room.redaction"]
MAX_ATTEMPTS = 5


class Links(HTMLParser):
    """Matrix clients sometimes put the only copy of a URL in formatted_body."""

    def __init__(self):
        super().__init__()
        self.urls = []

    def handle_starttag(self, tag, attrs):
        url = dict(attrs).get("href")
        if tag == "a" and url and url.startswith(("https://", "http://")) and len(self.urls) < 10:
            self.urls.append(url)


def digest(*parts):
    return hashlib.sha256(json.dumps(parts, sort_keys=True).encode()).hexdigest()


def scrub(text):
    # Links can contain sign-in tokens. Also mask common one-time code formats.
    text = re.sub(r'(https?://[^\s?#]+)[?#]\S+', r'\1', text, flags=re.I)
    label = (r"(?:otp|verification code|security code|login code|one[- ]time (?:code|password)"
             r"|doğrulama kodu|güvenlik kodu|tek kullanımlık şifre)(?:nuz|niz)?")
    text = re.sub(rf"\b({label}(?: is)?[\s:.-]*)\d{{4,10}}\b", r"\1[redacted]", text, flags=re.I)
    return re.sub(rf"\b\d{{4,10}}(?= is your [^\n]{{0,40}}{label}\b)", "[redacted]", text, flags=re.I)


def message_text(content):
    """Read only embedded content. A link never starts a network request."""
    body = text_of({"type": "m.room.message", "content": content})
    lines = [body if isinstance(body, str) else ""]
    if isinstance(content.get("formatted_body"), str):
        links = Links()
        try:
            links.feed(content["formatted_body"][:32000])
        except (AssertionError, ValueError):
            pass  # Bad markup cannot block the message body or later changes.
        lines.extend(url for url in links.urls if url not in lines[0])
    for key in ("com.beeper.linkpreviews", "org.matrix.msc4095.link_previews", "m.link_previews"):
        previews = content.get(key)
        if not isinstance(previews, list):
            continue
        for preview in previews[:5]:
            if isinstance(preview, dict):
                for field in ("og:title", "og:description", "og:url", "matched_url", "title", "description", "url"):
                    text = preview.get(field)
                    if isinstance(text, str) and text not in lines:
                        lines.append(text)
    return scrub("\n".join(lines)).strip()[:12000]


class Planner:
    def __init__(self, context, config):
        self.context, self.config = context, config
        self.db = sqlite3.connect(Path(context.state_dir) / "planner.sqlite3")
        self.db.row_factory = sqlite3.Row
        self.db.executescript("""
            PRAGMA secure_delete=ON;
            CREATE TABLE IF NOT EXISTS state (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS jobs (
                source TEXT PRIMARY KEY, revision TEXT NOT NULL, payload TEXT NOT NULL,
                target TEXT, lease TEXT UNIQUE, attempts INTEGER DEFAULT 0, ready REAL DEFAULT 0
            );
        """)
        self.wake = asyncio.Event()
        self.applying = asyncio.Lock()
        self.cloud = PlannerCloud(context.shared["nextcloud_client"](), config, self)
        self.chat = context.shared["chat"]
        self.mailboxes = {name.casefold() for name in config["mailboxes"]}

    def get(self, key):
        row = self.db.execute("SELECT value FROM state WHERE key=?", (key,)).fetchone()
        return row[0] if row else None

    def save(self, key, value):
        self.db.execute("INSERT OR REPLACE INTO state VALUES (?,?)", (key, value))

    def enqueue(self, source, revision, payload, target=None):
        if self.get(source) == revision:
            return
        self.save(source, revision)
        self.db.execute("DELETE FROM jobs WHERE source=?", (source,))
        if payload:
            if payload["mode"] == "tag":
                payload = dict(payload, title=scrub(payload["title"]), notes=scrub(payload["notes"]))
            self.db.execute("INSERT INTO jobs(source,revision,payload,target) VALUES (?,?,?,?)",
                            (source, revision, json.dumps(payload), json.dumps(target)))
            self.wake.set()

    def receive(self, room_id, event):
        content = event.get("content") or {}
        if not isinstance(content, dict) or not isinstance(event.get("event_id"), str):
            return
        if event.get("type") == "m.room.redaction":
            original = event.get("redacts") or content.get("redacts")
            if isinstance(original, str):
                self.db.execute("DELETE FROM jobs WHERE source=? OR revision=?",
                                (digest(room_id, original), original))
            return
        if event.get("type") != "m.room.message":
            return
        sender = event.get("sender", "")
        if not isinstance(sender, str) or not sender or sender in self.chat.own_bots:
            return
        relates = content.get("m.relates_to") or {}
        original = event["event_id"]
        if isinstance(relates, dict) and relates.get("rel_type") == "m.replace":
            original = relates.get("event_id")
            content = content.get("m.new_content")
        if not isinstance(original, str) or not original or not isinstance(content, dict):
            return
        kind = content.get("msgtype")
        if kind not in ("m.text", "m.notice", "m.emote"):
            return
        room = self.chat.rooms.get(room_id)
        prefix = self.config.get("smsPrefix")
        domain = ":" + self.chat.config["serverName"]
        if sender == self.config["mailBot"]:
            if not room or room.name.casefold() not in self.mailboxes:
                return
            source = "mail"
        elif prefix and sender.startswith("@" + prefix) and sender.endswith(domain):
            # The SMS bridge mirrors messages sent from the phone as notices.
            if kind != "m.text" or sender == "@" + prefix + "bot" + domain:
                return
            source = "sms"
        elif room_id in self.config["linkRooms"]:
            source = "links"
        else:
            return
        key = digest(room_id, original)
        # A replacement is only valid from the original sender in the same room.
        if original != event["event_id"] and self.get("sender:" + key) != digest(sender):
            return
        self.save("sender:" + key, digest(sender))
        text = message_text(content)
        received = datetime.fromtimestamp(event["origin_server_ts"] / 1000, self.cloud.nc.zone)
        self.enqueue(key, event["event_id"], {
            "mode": "message", "source": source, "text": text,
            "received": received.isoformat(timespec="minutes"),
        } if text else None)

    async def sync(self):
        # An independent cursor on the existing Matrix login survives restarts.
        # Establish a baseline on first use without importing room history.
        await self.chat.wait()
        since = self.get("since")
        empty = {"types": []}
        timeline = {"types": MESSAGE_TYPES, "limit": 100 if since else 0}
        filters = {"presence": empty, "account_data": empty, "to_device": empty,
                   "room": {"timeline": timeline, "state": empty, "ephemeral": empty, "account_data": empty}}
        params = {"timeout": "30000" if since else "0", "filter": json.dumps(filters)}
        if since:
            params["since"] = since
        data = await self.chat.request("GET", "sync", params=params, timeout=90)
        if since:
            for room_id, changes in data.get("rooms", {}).get("join", {}).items():
                timeline = changes.get("timeline", {})
                events = timeline.get("events", [])
                token = timeline.get("prev_batch") if timeline.get("limited") else None
                # Catch up after downtime even if the sync response was capped.
                while token and token != since:
                    page = await self.chat.request("GET", f"rooms/{quote(room_id, safe='')}/messages", params={
                        "dir": "b", "from": token, "to": since, "limit": "100",
                        "filter": json.dumps({"types": MESSAGE_TYPES})})
                    events = list(reversed(page.get("chunk", []))) + events
                    if token == page.get("end"):
                        break
                    token = page.get("end")
                with self.db:
                    for event in events:
                        try:
                            self.receive(room_id, event)
                        except (TypeError, KeyError, AttributeError, ValueError, OverflowError, OSError):
                            log.warning("Skipped a malformed Matrix message")
        with self.db:
            self.save("since", data["next_batch"])

    async def claim(self):
        while True:
            now = time.time()
            row = self.db.execute("SELECT * FROM jobs WHERE ready<=? AND attempts<? ORDER BY rowid LIMIT 1",
                                  (now, MAX_ATTEMPTS)).fetchone()
            # A backlog may be waiting at boot, before the initial project lookup.
            if row and self.cloud.ready:
                lease = uuid.uuid4().hex
                with self.db:
                    self.db.execute("UPDATE jobs SET lease=?, attempts=attempts+1, ready=? WHERE source=?",
                                    (lease, now + 330, row["source"]))
                return {"lease": lease, "input": dict(json.loads(row["payload"]),
                        timezone=self.context.timezone, projects=self.cloud.projects)}
            self.wake.clear()
            try:
                await asyncio.wait_for(self.wake.wait(), 25)
            except TimeoutError:
                return None

    def active(self, row):
        return self.db.execute("SELECT 1 FROM jobs WHERE lease=? AND ready>?",
                               (row["lease"], time.time())).fetchone() is not None

    def retry(self, row):
        with self.db:
            self.db.execute("UPDATE jobs SET lease=NULL, ready=? WHERE lease=?",
                            (time.time() + 15 * 2 ** row["attempts"], row["lease"]))
        log.warning("Planner job deferred after attempt %d of %d", row["attempts"], MAX_ATTEMPTS)

    async def dispatch(self, query):
        if not isinstance(query, dict):
            raise ToolError("Invalid planner request.")
        if query == {"op": "status"}:
            return {"matrixReady": bool(self.get("since")), "listsReady": bool(self.get("lists")),
                    "projectCount": len(self.cloud.projects),
                    "pending": self.db.execute("SELECT COUNT(*) FROM jobs").fetchone()[0],
                    "failed": self.db.execute("SELECT COUNT(*) FROM jobs WHERE attempts>=? AND (lease IS NULL OR ready<=?)",
                                              (MAX_ATTEMPTS, time.time())).fetchone()[0]}
        if query == {"op": "retry_failed"}:
            with self.db:
                count = self.db.execute("UPDATE jobs SET lease=NULL, attempts=0, ready=0 "
                                        "WHERE attempts>=? AND (lease IS NULL OR ready<=?)",
                                        (MAX_ATTEMPTS, time.time())).rowcount
            self.wake.set()
            return {"retried": count}
        if query == {"op": "next"}:
            return await self.claim()
        op = query.get("op")
        if op not in ("result", "retry") or not isinstance(query.get("lease"), str):
            raise ToolError("Invalid planner request.")
        async with self.applying:
            return await self.finish(query)

    async def finish(self, query):
        row = self.db.execute("SELECT * FROM jobs WHERE lease=? AND ready>?",
                              (query["lease"], time.time())).fetchone()
        if not row:
            raise ToolError("Stale planner result.")
        if query["op"] == "retry":
            self.retry(row)
            return "deferred"
        try:
            payload = json.loads(row["payload"])
            result = validate(query.get("result"), payload, self.cloud.projects)
            await self.cloud.apply(row, result)
        except Exception as error:
            log.warning("Could not apply planner result (%s)", type(error).__name__)
            self.retry(row)
            raise ToolError("Planner result could not be applied.") from None
        with self.db:
            self.db.execute("DELETE FROM jobs WHERE lease=?", (row["lease"],))
        return "ok"


async def repeat(action, delay):
    while True:
        try:
            await action()
            if delay:
                await asyncio.sleep(delay)
        except Exception as error:
            log.warning("Planner %s unavailable (%s), retrying", action.__name__, type(error).__name__)
            await asyncio.sleep(30)


def register(registry, config, context):
    # Register no general agent tools. This socket accepts only results for
    # work handed out by the host. Open the database only when serving.
    async def run():
        planner = Planner(context, config)
        try:
            async with asyncio.TaskGroup() as group:
                group.create_task(serve(activation_socket("matrix-planner.socket"), planner.dispatch, "planner"))
                group.create_task(repeat(planner.sync, 0))
                group.create_task(repeat(planner.cloud.scan, config["intervalSeconds"]))
        finally:
            planner.db.close()

    context.background(run)
