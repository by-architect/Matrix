# matrix-bridge-script — the Python program behind matrix.nix.
#
# Follows `matrix log` on every machine and posts each new record into one
# Matrix room: failed logins and machines going up or down come at once as one
# short line each, security and device trouble notifies, the rest is quiet,
# of a log that writes every minute only the important records come, every
# digestMinutes in one message. File changes (fct) and other failures and
# warnings are not posted (postFileChanges, postErrors).
# Inside this Nix string, '' is written ''' and ${ is written ''${.
{ pkgs }:

pkgs.writeText "bridge.py" ''
#!/usr/bin/env python3
"""Every record of `matrix log`, from every machine, in one Matrix room.

`matrix log` is already the one reader of every log here: it knows which kinds
live in the journal and which in files, reads every machine over SSH, and
turns all of it into one record shape. This bridge is that reader with a
Matrix room at the other end, so a kind added to `matrix log` arrives here
with nothing to change.

What it adds is deciding what deserves a notification:

  short      a failed SSH login ("❌ ssh 12:29 -> nebuchadnezzar 100.64.0.12:46176")
             and a machine going up or down ("⚡ logos 10:47 07-11-2026 reboot
             shell"): one line each, sent at once, never held for a digest.
             Successful logins are optional and may be grouped by address.
  dropped    file changes (fct, fct-watch) unless postFileChanges, failures
             and warnings unless postErrors, and the rest of an SSH session
             (pam, logind): not posted, unless a rule makes them important.
  urgent     security alerts (rules with urgent): a machine that started or
             woke up, a wrong password, a login that is not yours. Each one
             notifies at once, every time, ahead of everything waiting, with
             what happened as its first line.
  storage    current usage on the computers and phones, checked every minute.
             Each disk warns separately, with a second alert at critical usage.
  important  other security and device trouble (the `rules`, and optionally
             new devices on selected networks): m.text mentioning the owners,
             which notifies. The same news again within repeatHours is quiet.
  quiet      everything else: m.notice, which Matrix never notifies for.
  busy       a log that writes about once a minute: its records wait, and
             every digestMinutes its failures (digestStatuses) and important
             ones come in one message. The rest are not posted.
  files      with postFileChanges, fct's records (cp, mv, rm, downloads, git
             clone) and fct-watch's (files any program changed): never one by
             one. Every fileSummaryMinutes one quiet message sums them up per
             machine.
  skipped    network scans outside newDeviceHosts and what `skip` takes
             (syncs and SSH link updates by default).

It only posts: nothing said in the room goes anywhere.
"""

import argparse
import asyncio
import collections
import datetime
import hashlib
import html
import json
import logging
import os
import re
import shutil
import signal
import sqlite3
import sys
import tempfile
import time
import urllib.parse

import aiohttp

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from matrix_client import Matrix  # noqa: E402
from security_news import SecurityNews  # noqa: E402

log = logging.getLogger("matrix-bridge")

# The kinds `matrix log` reads from the journal. `all` holds every tag this
# repo writes, so of these only all, system and login (journald's own) are
# followed; the others would bring the same records a second time. Every
# other kind is a file, followed by its name.
JOURNAL_KINDS = {"all", "sync", "file", "build", "security-update", "boot", "network-device", "password",
                 "access", "storage", "logger", "system", "login"}

# The security kinds, followed on their own as well. `all` brings their
# records too, and the same record is posted once; but `all` is busy, and on
# a machine that writes a lot its backlog reaches back minutes. On its own a
# security kind's reaches back weeks, so a laptop started with no network
# still has its start and its wrong passwords posted when it comes back. They
# are also where a phone's starts and wrong PINs are (its files).
SECURITY = ["boot", "password", "access", "security-update"]
ALWAYS = ["all", "system", "login"] + SECURITY

# The record, as `matrix log --json` prints it. epoch is left out of what
# makes two records the same: the journal and a file copy of one record can
# disagree on it by a second, while date, written once, is the same in both.
FIELDS = ("host", "date", "service", "command", "status", "name", "source",
          "target", "total", "size", "data", "log")

STATUS = {
    "success": ("✅", "#2e7d32"),
    "warn": ("⚠️", "#c8860d"),
    "fail": ("❌", "#c0392b"),
    "started": ("▶️", "#4a86c8"),
}
NEW_DEVICE = ("🆕", "#b0006e")
URGENT = ("🚨", "#c0392b")
GREY = "#8a8a8a"

# How many records may wait in line to be sent one by one. Past it, quiet
# records go to the next digest instead: Synapse lets an account send about
# one message every few seconds, and a log that suddenly writes thousands
# must not leave the room minutes behind.
MAX_QUEUE = 30

# A digest stays well under Synapse's 64 KiB limit for one event.
MAX_DIGEST_CHARS = 40000
MAX_DIGEST_GROUPS = 30
MAX_LOG_CHARS = 1500

# The first records from a network: what is there is learned quietly for
# this long, rather than every device in the house being announced as new.
LEARN_SECONDS = 15 * 60

# The services whose records wait for the file summary rather than coming one
# by one: fct's commands (cp, mv, rm, rsync, scp, downloads, git clone) and
# fct-watch's changes made by any program.
FILE_SERVICES = {"fct", "fct-watch"}
# What fct-watch's data says happened to the files, in the order a summary
# lists it.
ACTIONS = ("created", "updated", "deleted", "moved")
# Of each machine, a summary names this many folders and programs, and shows
# this many of the newest failures and warnings.
SUMMARY_TOP = 3
SUMMARY_PROBLEMS = 5


# --------------------------------------------------------------------------- records


ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")


def text(value):
    """A field as plain text.

    journald keeps a message with control characters in it (a program's
    colours) as a list of bytes, and `matrix log` passes that on as it is:
    turned back into text here, without the colours.
    """
    if value is None:
        return ""
    if isinstance(value, list) and value and all(isinstance(byte, int) for byte in value):
        value = bytes(byte % 256 for byte in value).decode("utf-8", "replace")
    elif not isinstance(value, str):
        return str(value)
    return ANSI.sub("", value)


def record_epoch(record):
    try:
        return int(float(text(record.get("epoch"))))
    except ValueError:
        return None


def record_hash(record):
    raw = json.dumps([text(record.get(field)) for field in FIELDS], ensure_ascii=False)
    return hashlib.sha1(raw.encode()).hexdigest()


def data_fields(data):
    """'ip=1.2.3.4 mac=aa:bb ssid=Home net' as a dict.

    Split before each `key=`, so a value with a space in it (an SSID) stays
    whole.
    """
    fields = {}
    for part in re.split(r" (?=[A-Za-z_]+=)", data.strip()):
        key, sep, value = part.partition("=")
        if sep:
            fields[key] = value
    return fields


def what(record):
    """service/command, or just the program for journald's own records."""
    service, command = text(record.get("service")), text(record.get("command"))
    if service in ("", "systemd"):
        return command or service or "?"
    if command and command != service:
        return f"{service}/{command}"
    return service


def searched(record):
    return " ".join(text(record.get(field)) for field in ("log", "data", "name"))


class Matcher:
    """One entry of `rules` or `skip`: whether it takes a record.

    It does when every field it names has one of its values, and its pattern
    (if any) is found in the record's log, data or name.
    """

    def __init__(self, entry):
        self.match = {}
        for field, wanted in (entry.get("match") or {}).items():
            values = wanted if isinstance(wanted, list) else [wanted]
            if values:
                self.match[field] = {text(value) for value in values}
        self.pattern = re.compile(entry["pattern"]) if entry.get("pattern") else None

    def takes(self, record):
        if any(text(record.get(field)) not in values for field, values in self.match.items()):
            return False
        return self.pattern is None or bool(self.pattern.search(searched(record)))


class Rules:
    """The `rules` option: the first rule that takes a record decides.

    A record no rule takes is quiet.
    """

    def __init__(self, rules):
        self.rules = []
        for rule in rules:
            notify = bool(rule.get("notify", True))
            self.rules.append((Matcher(rule), notify, notify and bool(rule.get("urgent", False))))

    def classify(self, record):
        """(important, urgent) by the first rule that takes the record."""
        for matcher, notify, urgent in self.rules:
            if matcher.takes(record):
                return notify, urgent
        return False, False

    def important(self, record):
        return self.classify(record)[0]

    def urgent(self, record):
        return self.classify(record)[1]


