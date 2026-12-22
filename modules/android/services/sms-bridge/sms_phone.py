#!/usr/bin/env python3
"""The phone half of the SMS bridge (modules/server/synapse/sms.nix).

Runs as root on every phone Nixup configures, as the sms-bridge service:

1. New texts are read from Android's own SMS database, read-only: SQLite's
   mode=ro takes no lock that lasts and writes nothing, not even a journal, so
   the Messages app and the telephony provider never notice. Android's tools
   for it (`content query`) need its Java runtime, which prints nothing from
   a service's view of the phone.
2. They go to the bridge over the tailnet, with the bridge's key, which keeps
   its own list of what it has: a text sent twice (an answer lost on the way)
   is posted once.
3. Texts typed in Matrix wait at the bridge until this asks for them (a long
   poll: the request stays open until there is something, or a minute has
   passed), so the bridge never has to reach the phone. They are sent by the
   phone's own SMS app: every default SMS app has a service that sends a text
   without asking (the dialer's "answer the call with a message"), which only
   the system may start, and root may. The app sends it as if typed there, so
   it is in its conversation too, and splits a long text itself.
4. A sent text shows up in the database like any other. The ones this sent
   are matched to their request and reported as done (or failed), not posted
   again; the ones typed on the phone itself are posted as yours.

Nothing from before the first start is sent: the first run only notes where
the database is. Only SMS: an MMS (pictures, group chats) is not read.
"""

import argparse
import json
import os
import re
import sqlite3
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

# The telephony provider's database. This ROM keeps the real one in the
# credential-encrypted folder (/data/user/0) and an empty one in the
# device-encrypted folder; other builds may do it the other way round, so the
# one with the most texts wins.
DATABASES = [
    "/data/user/0/com.android.providers.telephony/databases/mmssms.db",
    "/data/user_de/0/com.android.providers.telephony/databases/mmssms.db",
]

# Android's Telephony.Sms message boxes: the `type` column.
INBOX, SENT, DRAFT, OUTBOX, FAILED, QUEUED = 1, 2, 3, 4, 5, 6

# How long a text this sent may take to appear in the database, and so how
# long it is waited for, to tell it apart from one typed on the phone.
MATCH_SECONDS = 600

# What a default SMS app must answer: send the text in EXTRA_TEXT to the
# smsto: number, without showing anything (Telephony's RESPOND_VIA_MESSAGE).
RESPOND_VIA_MESSAGE = "android.intent.action.RESPOND_VIA_MESSAGE"


def log(text):
    print(text, flush=True)


def number_key(address):
    """A number as Android compares it: see numberKey in the bridge."""
    compact = re.sub(r"[^0-9A-Za-z]", "", address or "").upper()
    return compact[-10:] if re.fullmatch(r"[0-9]{11,}", compact) else compact


def query(path, sql, params=()):
    # A connection per question: nothing stays open on the provider's file
    # between them, and a moved or replaced file is simply opened anew.
    con = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=5)
    try:
        return con.execute(sql, params).fetchall()
    finally:
        con.close()


def choose_db(candidates=DATABASES):
    """The database with the most texts, and its newest text's id."""
    best, best_id = None, -1
    for path in candidates:
        if not os.path.exists(path):
            continue
        try:
            (max_id,), = query(path, "SELECT COALESCE(MAX(_id), 0) FROM sms")
        except sqlite3.Error:
            # Not readable yet: the credential-encrypted folder stays locked
            # until the phone is unlocked once after a start.
            continue
        if max_id > best_id:
            best, best_id = path, max_id
    return best, best_id


class Bridge:
    """The bridge's phone API, over plain HTTP on the tailnet."""

    def __init__(self, server, device, key):
        self.server = server.rstrip("/")
        self.device = device
        self.key = key

    def call(self, method, path, body=None, timeout=30, **params):
        query = urllib.parse.urlencode({"device": self.device, **params})
        request = urllib.request.Request(
            f"{self.server}{path}?{query}",
            method=method,
            data=None if body is None else json.dumps({"device": self.device, **body}).encode(),
            headers={"Authorization": f"Bearer {self.key}", "Content-Type": "application/json"},
        )
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return json.loads(response.read() or b"{}")


class Sent:
    """Texts this sent, until they show up in the database."""

    def __init__(self):
        self.lock = threading.Lock()
        self.items = []

    def add(self, job, address, text):
        with self.lock:
            self.items.append({"job": job, "key": number_key(address), "text": text, "at": time.time()})

    def claim(self, address, text):
        """The request a database row answers, if it is one this sent."""
        key = number_key(address)
        with self.lock:
            now = time.time()
            self.items = [i for i in self.items if now - i["at"] < MATCH_SECONDS]
            for item in self.items:
                if item["key"] == key and item["text"] == text:
                    self.items.remove(item)
                    return item["job"]
        return None


