# log-reporter-script — the Python program behind log-reporter (./default.nix).
#
# Follows each log file from where it last stopped, keeps the matching lines
# and posts them to the log endpoint.
# Inside this Nix string, '' is written ''' and ${ is written ''${.
{ pkgs }:

pkgs.writeText "log-reporter.py" ''
#!/usr/bin/env python3
"""Tail the fleet's JSON logs and ship the interesting lines to Matrix.

Every service in this repo writes the same record — host, date, service,
command, status, name, source, target, total, size, data, log, epoch — one
JSON object per line. That uniformity is what makes filtering by field worth
having: `status` alone separates the 8000 failures you want to see from the
20000 successes you do not.

Only files are read. Anything journald knows and this repo does not — ssh
logins, systemd errors — reaches these files through the logger service, which
projects journald records into the same shape. That keeps one path from
journal to Matrix rather than two that have to agree.

Lines are posted to the log endpoint rather than to Matrix directly, so this
holds a token scoped to that service instead of Matrix credentials, and every
host ships to one place without each needing a Matrix account.

Following is done by position, remembered per file, so a restart resumes where
it stopped rather than replaying the file — which for a 13 MB log would mean
thousands of messages.
"""

import argparse
import asyncio
import datetime
import json
import logging
import os
import re
import sqlite3
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

log = logging.getLogger("log-reporter")


# --------------------------------------------------------------------------- state


def open_state(path):
    db = sqlite3.connect(path)
    db.executescript(
        """
        CREATE TABLE IF NOT EXISTS position (
            path   TEXT PRIMARY KEY,
            offset INTEGER NOT NULL,
            inode  INTEGER NOT NULL,
            at     INTEGER NOT NULL
        );
        """
    )
    db.commit()
    return db


def read_position(db, path):
    row = db.execute(
        "SELECT offset, inode FROM position WHERE path = ?", (path,)
    ).fetchone()
    return row if row else (None, None)


def write_position(db, path, offset, inode):
    db.execute(
        "INSERT OR REPLACE INTO position (path, offset, inode, at) VALUES (?, ?, ?, ?)",
        (path, offset, inode, int(time.time())),
    )
    db.commit()


# --------------------------------------------------------------------------- filtering


def as_list(value):
    if value is None:
        return []
    return value if isinstance(value, list) else [value]


def matches(record, spec):
    """True when every field in `spec` accepts the record's value.

    Fields are ANDed and the values within one field are ORed, which is the
    shape a log filter almost always wants: "status is fail or warn, and
    service is sync-backup-manager". `null` in the list matches a missing or null field,
    since these records use null for "not applicable" rather than omitting
    the key.
    """
    for field, wanted in spec.items():
        allowed = as_list(wanted)
        if not allowed:
            continue
        value = record.get(field)
        if value not in allowed and str(value) not in [str(a) for a in allowed]:
            return False
    return True


def excluded(record, spec):
    """True when any field in `spec` matches — the opposite sense of `matches`."""
    for field, unwanted in spec.items():
        allowed = as_list(unwanted)
        value = record.get(field)
        if value in allowed or str(value) in [str(a) for a in allowed]:
            return True
    return False


def render(record, template):
    """Fill `{field}` placeholders from the record.

    Missing fields become empty rather than raising: the records carry nulls
    for whatever does not apply to a given command, and a template written for
    rsync should not blow up on a line from syncthing.
    """
    out = []
    index = 0
    while index < len(template):
        char = template[index]
        if char == "{":
            close = template.find("}", index)
            if close == -1:
                out.append(char)
                index += 1
                continue
            field = template[index + 1:close]
            value = record.get(field)
            out.append("" if value is None else str(value))
            index = close + 1
        else:
            out.append(char)
            index += 1
    return "".join(out).strip()


# --------------------------------------------------------------------------- styles
#
# A style is a source's own short message, for records a template cannot say
# well: the time sits in `epoch` and the address inside `log`. Each returns
# (message, level), or None for a record of the file that is not one of its
# kind (sudo and logind lines in the login file), which is then not sent.

SSH_ACCEPTED = re.compile(r"^Accepted \S+ for (?P<user>\S+) from (?P<ip>\S+) port (?P<port>\d+)")
SSH_FAILED = re.compile(
    r"^(?:Failed \S+ for (?:invalid user )?|Invalid user )(?P<user>\S+) from (?P<ip>\S+) port (?P<port>\d+)"
)


def local_time(record, iso=None):
    """The record's moment on this machine's clock, as a datetime."""
    if iso:
        try:
            return datetime.datetime.fromisoformat(iso).astimezone()
        except ValueError:
            pass
    try:
        return datetime.datetime.fromtimestamp(int(record.get("epoch")))
    except (TypeError, ValueError):
        return datetime.datetime.now()


def data_value(record, key):
    """One `key=value` out of the record's data field."""
    match = re.search(rf"(?:^| ){re.escape(key)}=(\S+)", record.get("data") or "")
    return match.group(1) if match else None