class Pacer:
    """Which logs are busy: writing about once a minute, or more.

    A log is busy while it has written `after` records or more within the
    window; from the `after`-th on, its records wait for the digest. Counted
    by the records' own times, so a catch-up after a machine was away counts
    how often they were written, not how fast they arrived.
    """

    def __init__(self, window):
        self.window = window
        self.times = {}

    def busy(self, key, epoch, after):
        times = [t for t in self.times.get(key, []) if t > epoch - 2 * self.window]
        count = sum(1 for t in times if epoch - self.window < t <= epoch)
        times.append(epoch)
        self.times[key] = times[-500:]
        return count >= max(1, after) - 1

    def tidy(self, now):
        for key in [k for k, times in self.times.items() if not times or max(times) < now - 2 * self.window]:
            del self.times[key]


class Item:
    __slots__ = ("record", "epoch", "hash", "important", "headline", "urgent", "short")

    def __init__(self, record, epoch, digest, important, headline=None, urgent=False, short=None):
        self.record = record
        self.epoch = epoch
        self.hash = digest
        self.important = important or urgent
        self.headline = headline
        self.urgent = urgent
        self.short = short


# --------------------------------------------------------------------------- short messages
#
# An SSH login, and a machine that started, woke up, shut down or crashed,
# come as one line of their own, sent at once:
#   ✅ ssh 12:29 -> nebuchadnezzar 100.64.0.12:46176
#   ⚡ logos 10:47 07-11-2026 reboot shell


# The rest of a login, from journald (the login kind): sshd's and logind's
# lines, the session's own (journald files some of sshd's under
# session-N.scope), and pam's and sudo's lines for a session.
SSH_PROGRAMS = {"sshd", "sshd-session", "sshd-auth", "systemd-logind"}
SESSION_SCOPE = re.compile(r"^session-\d+\.scope$")
SESSION_LINE = re.compile(r"^pam_unix\(\S+:session\)|^\s*\S+ : TTY=")
SSH_ACCEPTED = re.compile(r"^Accepted \S+ for \S+ from (?P<ip>\S+) port (?P<port>\d+)")
SSH_FAILED = re.compile(
    r"^(?:Failed (?P<method>\S+) for (?:invalid user )?|Invalid user )"
    r"(?P<user>\S+) from (?P<ip>\S+) port (?P<port>\d+)")
POWER_UP = ("⚡", "#2e7d32")
POWER_DOWN = ("💤", GREY)


class Short:
    """One short line, its icon and colour, and for an SSH login what makes
    two logins the same visit: (machine, address, whether it worked)."""
    __slots__ = ("line", "icon", "colour", "visit")

    def __init__(self, line, look, visit=None):
        self.line = line
        self.icon, self.colour = look
        self.visit = visit


def moment(record, field):
    """When a record says it happened: the ISO time in its data's `field`
    (a boot's start or end), or else its epoch."""
    value = data_fields(text(record.get("data"))).get(field, "").strip()
    if value:
        try:
            return int(datetime.datetime.fromisoformat(value).timestamp())
        except ValueError:
            pass
    return record_epoch(record)


def short_message(record, now):
    """A login, a power event or the start of a security update."""
    host = text(record.get("host")) or "?"
    service, command, status = (text(record.get("service")), text(record.get("command")),
                                text(record.get("status")))
    if (service, command, status) == ("matrix", "security-update", "started"):
        packages = text(record.get("name"))
        when = clock(record_epoch(record), now)
        return Short(f"{host} · {when} · Starting security update for {packages}", STATUS["started"])
    if service == "systemd":
        said = text(record.get("log"))
        for pattern, ok in ((SSH_ACCEPTED, True), (SSH_FAILED, False)):
            found = pattern.match(said)
            if found:
                epoch = record_epoch(record)
                when = time.strftime("%H:%M", time.localtime(epoch))
                if time.strftime("%Y%m%d", time.localtime(epoch)) != time.strftime("%Y%m%d", time.localtime(now)):
                    when += time.strftime(" %d-%m-%Y", time.localtime(epoch))
                return Short(f"ssh {when} -> {host} {found['ip']}:{found['port']}",
                             STATUS["success" if ok else "fail"], (host, found["ip"], ok))
        return None

    def power(epoch, what, look):
        return Short(f"{host} {time.strftime('%H:%M %d-%m-%Y', time.localtime(epoch))} {what}", look)

    fields = data_fields(text(record.get("data")))
    if command == "boot" and status == "started":
        # The phone says why it started (sys.boot.reason: reboot,shell).
        reason = " ".join(fields.get("reason", "").replace(",", " ").split())
        return power(moment(record, "booted"), reason or "boot", POWER_UP)
    if command == "wake" and status == "started":
        sleep = fields.get("sleep", "").strip()
        return power(record_epoch(record), f"wake {sleep}" if sleep else "wake", POWER_UP)
    if service == "security-manager" and command == "boot" and status in ("success", "fail"):
        # How an earlier boot ended, written at the next start.
        return power(moment(record, "ended"), "shutdown" if status == "success" else "crash", POWER_DOWN)
    return None


# --------------------------------------------------------------------------- rendering


def esc(value):
    return html.escape(text(value), quote=False)


def clip(value, limit, flat=False):
    value = text(value).strip()
    if flat:
        value = " ".join(value.split())
    return value if len(value) <= limit else value[: limit - 1].rstrip() + "…"


def clock(epoch, now):
    """14:03, with the day when it is not today."""
    when = time.localtime(epoch)
    if time.strftime("%Y%m%d", when) == time.strftime("%Y%m%d", time.localtime(now)):
        return time.strftime("%H:%M", when)
    return time.strftime("%d %b %H:%M", when)


def extras(record):
    """The fields under the first line: from where to where, how many, how much."""
    parts = []
    source, target = text(record.get("source")), text(record.get("target"))
    if source and target:
        parts.append(f"{source} → {target}")
    elif source or target:
        parts.append(source or target)
    if text(record.get("total")):
        parts.append(f"total {text(record.get('total'))}")
    if text(record.get("size")):
        parts.append(f"{text(record.get('size'))} MB")
    if text(record.get("data")):
        parts.append(text(record.get("data")))
    return parts


def look(item):
    """The icon and colour of a record: its status, or the new-device mark."""
    if item.headline:
        return NEW_DEVICE
    return STATUS.get(text(item.record.get("status")), ("•", GREY))


def render_urgent(item, now):
    """An urgent record: what happened, in the record's own words, is the
    first line, which is what a phone's notification shows ("🚨 mjolnir ·
    Wrong password for sam at a sudo prompt"). Which log said it, and its
    details, are under it. The time when the record is not from just now (a
    machine that was away)."""
    record = item.record
    icon, colour = URGENT
    host = text(record.get("host")) or "?"
    status = text(record.get("status")) or "?"
    said = clip(record.get("log"), 300, flat=True) or f"{what(record)} · {status}"
    late = f" · at {clock(item.epoch, now)}" if now - item.epoch >= 120 else ""

    first = f"{icon} {host} · {said}{late}"
    first_html = (f'<font color="{colour}"><b>{icon} {esc(host)}</b> · {esc(said)}</font>'
                  + (f'<font color="{GREY}">{esc(late)}</font>' if late else ""))
    second = f"{STATUS.get(status, ('•', GREY))[0]} {what(record)} · {status}"
    if text(record.get("name")):
        second += f" · {text(record.get('name'))}"
    body, formatted = [first, second], [first_html, f'<font color="{GREY}">{esc(second)}</font>']
    more = " · ".join(extras(record))
    if more:
        body.append(more)
        formatted.append(f'<font color="{GREY}">{esc(more)}</font>')
    return "\n".join(body), "<br/>".join(formatted)