class SmsApp:
    """The default SMS app's send-without-asking service, started by root."""

    def __init__(self, am, cmd):
        self.am = am
        self.cmd = cmd
        self.component = None

    def run(self, *args):
        result = subprocess.run(args, capture_output=True, text=True, timeout=30)
        return result.returncode, (result.stdout + result.stderr).strip()

    def find(self):
        """The service of whichever app holds the SMS role now."""
        _, holders = self.run(self.cmd, "role", "get-role-holders", "android.app.role.SMS")
        package = holders.split()[0] if holders.split() else None
        if not package:
            raise RuntimeError("no default SMS app")
        _, services = self.run(self.cmd, "package", "query-services", "--user", "0", "--components",
                               "-a", RESPOND_VIA_MESSAGE, "-d", "smsto:1", "-p", package)
        for line in services.splitlines():
            if re.fullmatch(r"[\w.]+/[\w.$]+", line.strip()):
                return line.strip()
        raise RuntimeError(f"{package}, the default SMS app, has no {RESPOND_VIA_MESSAGE} service")

    def send(self, number, text):
        """Hand one text to the SMS app; returns None, or what went wrong.

        Whether it then went out shows in the database (sent or failed), which
        is matched to this request and reported.
        """
        try:
            if self.component is None:
                self.component = self.find()
            code, output = self.run(
                self.am, "startservice", "--user", "0", "-n", self.component,
                "-a", RESPOND_VIA_MESSAGE, "-d", f"smsto:{number}",
                "--es", "android.intent.extra.TEXT", text)
        except (OSError, subprocess.SubprocessError, RuntimeError) as error:
            self.component = None
            return str(error)
        if code != 0 or "Error" in output or "Starting service" not in output:
            # Asked again next time: the default SMS app may have changed.
            self.component = None
            return output[-300:] or f"am exited with {code}"
        return None


