#!/usr/bin/env python3
"""What every tool group shares: the error the model reads, and small helpers
for arguments, times and short answers.

Its own module rather than part of agent_server.py, because that file runs as
__main__: a group importing `agent_server` would load it a second time, and
its ToolError would be a different class from the one the server catches.
"""

import datetime
from contextvars import ContextVar
import re
from zoneinfo import ZoneInfo

# Per request, so a concurrent, independently authenticated MCP connection
# does not inherit the shell's file permissions or change them.
assistant_request = ContextVar("assistant_request", default=False)


class ToolError(Exception):
    """A failure phrased for the model: what was wrong, and what to do instead."""


class ChoiceRequired(ToolError):
    """Stop this turn's actions and ask the user to choose."""


class ModelLimit(ToolError):
    """CLIProxyAPI refused a tool's model request."""

    def __init__(self, retry_after):
        super().__init__("Claude usage limit reached while reading the attachment.")
        self.retry_after = retry_after


# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------


def need(arguments, key, hint=None):
    """A required argument, or an error saying which one and why."""
    value = arguments.get(key)
    if value is None or (isinstance(value, str) and not value.strip()):
        raise ToolError(f"the {key} argument is required" + (f": {hint}" if hint else ""))
    return value.strip() if isinstance(value, str) else value


def choice(arguments, key, allowed, default=None):
    """An argument that must be one of a few words."""
    value = arguments.get(key, default)
    if value is None:
        raise ToolError(f"the {key} argument is required, one of: {', '.join(allowed)}")
    value = str(value).strip().lower()
    if value not in allowed:
        raise ToolError(f"{key} must be one of: {', '.join(allowed)} (got {value!r})")
    return value


def number(arguments, key, default, low=1, high=500):
    """An integer argument, kept inside [low, high] rather than refused."""
    value = arguments.get(key, default)
    try:
        value = int(value)
    except (TypeError, ValueError):
        return default
    return max(low, min(high, value))


def flag(arguments, key, default=False):
    """A yes/no argument. Small models send "true" as a string; that counts."""
    value = arguments.get(key, default)
    if isinstance(value, str):
        return value.strip().lower() in ("true", "yes", "1", "on")
    return bool(value)


# ---------------------------------------------------------------------------
# Answers
# ---------------------------------------------------------------------------


def clip(text, limit=4000):
    text = str(text)
    if len(text) <= limit:
        return text
    return text[:limit].rstrip() + f"\n… cut at {limit} characters ({len(text)} in all)."


def listing(rows, limit, noun="results", hint="ask for less to see the rest"):
    """Rows as lines, at most `limit` of them, saying how many were left out."""
    rows = list(rows)
    shown = rows[:limit]
    text = "\n".join(shown) if shown else f"No {noun}."
    if len(rows) > limit:
        text += f"\n… and {len(rows) - limit} more {noun}; {hint}."
    return text


# ---------------------------------------------------------------------------
# Times
# ---------------------------------------------------------------------------


WEEKDAYS = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
DURATION = re.compile(r"^\s*(\d+(?:\.\d+)?)\s*(s|sec|secs|seconds?|m|min|mins|minutes?|"
                      r"h|hr|hrs|hours?|d|days?|w|weeks?)\s*$", re.I)


def zone_of(name):
    try:
        return ZoneInfo(name or "UTC")
    except Exception:  # noqa: BLE001 -- an unknown zone falls back, not fails
        return ZoneInfo("UTC")


def seconds_of(text, default=None):
    """'90m', '5 hours', '2d', '1w' -> seconds. A bare number is minutes."""
    if text is None or text == "":
        return default
    if isinstance(text, (int, float)):
        return int(text) * 60
    match = DURATION.match(str(text))
    if not match:
        raise ToolError(f"cannot read {text!r} as a length of time; use e.g. 30m, 5h, 2d")
    amount, unit = float(match.group(1)), match.group(2).lower()
    scale = {"s": 1, "m": 60, "h": 3600, "d": 86400, "w": 604800}[
        "m" if unit.startswith("mi") or unit == "m" else unit[0]]
    return int(amount * scale)


def parse_when(text, zone, end_of_day=False):
    """A date or time as a person or a model writes it, in the user's zone.

    ISO forms ("2026-10-08", "2026-10-08 15:30", with T, Z or an offset) and
    the words a small model reaches for anyway: now, today, tomorrow,
    yesterday, a weekday (the next one), "+3d" / "-2h". A bare date is
    midnight, or the end of that day when it closes a range.
    """
    if isinstance(text, datetime.datetime):
        return text if text.tzinfo else text.replace(tzinfo=zone)
    value = str(text or "").strip().lower().replace("/", "-")
    if not value:
        raise ToolError("a date is required")
    now = datetime.datetime.now(zone)
    today = now.replace(hour=0, minute=0, second=0, microsecond=0)

    def day(base):
        if end_of_day:
            return base.replace(hour=23, minute=59, second=59)
        return base

    words = {"today": 0, "tomorrow": 1, "yesterday": -1}
    if value == "now":
        return now
    if value in words:
        return day(today + datetime.timedelta(days=words[value]))
    if value in WEEKDAYS:
        ahead = (WEEKDAYS.index(value) - today.weekday()) % 7 or 7
        return day(today + datetime.timedelta(days=ahead))
    if value[:1] in "+-" and value[1:]:
        delta = seconds_of(value[1:])
        return now + datetime.timedelta(seconds=delta if value[0] == "+" else -delta)

    # "tomorrow 15:00", "friday 9:30"
    parts = value.split()
    if len(parts) == 2 and (parts[0] in words or parts[0] in WEEKDAYS) and ":" in parts[1]:
        base = parse_when(parts[0], zone)
        hour, minute = (int(x) for x in parts[1].split(":")[:2])
        return base.replace(hour=hour, minute=minute)

    if len(value) == 10:
        try:
            base = datetime.datetime.combine(datetime.date.fromisoformat(value),
                                             datetime.time(0, 0), tzinfo=zone)
        except ValueError:
            raise ToolError(f"cannot read {text!r} as a date; use YYYY-MM-DD")
        return day(base)

    candidate = value.replace(" ", "T").upper()
    if candidate.endswith("Z"):
        candidate = candidate[:-1] + "+00:00"
    if candidate.count(":") == 1 and "+" not in candidate[10:]:
        candidate += ":00"
    try:
        moment = datetime.datetime.fromisoformat(candidate)
    except ValueError:
        raise ToolError(f"cannot read {text!r} as a time; use YYYY-MM-DD HH:MM")
    return moment if moment.tzinfo else moment.replace(tzinfo=zone)


def is_date_only(text):
    value = str(text or "").strip().lower()
    return len(value) == 10 or value in ("today", "tomorrow", "yesterday") or value in WEEKDAYS


def ago(epoch, now=None):
    """Seconds since `epoch` as '5m ago', '3h ago', '2d ago'."""
    now = now or datetime.datetime.now().timestamp()
    seconds = max(0, int(now - float(epoch)))
    if seconds < 90:
        return f"{seconds}s ago"
    if seconds < 5400:
        return f"{seconds // 60}m ago"
    if seconds < 172800:
        return f"{seconds // 3600}h ago"
    return f"{seconds // 86400}d ago"


def local_time(epoch, zone, with_date=True):
    moment = datetime.datetime.fromtimestamp(float(epoch), zone)
    return moment.strftime("%a %d %b %H:%M" if with_date else "%H:%M")