def render_record(item, now):
    """One record as its own message: plain text, and the same in HTML.

    The first line is what a notification shows: which machine, what, how it
    went, and about what. The time only when the record is not from just
    now (a machine that was away, or a restart catching up).
    """
    if item.short:
        short = item.short
        return (f"{short.icon} {short.line}",
                f'<font color="{short.colour}">{short.icon} {esc(short.line)}</font>')
    if item.urgent:
        return render_urgent(item, now)
    record = item.record
    icon, colour = look(item)
    bell = "🔔 " if item.important else ""
    host = text(record.get("host")) or "?"
    head = item.headline or text(record.get("status")) or "?"
    name = text(record.get("name"))
    note = clip(record.get("log"), MAX_LOG_CHARS)
    more = " · ".join(extras(record))

    first = f"{bell}{icon} {host} · {what(record)} · {head}"
    first_html = (f'<font color="{colour}">{bell}{icon} <b>{esc(host)}</b> · '
                  f"{esc(what(record))} · {esc(head)}</font>")
    if name:
        first += f" · {name}"
        first_html += f" · <b>{esc(name)}</b>"
    if now - item.epoch >= 120:
        stamp = clock(item.epoch, now)
        first += f" · at {stamp}"
        first_html += f' <font color="{GREY}">· at {stamp}</font>'

    body, formatted = [first], [first_html]
    if note:
        body.append(note)
        formatted.append(esc(note).replace("\n", "<br/>"))
    if more:
        body.append(more)
        formatted.append(f'<font color="{GREY}">{esc(more)}</font>')
    return "\n".join(body), "<br/>".join(formatted)


def digest_line(item, now):
    record = item.record
    icon, _ = look(item)
    bell = "🔔 " if item.important else ""
    about = text(record.get("name"))
    detail = item.headline or text(record.get("log")) or text(record.get("data"))
    if detail:
        about = f"{about} — {detail}" if about else detail
    return f"{clock(item.epoch, now)} {bell}{icon} {clip(about, 200, flat=True)}".rstrip()


def in_digest(item, statuses):
    """Whether a busy log's waiting record is shown in the digest: an
    important one, or one whose status is in `statuses` (a failure). The
    rest stay in `matrix log`."""
    return item.important or text(item.record.get("status")) in statuses


def picked(group, lines):
    """The records a digest shows of one log: every important one (up to 20),
    then the newest quiet ones up to `lines`, in the order they happened."""
    important = [item for item in group if item.important][-20:]
    quiet = [item for item in group if not item.important][-lines:] if lines else []
    return sorted(important + quiet, key=lambda item: item.epoch)


def compose_digest(ordered, total, noun, important, span, minutes, lines, groups, now):
    bell = "🔔 " if important else ""
    plural = "" if total == 1 else "s"
    title = f"{bell}🗂 {total} {noun}{plural} from busy logs, {span} (every {minutes} minutes)"
    body = [title]
    items_html = []
    for (host, label), group in ordered[:groups]:
        tally = collections.Counter(look(item)[0] for item in group)
        counts = " ".join(f"{count}{icon}" for icon, count in tally.most_common())
        head = f"{host} · {label} — {counts}"
        shown = picked(group, lines)
        rows = [digest_line(item, now) for item in shown]
        if shown and len(group) > len(shown):
            rows.append(f"… and {len(group) - len(shown)} more")
        body.append(f"• {head}")
        body.extend(f"    {row}" for row in rows)
        row_html = "".join(f'<br/><font color="{GREY}">{esc(row)}</font>' for row in rows)
        items_html.append(f"<li><b>{esc(host)}</b> · {esc(label)} — {esc(counts)}{row_html}</li>")
    if len(ordered) > groups:
        rest = len(ordered) - groups
        more = f"… and {rest} more log" + ("" if rest == 1 else "s")
        body.append(more)
        items_html.append(f"<li>{more}</li>")
    formatted = f"<b>{esc(title)}</b><ul>" + "".join(items_html) + "</ul>"
    return "\n".join(body), formatted


def render_digest(items, now, lines, minutes):
    """The records a digest shows (in_digest), as one message, grouped by log.

    Logs with an important record first, then the ones with the most. Each
    shows how many it has and of which kind, and its newest few; when the
    message would be too big, fewer lines, then fewer logs.
    """
    items = sorted(items, key=lambda item: item.epoch)
    groups = collections.OrderedDict()
    for item in items:
        key = (text(item.record.get("host")) or "?", what(item.record))
        groups.setdefault(key, []).append(item)
    ordered = sorted(groups.items(), key=lambda entry: (
        not any(item.important for item in entry[1]), -len(entry[1]), entry[0]))
    important = any(item.important for item in items)
    failed = all(not item.headline and text(item.record.get("status")) == "fail" for item in items)
    noun = "error" if failed else "record"
    first, last = clock(items[0].epoch, now), clock(items[-1].epoch, now)
    span = first if first == last else f"{first}–{last}"

    attempt = None
    for count in (MAX_DIGEST_GROUPS, 10, 3):
        for shown in (lines, 1, 0):
            attempt = compose_digest(ordered, len(items), noun, important, span, minutes, shown, count, now)
            if len(attempt[1]) <= MAX_DIGEST_CHARS:
                return attempt
    return attempt


# --------------------------------------------------------------------------- file summary


HOME = re.compile(r"^/home/[^/]+")


def plural(count, word):
    return f"{count} {word}" + ("" if count == 1 else "s")


def number(value):
    """A count or size field as a number; 0 when it is empty."""
    try:
        return float(text(value))
    except ValueError:
        return 0


def megabytes(size):
    if size >= 1024:
        return f"{size / 1024:.1f} GB"
    return f"{size:.1f} MB" if size < 10 else f"{size:.0f} MB"


def folder(record):
    """Where an fct-watch record's files are, as a summary names it: home is
    ~, and no deeper than two folders (~/Projects/Matrix, /srv/backup).

    A record of one file names the file itself; its folder is what counts.
    """
    path = text(record.get("target")) or text(record.get("source"))
    if not path.startswith("/"):
        return "?"
    if text(record.get("total")) == "1":
        path = os.path.dirname(path)
    home = HOME.match(path)
    rest = path[home.end():] if home else path
    parts = [part for part in rest.split("/") if part][:2]
    return "/".join(["~" if home else ""] + parts) or "/"


class FileTally:
    """What one machine's file-change records add up to."""

    def __init__(self):
        self.actions = collections.Counter()    # files, by what happened to them
        self.folders = collections.Counter()    # files, by the folder they are in
        self.programs = collections.Counter()   # files, by the program that changed them
        self.runs = collections.Counter()       # fct's commands that ended, by name
        self.files = collections.Counter()      # files each command went through
        self.sizes = collections.Counter()      # MB each command moved
        self.problems = []                      # what failed or warned

    def add(self, item):
        record = item.record
        status = text(record.get("status"))
        if status in ("fail", "warn"):
            self.problems.append(item)
        if text(record.get("service")) == "fct-watch":
            # A change, or one of fct-watch's own notes (started, stopped,
            # records it had to skip), which names no action.
            action = data_fields(text(record.get("data"))).get("action")
            if action in ACTIONS:
                files = int(number(record.get("total"))) or 1
                self.actions[action] += files
                self.folders[folder(record)] += files
                self.programs[text(record.get("command")) or "?"] += files
        elif status in ("success", "fail"):
            # A command that ended. A typed one wrote "started" first, which
            # is the same command again.
            command = text(record.get("command")) or "?"
            self.runs[command] += 1
            self.files[command] += int(number(record.get("total")))
            self.sizes[command] += number(record.get("size"))

    def empty(self):
        return not (self.actions or self.runs or self.problems)


def spread(counter, word, others):
    """'140 in ~/Projects/Matrix, 30 in ~/Downloads, 8 elsewhere': the
    biggest few, and what the rest add up to."""
    top = counter.most_common(SUMMARY_TOP)
    parts = [f"{count} {word} {name}" for name, count in top]
    rest = sum(counter.values()) - sum(count for _, count in top)
    if rest:
        parts.append(f"{rest} {others}")
    return ", ".join(parts)


def trouble(items):
    """'1 failed, 2 warnings'."""
    statuses = collections.Counter(text(item.record.get("status")) for item in items)
    parts = []
    if statuses["fail"]:
        parts.append(f"{statuses['fail']} failed")
    if statuses["warn"]:
        parts.append(plural(statuses["warn"], "warning"))
    return ", ".join(parts)


def problem_line(item, now):
    """14:20 ❌ cp photos — Stopped by SIGTERM before completion."""
    record = item.record
    icon, _ = look(item)
    about = " ".join(part for part in (text(record.get("command")), text(record.get("name"))) if part)
    detail = text(record.get("log")) or text(record.get("data"))
    if detail:
        about = f"{about} — {detail}" if about else detail
    return f"{clock(item.epoch, now)} {icon} {clip(about, 200, flat=True)}".rstrip()