def style_ssh(record):
    """`ssh 12:29 -> nebuchadnezzar 100.64.0.12:46176`, success or fail."""
    text = record.get("log") or ""
    for pattern, level in ((SSH_ACCEPTED, "success"), (SSH_FAILED, "error")):
        found = pattern.match(text)
        if found:
            when = local_time(record).strftime("%H:%M")
            return (f"ssh {when} -> {record.get('host')} {found['ip']}:{found['port']}", level)
    return None


def style_power(record):
    """`nebuchadnezzar 10:47 07-11-2026 boot`: each start, wake and end."""
    command, status = record.get("command"), record.get("status")
    if command == "boot" and status == "started":
        when, level, what = local_time(record, data_value(record, "booted")), "power-up", "boot"
    elif command == "wake":
        when, level, sleep = local_time(record), "power-up", data_value(record, "sleep")
        what = f"wake {sleep}" if sleep else "wake"
    elif command == "boot" and status in ("success", "fail"):
        # Written at the next start, so the time is the boot's last journal line.
        when, level = local_time(record, data_value(record, "ended")), "power-down"
        what = "shutdown" if status == "success" else "crash"
    else:
        return None
    return (f"{record.get('host')} {when:%H:%M %d-%m-%Y} {what}", level)


STYLES = {"ssh": style_ssh, "power": style_power}


def level_for(record, source):
    if source.get("level"):
        return source["level"]
    field = source.get("levelField")
    if field:
        return (source.get("levelMap") or {}).get(str(record.get(field)), "info")
    return "info"


def message_for(record, source, cfg):
    """(message, level) for a record, or None when it is not to be sent."""
    style = source.get("style")
    if style:
        return STYLES[style](record)
    message = render(record, source.get("template") or cfg["defaultTemplate"])
    return (message, level_for(record, source)) if message else None


# --------------------------------------------------------------------------- shipping


class Endpoint:
    """The log service, over plain urllib.

    Synchronous on purpose: this ships a trickle of filtered lines, and the
    delivery has to be ordered and back-pressured anyway. An async client
    would add a dependency and a failure mode for no gain.
    """

    def __init__(self, base, token, timeout):
        self.base = base.rstrip("/")
        self.token = token
        self.timeout = timeout

    def send(self, name, message, level, msgtype="m.notice", fields=None):
        body = {"message": message, "level": level, "msgtype": msgtype}
        if fields:
            body["fields"] = fields
            body["format"] = "fields"
        payload = json.dumps(body, ensure_ascii=False).encode()
        request = urllib.request.Request(
            f"{self.base}/log/{urllib.parse.quote(name)}",
            data=payload,
            headers={
                "Content-Type": "application/json",
                "Authorization": f"Bearer {self.token}",
            },
            method="POST",
        )
        with urllib.request.urlopen(request, timeout=self.timeout) as response:
            return json.loads(response.read())


# --------------------------------------------------------------------------- tailing