class Phone:
    def __init__(self, args):
        self.args = args
        with open(args.key_file) as fh:
            key = fh.read().strip()
        self.bridge = Bridge(args.server, args.device, key)
        self.sms_app = SmsApp(args.am, args.cmd)
        self.sent = Sent()
        self.state_path = os.path.join(args.state, "state.json")
        self.state = self.load()
        # The texts from Matrix already sent, with how it went: the bridge
        # offers one again when its answer was lost, and it must not go twice.
        self.done_path = os.path.join(args.state, "done.json")
        try:
            with open(self.done_path) as fh:
                self.done = json.load(fh)
        except (OSError, ValueError):
            self.done = {}

    # ---------------------------------------------------------------- state

    def load(self):
        try:
            with open(self.state_path) as fh:
                state = json.load(fh)
        except (OSError, ValueError):
            state = {}
        state.setdefault("db", None)
        state.setdefault("last", None)
        state.setdefault("pending", [])
        return state

    def save(self):
        temporary = self.state_path + ".tmp"
        with open(temporary, "w") as fh:
            json.dump(self.state, fh)
        os.replace(temporary, self.state_path)

    # ------------------------------------------------------------- database

    def signature(self, path):
        """Changes whenever the provider writes (the database or its journal)."""
        parts = []
        for name in (path, path + "-journal", path + "-wal"):
            try:
                info = os.stat(name)
                parts.append((info.st_mtime_ns, info.st_size))
            except OSError:
                parts.append(None)
        return tuple(parts)

    # ------------------------------------------------------- texts to Matrix

    def collect(self, path):
        """Rows to hand over: the new ones, and earlier ones still on their way out."""
        rows = query(
            path,
            "SELECT _id, address, date, type, body, sub_id FROM sms WHERE _id > ? ORDER BY _id LIMIT 200",
            (self.state["last"],),
        )
        pending = self.state["pending"]
        if pending:
            marks = ",".join("?" * len(pending))
            rows += query(
                path,
                f"SELECT _id, address, date, type, body, sub_id FROM sms WHERE _id IN ({marks})",
                pending,
            )
        return rows

    def forward(self, path):
        rows = self.collect(path)
        if not rows:
            return
        messages, last, pending = [], self.state["last"], set(self.state["pending"])
        for row_id, address, date, kind, body, sub_id in sorted(set(rows)):
            address, body = address or "", body or ""
            if kind in (OUTBOX, QUEUED):
                # Still going out; the same row becomes SENT or FAILED.
                pending.add(row_id)
            else:
                pending.discard(row_id)
                if kind == INBOX:
                    messages.append({"id": row_id, "kind": "received", "address": address,
                                     "date": date, "body": body, "sim": sub_id})
                elif kind in (SENT, FAILED):
                    job = self.sent.claim(address, body)
                    messages.append({"id": row_id, "kind": "sent" if kind == SENT else "failed",
                                     "job": job, "address": address, "date": date, "body": body,
                                     "sim": sub_id})
            if row_id > self.state["last"]:
                last = max(last, row_id)

        if messages:
            answer = self.bridge.call("POST", "/phone/v1/messages", {"messages": messages})
            accepted = set(answer.get("accepted", []))
            refused = [m["id"] for m in messages if m["id"] not in accepted]
            if refused:
                # The bridge stops at the first it could not post: from there
                # on they come again, new ones by the cursor, older ones that
                # were still going out by staying pending.
                old_last = self.state["last"]
                new = [i for i in refused if i > old_last]
                if new:
                    last = min(new) - 1
                pending |= {i for i in refused if i <= old_last}
                log(f"the bridge took {len(accepted)} of {len(messages)} texts; the rest again later")
        self.state["last"] = last
        self.state["pending"] = sorted(pending)
        self.save()

    def watch(self):
        """Hand new texts over as they come, for as long as this runs."""
        path, max_id = None, None
        seen, checked = None, 0.0
        while True:
            try:
                if path is None or time.time() - checked > 3600:
                    path, max_id = choose_db(self.args.database or DATABASES)
                    if path is None:
                        log("no SMS database readable yet (locked until the phone is unlocked?)")
                        time.sleep(30)
                        continue
                    if self.state["db"] != path or self.state["last"] is None or self.state["last"] > max_id:
                        # First start, another database, or one that was emptied:
                        # from here on, without what is already there.
                        log(f"reading {path} from text {max_id} on")
                        self.state.update(db=path, last=max_id, pending=[])
                        self.save()
                    checked = time.time()
                now = self.signature(path)
                if now != seen or int(time.time()) % 60 < self.args.poll_seconds:
                    self.forward(path)
                    seen = now
            except (urllib.error.URLError, OSError, ValueError) as error:
                log(f"could not hand texts to the bridge: {error}")
                time.sleep(15)
            except sqlite3.Error as error:
                log(f"could not read {path}: {error}")
                path = None
                time.sleep(15)
            time.sleep(self.args.poll_seconds)

    # ------------------------------------------------------ texts from Matrix

    def serve(self):
        """Send what the bridge has for this phone, for as long as this runs."""
        delay = 5
        while True:
            try:
                answer = self.bridge.call("GET", "/phone/v1/outbox", timeout=90, wait=50)
                delay = 5
            except (urllib.error.URLError, OSError, ValueError) as error:
                log(f"could not ask the bridge for texts to send: {error}")
                time.sleep(delay)
                delay = min(delay * 2, 120)
                continue
            results = []
            for job in answer.get("jobs", []):
                if job["id"] in self.done:
                    results.append({"id": job["id"], **self.done[job["id"]]})
                    continue
                error = None
                for number in job["to"]:
                    # Noted first: the database can have the row before the
                    # broadcast even returns.
                    self.sent.add(job["id"], number, job["text"])
                    error = self.sms_app.send(number, job["text"])
                    if error:
                        break
                log(f"text {job['id']}: " + (f"not sent: {error}" if error else "handed to Android"))
                self.remember(job["id"], {"ok": error is None, "error": error})
                results.append({"id": job["id"], "ok": error is None, "error": error})
            if results:
                try:
                    self.bridge.call("POST", "/phone/v1/outbox/ack", {"results": results})
                except (urllib.error.URLError, OSError, ValueError) as error:
                    log(f"could not tell the bridge what was sent: {error}")

    def remember(self, job_id, result):
        """Written before the bridge is told: a restart in between must not send it again."""
        self.done[job_id] = result
        if len(self.done) > 500:
            self.done = dict(list(self.done.items())[-200:])
        temporary = self.done_path + ".tmp"
        with open(temporary, "w") as fh:
            json.dump(self.done, fh)
        os.replace(temporary, self.done_path)

    def run(self):
        threading.Thread(target=self.serve, daemon=True).start()
        self.watch()


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--server", required=True, help="the bridge, like http://100.64.0.12:8090")
    parser.add_argument("--device", required=True, help="this phone's name")
    parser.add_argument("--key-file", required=True)
    parser.add_argument("--state", required=True, help="a folder of its own")
    parser.add_argument("--poll-seconds", type=float, default=2)
    parser.add_argument("--am", default="/system/bin/am")
    parser.add_argument("--cmd", default="/system/bin/cmd")
    parser.add_argument("--database", action="append",
                        help="read this SMS database instead of Android's (tests)")
    parser.add_argument("--check", action="store_true",
                        help="say which database would be read, and exit")
    args = parser.parse_args()

    if args.check:
        path, max_id = choose_db(args.database or DATABASES)
        try:
            app = SmsApp(args.am, args.cmd).find()
        except (OSError, subprocess.SubprocessError, RuntimeError) as error:
            app = f"none: {error}"
        print(json.dumps({"database": path, "newest": max_id, "smsApp": app}))
        return 0 if path else 1

    log(f"{args.device}: texts to and from {args.server}")
    Phone(args).run()
    return 0


if __name__ == "__main__":
    sys.exit(main())