def tally_lines(tally, now):
    """One machine's part of a summary; the first line goes beside its name.

    The files changed and how, the folders and programs with the most of
    them, the commands that ran, then the newest failures and warnings.
    """
    lines = []
    changed = sum(tally.actions.values())
    if changed:
        how = ", ".join(f"{tally.actions[action]} {action}" for action in ACTIONS if tally.actions[action])
        lines.append(f"{plural(changed, 'file')}: {how}")
        lines.append(spread(tally.folders, "in", "elsewhere"))
        lines.append(spread(tally.programs, "by", "by others"))
    runs = sum(tally.runs.values())
    if runs:
        parts = []
        for command, count in tally.runs.most_common():
            about = []
            if tally.files[command]:
                about.append(plural(tally.files[command], "file"))
            if tally.sizes[command] >= 0.1:
                about.append(megabytes(tally.sizes[command]))
            parts.append(f"{count} {command}" + (f" ({', '.join(about)})" if about else ""))
        lines.append(f"{plural(runs, 'command')}: {', '.join(parts)}")
    problems = sorted(tally.problems, key=lambda item: item.epoch)
    if not lines:
        lines.append(trouble(problems))
    shown = problems[-SUMMARY_PROBLEMS:]
    lines.extend(problem_line(item, now) for item in shown)
    if len(problems) > len(shown):
        lines.append(f"… and {len(problems) - len(shown)} more")
    return [clip(line, 300, flat=True) for line in lines]


def render_summary(items, now):
    """fct's and fct-watch's records as one message, a few lines per machine.

    None when not one of them is worth a line: only commands that started,
    or fct-watch saying it started watching.
    """
    items = sorted(items, key=lambda item: item.epoch)
    tallies = {}
    for item in items:
        tallies.setdefault(text(item.record.get("host")) or "?", FileTally()).add(item)
    tallies = {host: tally for host, tally in sorted(tallies.items()) if not tally.empty()}
    if not tallies:
        return None
    changed = sum(sum(tally.actions.values()) for tally in tallies.values())
    runs = sum(sum(tally.runs.values()) for tally in tallies.values())
    problems = [item for tally in tallies.values() for item in tally.problems]
    bits = [plural(changed, "file")] if changed else []
    if runs:
        bits.append(plural(runs, "command"))
    if problems:
        bits.append(trouble(problems))
    first, last = clock(items[0].epoch, now), clock(items[-1].epoch, now)
    span = first if first == last else f"{first}–{last}"
    title = f"🗂 File changes {span}: {', '.join(bits)}"
    body = [title]
    items_html = []
    for host, tally in tallies.items():
        lines = tally_lines(tally, now)
        body.append(f"• {host} — {lines[0]}")
        body.extend(f"    {line}" for line in lines[1:])
        rows = "".join(f'<br/><font color="{GREY}">{esc(line)}</font>' for line in lines[1:])
        items_html.append(f"<li><b>{esc(host)}</b> — {esc(lines[0])}{rows}</li>")
    formatted = f"<b>{esc(title)}</b><ul>" + "".join(items_html) + "</ul>"
    return "\n".join(body), formatted


# --------------------------------------------------------------------------- state


SCHEMA = """
CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS seen (hash TEXT PRIMARY KEY, epoch INTEGER NOT NULL,
                                 urgent INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS devices (
    host       TEXT NOT NULL,
    mac        TEXT NOT NULL,
    first_seen INTEGER NOT NULL,
    PRIMARY KEY (host, mac)
);
CREATE TABLE IF NOT EXISTS summary (
    hash   TEXT PRIMARY KEY,
    epoch  INTEGER NOT NULL,
    record TEXT NOT NULL
);
"""


class State:
    def __init__(self, path):
        self.db = sqlite3.connect(path)
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.execute("PRAGMA synchronous=NORMAL")
        self.db.executescript(SCHEMA)
        # A state from before urgent records: its seen table has no column
        # for them. An urgent record is remembered as long as it may be
        # posted (urgentCatchUpHours), so a `matrix log` started again later
        # does not take it for new.
        columns = {row[1] for row in self.db.execute("PRAGMA table_info(seen)")}
        if "urgent" not in columns:
            self.db.execute("ALTER TABLE seen ADD COLUMN urgent INTEGER NOT NULL DEFAULT 0")
        self.db.commit()

    def get(self, key, default=None):
        row = self.db.execute("SELECT value FROM kv WHERE key = ?", (key,)).fetchone()
        return row[0] if row else default

    def set(self, key, value):
        self.db.execute("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)", (key, str(value)))
        self.db.commit()

    def seen(self, digest):
        return self.db.execute("SELECT 1 FROM seen WHERE hash = ?", (digest,)).fetchone() is not None

    def mark_seen(self, items):
        """Remember (hash, epoch, urgent) of records that were dealt with."""
        self.db.executemany("INSERT OR IGNORE INTO seen (hash, epoch, urgent) VALUES (?, ?, ?)",
                            [(digest, epoch, int(bool(urgent))) for digest, epoch, urgent in items])
        self.db.commit()

    def forget_before(self, epoch, urgent_epoch):
        self.db.execute("DELETE FROM seen WHERE epoch < ? AND (urgent = 0 OR epoch < ?)",
                        (epoch, urgent_epoch))
        self.db.commit()

    def devices(self, host):
        return {row[0] for row in self.db.execute("SELECT mac FROM devices WHERE host = ?", (host,))}

    def add_device(self, host, mac, epoch):
        self.db.execute("INSERT OR IGNORE INTO devices (host, mac, first_seen) VALUES (?, ?, ?)",
                        (host, mac, epoch))
        self.db.commit()

    # The records waiting for the file summary are kept here rather than in
    # memory: an hour of them must not be lost to a restart.

    def wait(self, digest, epoch, record):
        self.db.execute("INSERT OR IGNORE INTO summary (hash, epoch, record) VALUES (?, ?, ?)",
                        (digest, epoch, json.dumps(record)))
        self.db.commit()

    def waiting(self):
        """(hash, epoch, record) of each, oldest first."""
        rows = self.db.execute("SELECT hash, epoch, record FROM summary ORDER BY epoch").fetchall()
        return [(digest, epoch, json.loads(record)) for digest, epoch, record in rows]

    def summarized(self, pairs):
        """The records a summary was posted for: seen, and waiting no more."""
        self.db.executemany("INSERT OR IGNORE INTO seen (hash, epoch) VALUES (?, ?)", pairs)
        self.db.executemany("DELETE FROM summary WHERE hash = ?", [(digest,) for digest, _ in pairs])
        self.db.commit()


# --------------------------------------------------------------------------- Matrix


class Bot(Matrix):
    """The shared client, and the calls this bridge needs beyond it."""

    async def whoami(self):
        return (await self._request("GET", "account/whoami")).get("user_id")

    async def set_display_name(self, name):
        path = f"profile/{urllib.parse.quote(self.user_id)}/displayname"
        try:
            if (await self._request("GET", path)).get("displayname") == name:
                return
        except RuntimeError:
            pass
        await self._request("PUT", path, json_body={"displayname": name})

    async def set_topic(self, room_id, topic):
        return await self._request(
            "PUT", f"rooms/{urllib.parse.quote(room_id)}/state/m.room.topic/",
            json_body={"topic": topic})

    async def post(self, room_id, body, formatted, notify, mentions):
        """Send one message, waiting out Synapse's rate limit.

        Quiet is m.notice, which Matrix's default push rules never notify
        for (.m.rule.suppress_notices). Important is m.text with the owners
        in m.mentions: a mention, which notifies with sound and highlights
        the room. The transaction id stays the same on a retry, so a message
        that did arrive is not sent twice.
        """
        content = {
            "msgtype": "m.text" if notify else "m.notice",
            "body": body,
            "format": "org.matrix.custom.html",
            "formatted_body": formatted,
            "m.mentions": {"user_ids": mentions} if notify else {},
        }
        url = self._url(f"rooms/{urllib.parse.quote(room_id)}/send/m.room.message/{self.next_txn()}")
        for _ in range(30):
            async with self.session.put(
                url, json=content, headers=self._headers,
                timeout=aiohttp.ClientTimeout(total=60),
            ) as response:
                data = await response.json(content_type=None)
            if response.status == 200:
                return data.get("event_id")
            if data.get("errcode") == "M_LIMIT_EXCEEDED":
                await asyncio.sleep(data.get("retry_after_ms", 5000) / 1000 + 0.5)
                continue
            raise RuntimeError(f"send: {data.get('errcode')} {data.get('error')}")
        raise RuntimeError("send: still rate-limited after 30 tries")