class Tailer:
    def __init__(self, cfg, db, endpoint):
        self.cfg = cfg
        self.db = db
        self.endpoint = endpoint
        # Last time each distinct message was sent, and how many identical
        # ones were dropped since. A sync that fails every ten seconds
        # produces the same line hundreds of times an hour, and a room full of
        # it is a room nobody reads.
        self.last_sent = {}
        self.suppressed = {}

    def open_at_position(self, source):
        path = source["path"]
        try:
            stat = os.stat(path)
        except FileNotFoundError:
            return None, None

        offset, inode = read_position(self.db, path)

        if inode is not None and inode != stat.st_ino:
            # Replaced, not appended to: a rotated or recreated file starts
            # from the beginning, since its old contents are gone.
            log.info("%s was replaced, following from the start", path)
            offset = 0
        elif offset is None:
            # Never seen. Start at the end rather than the beginning: these
            # files hold months of history and shipping it would mean
            # thousands of messages the moment the service starts.
            offset = stat.st_size
            log.info("%s: starting at the end (%d bytes already there)", path, offset)
        elif offset > stat.st_size:
            # Shorter than last time, so it was truncated in place.
            log.info("%s was truncated, following from the start", path)
            offset = 0

        handle = open(path, "r", encoding="utf-8", errors="replace")
        handle.seek(offset)
        return handle, stat.st_ino

    def process(self, source):
        handle, inode = self.open_at_position(source)
        if handle is None:
            return 0

        sent = 0
        with handle:
            # Recorded before reading anything, because a pass that finds no
            # new lines still has to remember where it got to. Without this
            # the position is only ever written when a line is read, so a
            # first pass over an idle file stores nothing and the next pass
            # starts at the end again — skipping everything written in
            # between.
            write_position(self.db, source["path"], handle.tell(), inode)

            while True:
                position = handle.tell()
                line = handle.readline()
                if not line:
                    break
                if not line.endswith("\n"):
                    # A partial line: the writer is midway through it. Rewind
                    # so the whole line is read next pass rather than being
                    # parsed and dropped as malformed.
                    handle.seek(position)
                    break

                line = line.strip()
                if line:
                    try:
                        if self.handle_line(source, line):
                            sent += 1
                    except Exception as exc:
                        log.error("%s: %s", source["name"], exc)
                        # Do not advance past a line the endpoint refused;
                        # retry it next pass instead of losing it.
                        handle.seek(position)
                        break

                write_position(self.db, source["path"], handle.tell(), inode)

            # And again at the end: the loop may have broken out on a partial
            # line or a refused send, both of which rewind, and the stored
            # position has to agree with where reading will resume.
            write_position(self.db, source["path"], handle.tell(), inode)

        return sent

    def handle_line(self, source, line):
        try:
            record = json.loads(line)
        except ValueError:
            return False
        if not isinstance(record, dict):
            return False
        return self.emit(source, record)

    def emit(self, source, record):
        if not matches(record, source.get("match") or {}):
            return False
        if excluded(record, source.get("exclude") or {}):
            return False

        styled = message_for(record, source, self.cfg)
        if not styled:
            return False
        message, level = styled

        window = self.cfg.get("dedupeSeconds", 0)
        key = (source["name"], message)
        now = time.time()

        if window:
            last = self.last_sent.get(key)
            if last is not None and now - last < window:
                self.suppressed[key] = self.suppressed.get(key, 0) + 1
                return False

            dropped = self.suppressed.pop(key, 0)
            if dropped:
                # Reported rather than forgotten: "this failed 47 times" is
                # the useful part, and silently collapsing them would hide it.
                message = f"{message}  (×{dropped + 1} since last report)"
            self.last_sent[key] = now

        # m.notice is suppressed by Matrix's default push rules, so routine
        # lines land in the room without notifying; m.text notifies as any
        # message would. That is the whole mechanism for "log everything, tell
        # me only when it matters".
        notify = level in (self.cfg.get("notifyOn") or [])
        msgtype = "m.text" if notify else "m.notice"

        fields = None
        if source.get("fields") and not source.get("style"):
            fields = {f: record.get(f) for f in source["fields"]}

        self.endpoint.send(source["name"], message, level, msgtype, fields)
        return True

    def run_once(self):
        total = 0
        for source in self.cfg["sources"]:
            try:
                total += self.process(source)
            except Exception as exc:
                log.error("%s: %s", source.get("name", source.get("path")), exc)
        return total


async def run(cfg):
    db = open_state(cfg["statePath"])
    endpoint = Endpoint(cfg["endpoint"], cfg["token"], cfg["timeout"])
    tailer = Tailer(cfg, db, endpoint)

    log.info("watching %d source(s), every %ds", len(cfg["sources"]), cfg["intervalSeconds"])
    for source in cfg["sources"]:
        log.info("  %s <- %s", source["name"], source["path"])

    while True:
        sent = tailer.run_once()
        if sent:
            log.info("shipped %d line(s)", sent)
        await asyncio.sleep(cfg["intervalSeconds"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True)
    parser.add_argument("--once", action="store_true",
                        help="make one pass and exit")
    parser.add_argument("--test", action="store_true",
                        help="report what the filters would match, sending nothing")
    args = parser.parse_args()

    logging.basicConfig(format="%(levelname)s %(message)s", level=logging.INFO,
                        stream=sys.stdout)
    cfg = json.load(open(args.config))

    if args.test:
        return dry_run(cfg)

    db = open_state(cfg["statePath"])
    tailer = Tailer(cfg, db, Endpoint(cfg["endpoint"], cfg["token"], cfg["timeout"]))
    if args.once:
        print(f"shipped {tailer.run_once()} line(s)")
        return 0

    try:
        asyncio.run(run(cfg))
    except KeyboardInterrupt:
        return 0
    return 0


def dry_run(cfg):
    """Show what each filter would pick out of the tail of its file.

    A filter that silently matches nothing looks identical to a quiet log, so
    this reads the existing file rather than waiting for new lines.
    """
    for source in cfg["sources"]:
        path = source["path"]
        print(f"\n=== {source['name']} <- {path}")
        if not os.path.exists(path):
            print("    file does not exist")
            continue

        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            lines = handle.readlines()[-cfg.get("testLines", 5000):]

        seen = matched = 0
        samples = []
        for line in lines:
            line = line.strip()
            if not line:
                continue
            try:
                record = json.loads(line)
            except ValueError:
                continue
            seen += 1
            if not matches(record, source.get("match") or {}):
                continue
            if excluded(record, source.get("exclude") or {}):
                continue
            styled = message_for(record, source, cfg)
            if source.get("style") and not styled:
                continue
            matched += 1
            if styled and len(samples) < 3:
                samples.append((styled[1], styled[0]))

        print(f"    {matched} of the last {seen} record(s) match")
        for level, message in samples:
            print(f"      [{level}] {message[:100]}")
        if matched and not samples:
            print("      (matched, but the template rendered empty)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
''