async def connect(session, cfg, state):
    """Log in once, and keep the token in the state.

    A bridge that logs in at every start adds a device to its account each
    time; this one has a single device for as long as the state lives.
    """
    token, user_id = state.get("access_token"), state.get("user_id")
    if token and user_id:
        bot = Bot(session, cfg["homeserver"], user_id, token)
        try:
            if await bot.whoami() == user_id:
                return bot
        except RuntimeError as error:
            if "M_UNKNOWN_TOKEN" not in str(error):
                raise
    bot = await Bot.login(session, cfg["homeserver"], cfg["login"], cfg["password"])
    state.set("access_token", bot.token)
    state.set("user_id", bot.user_id)
    return bot


# --------------------------------------------------------------------------- bridge


class Bridge:
    """Decides what each record becomes, and posts it.

    A record is posted once: a hash of it is remembered when it is posted
    (for catchUpHours and a day more), so the same record read again, from a
    file copy, or when `matrix log` is started again, is let through only
    the first time. Nothing older than catchUpHours is posted (an urgent
    record: urgentCatchUpHours, and remembered that long), and nothing from
    before the bridge's very first start.
    """

    def __init__(self, cfg, state, bot):
        self.cfg = cfg
        self.state = state
        self.bot = bot
        self.rules = Rules(cfg["rules"])
        self.skip = [Matcher(entry) for entry in cfg.get("skip", [])]
        self.storage = Storage(self)
        self.window = cfg["digestMinutes"] * 60
        self.pacer = Pacer(self.window)
        # Urgent records first, then the rest in the order they came.
        self.queue = asyncio.PriorityQueue()
        self.order = 0
        self.digest = []
        # What waited for the file summary before a restart is still on its
        # way, so it is not taken for new when matrix log reads it again.
        self.pending = {digest for digest, _, _ in state.waiting()}
        self.devices = {}
        self.learning = {}
        self.notified = {}
        self.visits = {}
        self.unpaired_passwords = collections.deque(maxlen=cfg["backlog"])
        self.quiet_sent = []
        self.room_id = None
        self.lock = asyncio.Lock()
        first = state.get("first_start")
        if first is None:
            first = int(time.time())
            state.set("first_start", first)
        self.first_start = int(first)

    def describe(self):
        """What the room gets, for its topic and the first message."""
        said = ("Failed logins, suspicious access, starts and wakes notify at once. "
                "Busy logs send other important records together every "
                f"{self.cfg['digestMinutes']} minutes.")
        if self.storage.hosts:
            said += (f" Storage warns at {self.cfg['storageWarnPercent']}% used"
                     f" and is critical at {self.cfg['storageCriticalPercent']}%.")
        if not self.cfg["notifyLogins"]:
            said += " Routine successful SSH logins stay in matrix log."
        if not self.cfg["newDeviceHosts"]:
            said += " Network scans stay in matrix log."
        if not self.cfg["postErrors"]:
            said += " Other failures and warnings are not posted."
        if not self.cfg["postFileChanges"]:
            said += " File changes (fct) are not posted."
        elif self.cfg["fileSummaryMinutes"]:
            said += (" File changes (fct) come summed up every "
                     f"{self.cfg['fileSummaryMinutes']} minutes.")
        if self.skip:
            said += " Filtered logs, including syncs and SSH link updates by default, stay in matrix log."
        return said

    def topic(self):
        return "Every log of every machine (matrix log). " + self.describe()

    async def room(self):
        if self.room_id:
            return self.room_id
        room_id = self.state.get("room_id")
        if not room_id:
            room_id = await self.bot.create_room(self.cfg["roomName"], self.cfg["owners"])
            self.state.set("room_id", room_id)
            try:
                await self.bot.set_topic(room_id, self.topic())
            except Exception as error:
                log.warning("could not set the room topic: %s", error)
            log.info("created %s (%s)", self.cfg["roomName"], room_id)
        self.room_id = room_id
        return room_id

    # -- what a record becomes ----------------------------------------------

    def new_device(self, record, epoch, fresh):
        """The headline of a network-device record whose device is new here.

        Every scan logs every device it finds, so the scans themselves are
        quiet; a device never seen before on the network of a machine in
        newDeviceHosts is the security news in them. Every scan is learned
        from, fresh or not, so the devices already there are known before the
        first new record arrives.
        """
        if text(record.get("service")) != "security-manager" \
                or text(record.get("command")) != "network-device":
            return None
        host = text(record.get("host"))
        if host not in self.cfg["newDeviceHosts"]:
            return None
        fields = data_fields(text(record.get("data")))
        mac = fields.get("mac", "").strip().lower()
        if not mac:
            return None
        known = self.devices.get(host)
        if known is None:
            known = self.devices[host] = self.state.devices(host)
        if mac in known:
            return None
        now = time.time()
        if not known and host not in self.learning:
            self.learning[host] = now + LEARN_SECONDS
        known.add(mac)
        self.state.add_device(host, mac, epoch)
        if not fresh or now < self.learning.get(host, 0):
            return None
        where = fields.get("ssid", "")
        where = f" on {where}" if where and where != "unknown" else ""
        return f"new device on the network: {fields.get('ip', '?')} ({mac}){where}"

    def repeated(self, record, headline, epoch):
        """Whether the same important news was notified within repeatHours.

        A unit failing every 15 minutes, the same kernel error again: the
        first one notifies, the repeats are posted quietly. Numbers do not
        count (a block number, a port), so the same error on another sector
        is still the same news; other words are other news.
        """
        window = self.cfg["repeatHours"] * 3600
        if not window:
            return False
        news = headline or re.sub(r"[0-9]+", "#", text(record.get("log")))
        signature = (text(record.get("host")), text(record.get("service")),
                     text(record.get("command")), text(record.get("name")), news)
        last = self.notified.get(signature)
        if last is not None and abs(epoch - last) < window:
            return True
        self.notified[signature] = max(epoch, last or 0)
        return False

    def quiet_room(self, epoch):
        """Whether the room can take another quiet message on its own now.

        At most quietLimit in any digestMinutes: dozens of small logs that
        are each not busy still add up to a message every few seconds when
        the machines are busy, and a room like that is not read.
        """
        self.quiet_sent = [t for t in self.quiet_sent if t > epoch - self.window]
        if len(self.quiet_sent) >= self.cfg["quietLimit"]:
            return False
        self.quiet_sent.append(epoch)
        return True

    def decide(self, record, epoch, headline):
        """(important, urgent, waits for the digest, a repeat made quiet) for a new record.

        Urgent is sent at once, every time. A quiet log waits once it is busy
        (busyAfter records within digestMinutes), or when the room had
        quietLimit quiet messages in that while. Important news of one kind
        (one machine, service, command and name) is sent at once the first
        time in that while; more of it waits for the digest, which then
        notifies once for all of it.
        """
        important, urgent = self.rules.classify(record)
        if urgent:
            return True, True, False, False
        important = bool(headline) or important
        repeat = important and self.repeated(record, headline, epoch)
        important = important and not repeat
        host, service, command = (text(record.get("host")), text(record.get("service")),
                                  text(record.get("command")))
        if important:
            key = (True, host, service, command, text(record.get("name")), headline or "")
            waits = self.pacer.busy(key, epoch, 2)
        else:
            waits = self.pacer.busy((False, host, service, command), epoch, self.cfg["busyAfter"]) \
                or not self.quiet_room(epoch)
        return important, False, waits, repeat

    def skipped(self, record):
        """Filter unwanted records before learning devices or pacing messages."""
        if (record.get("service") == "security-manager" and record.get("command") == "network-device"
                and record.get("host") not in self.cfg["newDeviceHosts"]):
            return True
        if (record.get("service") == "storage-watch"
                and ("storage" in self.cfg["exclude"] or self.storage.replaces(record))):
            return True
        return any(matcher.takes(record) for matcher in self.skip)

    def summarizes(self, record, headline):
        """Whether a record waits for the file summary: fct's and fct-watch's
        do while it is on, unless a rule makes them important. They are not
        counted against busyAfter or quietLimit."""
        return (self.cfg["postFileChanges"] and self.cfg["fileSummaryMinutes"] > 0
                and text(record.get("service")) in FILE_SERVICES
                and not headline and not self.rules.important(record))

    def dropped(self, record, headline, short):
        """Leave out routine sessions and disabled log categories. Explicit
        security rules, including suspicious access, always take priority."""
        if headline or self.rules.important(record):
            return False
        if short:
            return short.visit is not None and short.visit[2] and not self.cfg["notifyLogins"]
        service, command = text(record.get("service")), text(record.get("command"))
        if service == "systemd" and (command in SSH_PROGRAMS or SESSION_SCOPE.match(command)
                                     or SESSION_LINE.match(text(record.get("log")))):
            return True
        if not self.cfg["postFileChanges"] and service in FILE_SERVICES:
            return True
        return not self.cfg["postErrors"] and text(record.get("status")) in ("fail", "warn")

    def password_copy(self, record, epoch):
        """Pair sshd's failure with the password watcher's copy in either order.

        Notify on the first record. Each can match only one copy from the
        other source, including when the watcher writes in the next second.
        """
        service = record.get("service")
        if service == "systemd":
            match = SSH_FAILED.match(text(record.get("log")))
            if not match or match["method"] != "password":
                return False
            user, address = match["user"], match["ip"]
        elif service == "security-manager" and record.get("command") == "password":
            fields = data_fields(text(record.get("data")))
            if fields.get("via") != "sshd" or not fields.get("from"):
                return False
            user, address = record.get("name"), fields["from"]
        else:
            return False
        key = (record.get("host"), user, address)
        for other in self.unpaired_passwords:
            source, who, when = other
            if source != service and who == key and abs(when - epoch) <= 1:
                self.unpaired_passwords.remove(other)
                return True
        self.unpaired_passwords.append((service, key, epoch))
        return False

    def same_visit(self, short, epoch):
        """Group only successful SSH connections. Each failed attempt matters."""
        if short.visit is None or not short.visit[2]:
            return False
        last = self.visits.get(short.visit)
        if last is not None and abs(epoch - last) < self.cfg["loginBurstSeconds"]:
            return True
        self.visits[short.visit] = epoch
        return False

    def send_short(self, record, epoch, digest, short):
        """A short line, sent at once: ahead of every quiet record, never held
        for the digest, not counted against busyAfter or quietLimit. It
        notifies as the rules say (a start or a wake is urgent), a working
        login only with notifyLogins."""
        important, urgent = self.rules.classify(record)
        if not urgent and self.same_visit(short, epoch):
            self.state.mark_seen([(digest, epoch, False)])
            return
        login = short.visit is not None and short.visit[2]
        important = important or (login and self.cfg["notifyLogins"])
        if important and not urgent and self.repeated(record, None, epoch):
            important = False
        item = Item(record, epoch, digest, important, None, urgent, short)
        self.pending.add(digest)
        self.order += 1
        self.queue.put_nowait((0 if urgent else 1, self.order, item))

    def ingest(self, record):
        epoch = record_epoch(record)
        if epoch is None or self.skipped(record):
            return
        now = time.time()
        digest = record_hash(record)
        hours = self.cfg["urgentCatchUpHours"] if self.rules.urgent(record) else self.cfg["catchUpHours"]
        floor = max(now - hours * 3600, self.first_start - 60)
        fresh = epoch >= floor and digest not in self.pending and not self.state.seen(digest)
        headline = self.new_device(record, epoch, fresh)
        if not fresh:
            return
        short = short_message(record, now)
        if self.dropped(record, headline, short):
            return
        if self.password_copy(record, epoch):
            self.state.mark_seen([(digest, epoch, True)])
            return
        if short:
            self.send_short(record, epoch, digest, short)
            return
        if self.summarizes(record, headline):
            self.state.wait(digest, epoch, record)
            self.pending.add(digest)
            return
        important, urgent, waits, _ = self.decide(record, epoch, headline)
        item = Item(record, epoch, digest, important, headline, urgent)
        self.pending.add(digest)
        if waits or (not important and self.queue.qsize() >= MAX_QUEUE):
            self.digest.append(item)
        else:
            self.order += 1
            self.queue.put_nowait((0 if urgent else 1, self.order, item))

    # -- posting --------------------------------------------------------------

    async def post(self, body, formatted, notify):
        """Post, trying again until it works: a record is never dropped
        because Synapse was restarting."""
        delay = 10
        while True:
            try:
                async with self.lock:
                    return await self.bot.post(await self.room(), body, formatted, notify,
                                               self.cfg["owners"])
            except Exception as error:
                if "M_UNKNOWN_TOKEN" in str(error):
                    raise SystemExit(f"the Matrix token was refused: {error}")
                log.error("could not post, trying again in %ds: %s", delay, error)
                await asyncio.sleep(delay)
                delay = min(delay * 2, 300)

    async def sender(self):
        while True:
            _, _, item = await self.queue.get()
            body, formatted = render_record(item, time.time())
            await self.post(body, formatted, item.important)
            self.state.mark_seen([(item.hash, item.epoch, item.urgent)])
            self.pending.discard(item.hash)

    async def flush(self):
        """The digest: the waiting failures and important records, in one
        message. Nothing is sent when there are none."""
        if not self.digest:
            return
        items, self.digest = self.digest, []
        shown = [item for item in items if in_digest(item, self.cfg["digestStatuses"])]
        if shown:
            body, formatted = render_digest(shown, time.time(), self.cfg["digestLines"],
                                            self.cfg["digestMinutes"])
            await self.post(body, formatted, any(item.important for item in shown))
        # The records left out count as posted too, so a restart of matrix
        # log, which reads them again, does not take them for new.
        self.state.mark_seen([(item.hash, item.epoch, item.urgent) for item in items])
        for item in items:
            self.pending.discard(item.hash)
        log.info("digest: %d record(s) shown, %d left out", len(shown), len(items) - len(shown))

    async def flusher(self):
        """The digest, on the clock: at :00, :10, :20 … for 10 minutes."""
        tidied = time.time()
        while True:
            now = time.time()
            await asyncio.sleep(self.window - now % self.window + 1)
            await self.flush()
            now = time.time()
            self.pacer.tidy(now)
            keep = now - self.cfg["repeatHours"] * 3600
            for signature in [s for s, at in self.notified.items() if at < keep]:
                del self.notified[signature]
            for visit in [v for v, at in self.visits.items() if at < now - self.cfg["loginBurstSeconds"] - 3600]:
                del self.visits[visit]
            if now - tidied >= 3600:
                self.state.forget_before(int(now - (self.cfg["catchUpHours"] + 24) * 3600),
                                         int(now - (self.cfg["urgentCatchUpHours"] + 24) * 3600))
                tidied = now

    async def summarize(self):
        """The file summary: every record that waited for it, in one quiet
        message. Nothing is sent when not one of them is worth a line."""
        waiting = self.state.waiting()
        if not waiting:
            return
        items = [Item(record, epoch, digest, False) for digest, epoch, record in waiting]
        message = render_summary(items, time.time())
        if message:
            await self.post(*message, False)
        # Only these: records that arrived while it was being posted wait
        # for the next one.
        self.state.summarized([(item.hash, item.epoch) for item in items])
        for item in items:
            self.pending.discard(item.hash)
        log.info("file summary: %d record(s)%s", len(items), "" if message else ", nothing to show")

    async def summarizer(self):
        """The file summary, on the clock: at the top of each hour for 60
        minutes, at midnight for 1440. Switched off, it sends once what
        still waited from before; with postFileChanges off, that is let go
        unposted."""
        if not self.cfg["postFileChanges"]:
            waiting = self.state.waiting()
            self.state.summarized([(digest, epoch) for digest, epoch, _ in waiting])
            self.pending.difference_update(digest for digest, _, _ in waiting)
            return
        period = self.cfg["fileSummaryMinutes"] * 60
        if not period:
            await self.summarize()
            return
        while True:
            now = time.time()
            local = now + time.localtime(now).tm_gmtoff
            await asyncio.sleep(period - local % period + 1)
            await self.summarize()


# --------------------------------------------------------------------------- subprocesses


async def capture(argv, timeout, env=None):
    proc = await asyncio.create_subprocess_exec(
        *argv, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL, env=env)
    try:
        out, _ = await asyncio.wait_for(proc.communicate(), timeout)
    except asyncio.TimeoutError:
        proc.kill()
        await proc.wait()
        raise
    return out.decode("utf-8", "replace")


# --------------------------------------------------------------------------- storage


# Nixup exposes internal storage and mounted cards in the SSH user's /storage.
# Skip the parent and the alias for internal storage. An unmounted card
# leaves a directory on tmpfs, which phone_disks ignores.
PHONE_STORAGE = """bash -c '
    for path in /storage/emulated/0 /storage/*; do
        case "$path" in /storage/emulated|/storage/self) continue ;; esac
        [ -d "$path" ] || continue
        stat -f -c "%n|%T|%S|%b|%f|%a" -- "$path"
    done'
"""
DISK_STATUS = "/run/current-system/sw/bin/storage-watch"
StorageAlert = collections.namedtuple("StorageAlert", "key level body formatted notify")


def phone_disks(output):
    """Read the same block counts as storage-watch, excluding reserved space."""
    for line in output.splitlines():
        try:
            mount, fs, *counts = line.split("|")
            block, total, free, available = map(int, counts)
        except ValueError:
            continue
        if (not mount.startswith("/storage/") or fs == "tmpfs" or block <= 0
                or not 0 <= available <= free <= total or total == 0):
            continue
        used = total - free
        capacity = used + available
        if capacity:
            yield {"mount": mount, "size": block * total, "free": block * available,
                   "percent": (100 * used + capacity - 1) // capacity}


class Storage:
    """Current usage per host and mount, independent of the desktop thresholds."""

    def __init__(self, bridge):
        self.bridge = bridge
        self.cfg = bridge.cfg
        self.hosts = self.cfg.get("storageHosts", {}) if "storage" not in self.cfg["exclude"] else {}
        self.measured = {}

    def replaces(self, record):
        """Use room thresholds for space only. Keep disk faults, inode
        warnings and the computer's own warning if we lost its readings."""
        host = record.get("host")
        if host not in self.hosts or record.get("command") != "disk":
            return False
        if "used" not in data_fields(text(record.get("data"))) or "inodes used" in text(record.get("log")):
            return False
        return (record.get("status") == "success" or host not in self.measured
                or record.get("name") in self.measured[host])

    @staticmethod
    def readable(disk):
        if not isinstance(disk, dict) or disk.get("state") == "unreadable":
            return False
        mount, percent = disk.get("mount"), disk.get("percent")
        size, free = disk.get("size"), disk.get("free")
        return (isinstance(mount, str) and bool(mount)
                and all(type(n) is int for n in (size, free, percent))
                and size > 0 and 0 <= free <= size and 0 <= percent <= 100)

    async def read(self, host):
        device = self.hosts[host]
        phone = device["system"] == "android"
        command = [DISK_STATUS, "status", "--json"]
        if host != self.cfg["hostName"]:
            # An SSH connection opened before a phone's card was mounted
            # keeps its old storage view even after sshd restarts.
            command = [self.cfg["ssh"], "-n", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5",
                       *(["-S", "none"] if phone else []),
                       "-p", str(device["sshPort"]), f"{device['user']}@{device['ip']}",
                       PHONE_STORAGE if phone else " ".join(command)]
        try:
            output = await capture(command, 25)
            disks = list(phone_disks(output)) if phone else json.loads(output.strip() or "[]")
            if not isinstance(disks, list):
                raise ValueError("expected a list of disks")
        except (OSError, ValueError, asyncio.TimeoutError) as error:
            log.warning("storage on %s: %s", host, error)
            disks = []
        readings = [disk for disk in disks if self.readable(disk)]
        self.measured[host] = {disk["mount"] for disk in readings}
        return readings

    def alerts(self, host, disks, now):
        """Yield only new warnings, escalations and due reminders.

        Missing readings never clear an alert. A drop to a lower level
        silently arms the next increase. Remember successful sends across
        restarts so a busy disk cannot notify on every check.
        """
        warn, critical = self.cfg["storageWarnPercent"], self.cfg["storageCriticalPercent"]
        remind = self.cfg["storageRemindHours"] * 3600
        for disk in disks:
            mount, percent = disk["mount"], disk["percent"]
            size, free = disk["size"], disk["free"]
            level = 2 if percent >= critical else 1 if percent >= warn else 0
            key = f"storage:{host}:{mount}"
            previous, sent = json.loads(self.bridge.state.get(key, "[0, 0]"))
            if level < previous:
                self.bridge.state.set(key, json.dumps([level, now]))
                continue
            if not level or (level == previous and (not remind or now - sent < remind)):
                continue
            status = "fail" if level == 2 else "warn"
            record = {"service": "storage-watch", "command": "disk", "host": host,
                      "status": status, "name": mount, "source": disk.get("device"),
                      "data": f"used={percent}%"}
            if any(matcher.takes(record) for matcher in self.bridge.skip):
                continue
            icon, colour = STATUS[status]
            label = "Storage critical" if level == 2 else "Storage warning"
            if mount == "/storage/emulated/0":
                mount = "Internal storage"
            elif self.hosts[host]["system"] == "android":
                mount = f"SD card {mount}"
            first = f"{icon} {host} · {mount} · {label} · {percent}% used"
            space = f"{megabytes(free / 2**20)} free of {megabytes(size / 2**20)}"
            formatted = f'<font color="{colour}"><b>{esc(first)}</b></font><br/>{esc(space)}'
            yield StorageAlert(key, level, f"{first}\n{space}", formatted, self.bridge.rules.important(record))

    async def check(self, host):
        disks = await self.read(host)
        for alert in self.alerts(host, disks, int(time.time())):
            await self.bridge.post(alert.body, alert.formatted, alert.notify)
            self.bridge.state.set(alert.key, json.dumps([alert.level, int(time.time())]))

    async def watch(self, host):
        while True:
            try:
                await self.check(host)
            except Exception:
                # A broken reading must never stop the other hosts or logins.
                log.exception("could not check storage on %s", host)
            await asyncio.sleep(60)


# --------------------------------------------------------------------------- matrix log


class Watcher:
    """Follow each source independently with a bounded replay on reconnect.

    The bridge remembers the records it has posted. A failed SSH reader can
    catch up without waiting for the hourly refresh or restarting other hosts.
    """

    def __init__(self, cfg, bridge):
        self.cfg = cfg
        self.bridge = bridge

    def env(self, tmp):
        env = dict(os.environ, NO_COLOR="1", MATRIX_COLOR="never",
                   MATRIX_LOG_REPLAY="1",
                   MATRIX_LOG_BACKLOG=str(self.cfg["backlog"]),
                   MATRIX_CURRENT_HOST_OVERRIDE=self.cfg["hostName"])
        if tmp:
            # matrix keeps the process group of every reader it starts in a
            # folder under TMPDIR; giving it its own lets stop() end the ones
            # it could not.
            env["TMPDIR"] = tmp
        return env

    async def kinds(self):
        """Every kind to follow: all, system, login, and each file kind."""
        names = []
        try:
            spec = json.loads(await capture([self.cfg["matrix"], "log", "--json"], 60, self.env(None)))
            names = [item["action"] for section in spec.get("sections", [])
                     if section.get("section") == "Kinds" for item in section.get("items", [])]
        except Exception as error:
            log.warning("could not list the kinds of matrix log (%s); following %s only",
                        error, " ".join(ALWAYS))
        # A kind this matrix does not know would end `matrix log` at once,
        # and with it every kind: ALWAYS only as far as it knows them.
        always = [kind for kind in ALWAYS if not names or kind in names]
        kinds = always + [name for name in names if name not in JOURNAL_KINDS]
        return [kind for kind in dict.fromkeys(kinds) if kind not in self.cfg["exclude"]]

    async def read_records(self, stream):
        while True:
            try:
                line = await stream.readline()
            except ValueError:
                continue    # a line over the limit, already thrown away
            if not line:
                return
            try:
                record = json.loads(line)
            except ValueError:
                continue
            if isinstance(record, dict):
                try:
                    self.bridge.ingest(record)
                except Exception as error:
                    log.error("could not take a record: %s", error)

    async def read_messages(self, stream):
        while True:
            try:
                line = await stream.readline()
            except ValueError:
                continue
            if not line:
                return
            message = line.decode("utf-8", "replace").strip()
            if message:
                log.info("matrix log: %s", message)

    async def until_restart(self, proc):
        refresh = self.cfg["refreshMinutes"] * 60
        try:
            await asyncio.wait_for(proc.wait(), timeout=refresh or None)
            return "it ended"
        except asyncio.TimeoutError:
            return "the regular restart"

    async def stop(self, proc, tmp):
        if proc.returncode is None:
            proc.terminate()
            try:
                await asyncio.wait_for(proc.wait(), 15)
            except asyncio.TimeoutError:
                proc.kill()
                await proc.wait()
        # On TERM matrix ends every reader itself. One it could not end
        # (because it was killed) is still listed in its folder.
        for root, _, files in os.walk(tmp):
            for name in files:
                try:
                    with open(os.path.join(root, name), encoding="utf-8") as handle:
                        group = int(handle.read().strip())
                    if group > 1:
                        os.killpg(group, signal.SIGKILL)
                except (OSError, ValueError):
                    pass
        shutil.rmtree(tmp, ignore_errors=True)

    async def run(self):
        while True:
            kinds = await self.kinds()
            tmp = tempfile.mkdtemp(prefix="matrix-bridge-")
            log.info("following matrix log %s", " ".join(kinds))
            proc = await asyncio.create_subprocess_exec(
                self.cfg["matrix"], "log", *kinds, "--watch", "--json",
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
                env=self.env(tmp), limit=4 * 1024 * 1024)
            readers = [asyncio.ensure_future(self.read_records(proc.stdout)),
                       asyncio.ensure_future(self.read_messages(proc.stderr))]
            try:
                reason = await self.until_restart(proc)
            finally:
                # Also when the bridge itself is stopping: the readers over
                # SSH must not outlive it.
                await self.stop(proc, tmp)
                for reader in readers:
                    reader.cancel()
            log.info("starting matrix log again: %s", reason)
            if reason == "it ended":
                await asyncio.sleep(2)


# --------------------------------------------------------------------------- main


async def serve(cfg):
    state = State(cfg["statePath"])
    async with aiohttp.ClientSession() as session:
        bot = await connect(session, cfg, state)
        log.info("logged in as %s", bot.user_id)
        try:
            await bot.set_display_name(cfg["displayName"])
        except Exception as error:
            log.warning("could not set the display name: %s", error)

        bridge = Bridge(cfg, state, bot)
        watcher = Watcher(cfg, bridge)
        # Made now rather than at the first record, so the invite is there
        # from the start.
        await bridge.room()
        if not state.get("announced"):
            kinds = await watcher.kinds()
            note = ("Watching every log of every machine: matrix log " + " ".join(kinds) + ". "
                    + bridge.describe() + " What happened before now is not posted.")
            await bridge.post(note, esc(note), False)
            state.set("announced", "1")
        await asyncio.gather(bridge.sender(), bridge.flusher(), bridge.summarizer(), watcher.run(),
                             SecurityNews(bridge).run(),
                             *(bridge.storage.watch(host) for host in bridge.storage.hosts))


async def dry_run(cfg, limit):
    """What the newest `limit` records would have become, posting nothing."""
    watcher = Watcher(cfg, None)
    kinds = await watcher.kinds()
    print(f"matrix log {' '.join(kinds)}: the newest {limit} records\n")
    out = await capture([cfg["matrix"], "log", *kinds, "--json", "--no-pager", "--limit", str(limit)],
                        900, watcher.env(None))
    records, hashes = [], set()
    for line in out.splitlines():
        try:
            record = json.loads(line)
        except ValueError:
            continue
        if isinstance(record, dict) and record_epoch(record) is not None:
            digest = record_hash(record)
            if digest not in hashes:
                hashes.add(digest)
                records.append(record)
    records.sort(key=record_epoch)

    # The bridge's own decisions, on a state that is thrown away.
    decider = Bridge(cfg, State(":memory:"), None)
    if decider.storage.hosts:
        print("Current storage alerts, ignoring past notifications:")
        hosts = decider.storage.hosts
        results = await asyncio.gather(*(decider.storage.read(host) for host in hosts))
        for host, disks in zip(hosts, results):
            if not disks:
                print(f"  {host} · no current reading")
                continue
            for alert in decider.storage.alerts(host, disks, int(time.time())):
                print("  " + alert.body.replace("\n", " · "))
    alone = collections.Counter()
    waited = collections.Counter()
    left_out = collections.Counter()
    alarms, notable, repeats, summed = [], [], 0, []
    shorts, visits, dropped = [], 0, collections.Counter()
    skipped = collections.Counter()
    now = time.time()
    for record in records:
        epoch = record_epoch(record)
        if decider.skipped(record):
            skipped[(text(record.get("host")) or "?", what(record))] += 1
            continue
        short = short_message(record, now)
        if decider.dropped(record, None, short):
            dropped[(text(record.get("host")) or "?", what(record))] += 1
            continue
        if decider.password_copy(record, epoch):
            continue
        if short:
            if decider.same_visit(short, epoch):
                visits += 1
            else:
                shorts.append(Item(record, epoch, "", False, None, decider.rules.urgent(record), short))
            continue
        if decider.summarizes(record, None):
            summed.append(Item(record, epoch, "", False))
            continue
        important, urgent, waits, repeat = decider.decide(record, epoch, None)
        item = Item(record, epoch, "", important, None, urgent)
        key = (text(record.get("host")) or "?", what(record))
        if not waits:
            alone[key] += 1
        elif in_digest(item, cfg["digestStatuses"]):
            waited[key] += 1
        else:
            left_out[key] += 1
        repeats += repeat
        if urgent:
            alarms.append(item)
        elif important:
            notable.append(item)

    merged = f", and {visits} more logins of the same visits" if visits else ""
    print(f"SSH alerts and machines going up or down, sent at once ({len(shorts)}{merged}):")
    for item in shorts[-40:]:
        print(("  🚨 " if item.urgent else "  ") + render_record(item, now)[0])
    if not shorts:
        print("  none")
    print(f"\nNot posted ({sum(dropped.values())}): routine SSH activity"
          + ("" if cfg["postFileChanges"] else ", file changes")
          + ("" if cfg["postErrors"] else ", failures and warnings") + ":")
    for (host, label), count in dropped.most_common(15):
        print(f"  {count:>6}  {host} · {label}")
    if skipped:
        print(f"\nNot posted at all (skip): {sum(skipped.values())} records")
        for (host, label), count in skipped.most_common(15):
            print(f"  {count:>6}  {host} · {label}")
    print(f"\nUrgent, would notify at once, each one ({len(alarms)}):")
    for item in alarms[-40:]:
        print("  " + render_record(item, now)[0].split("\n")[0])
    if not alarms:
        print("  none")
    print(f"\nImportant, would notify ({len(notable)}, alone or in a digest):")
    for item in notable[-40:]:
        print("  " + render_record(item, now)[0].split("\n")[0])
    if not notable:
        print("  none")
    if repeats:
        print(f"  and {repeats} more that were the same news again within "
              f"{cfg['repeatHours']} hours, posted quietly")
    print("\nEvery log: records sent one by one, those shown in a digest, and those left out")
    logs = set(alone) | set(waited) | set(left_out)
    width = max([len(f"{host} · {label}") for host, label in logs] + [10])
    for key in sorted(logs, key=lambda k: -(alone[k] + waited[k] + left_out[k])):
        label = f"{key[0]} · {key[1]}"
        print(f"  {label:<{width}}  {alone[key]:>6} alone  {waited[key]:>6} in digests"
              f"  {left_out[key]:>6} left out")
    if summed:
        print(f"\nFile changes (fct, fct-watch): {len(summed)} records, which come summed up every "
              f"{cfg['fileSummaryMinutes']} minutes. All of them in one summary:")
        message = render_summary(summed, now)
        for line in (message[0] if message else "nothing worth a line").split("\n"):
            print("  " + line)
    if cfg["newDeviceHosts"]:
        print("\nNew devices on the network are not shown here: that needs what the bridge has learned.")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--config", required=True)
    parser.add_argument("--test", type=int, nargs="?", const=1000, metavar="N",
                        help="show what the newest N records (1000) would become, posting nothing")
    args = parser.parse_args()

    logging.basicConfig(format="%(levelname)s %(message)s", level=logging.INFO, stream=sys.stdout)
    with open(args.config, encoding="utf-8") as handle:
        cfg = json.load(handle)

    try:
        if args.test is not None:
            return asyncio.run(dry_run(cfg, args.test))
        asyncio.run(serve(cfg))
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
''
