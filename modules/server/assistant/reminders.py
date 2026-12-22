#!/usr/bin/env python3
"""The evening before: tomorrow's events, posted in a Matrix room.

A timer starts this once a day at `time` (21:00). It reads the next day's
events from the calendars named in services.assistant.reminders.calendars, in
the agent tools' Nextcloud account, and posts them as one message, as the
assistant's Matrix user, in the room `room`: the assistant's own room of that
name when it has one, else a room made on the first run with the assistant's
allowed senders invited. A day with nothing on posts nothing.

Nextcloud unrolls repeating events, so a monthly payment is reminded every
month, and only events that start on the day count: a trip that began
yesterday was reminded the evening before it began.

A run that comes late -- the machine was off at 21:00, and systemd catches
the timer up when it is back -- reminds the day it missed: after midnight
that is the day that has begun, said as "Today". Each day is reminded once
(the state file), so starting it again by hand posts nothing new.

The room is made, with the allowed senders invited, by `--setup` when the
machine starts, well before the first reminder: the agent tools accept the
assistant's invitations as the user, so the user is in it by then and the
first reminder notifies like any other message.

    reminders.py --config FILE               the evening run
    reminders.py --config FILE --setup       make the room, if it is missing
    reminders.py --config FILE --test [DAY]  what DAY (tomorrow) would post
    reminders.py --config FILE --test ping   post a test message in the room now
"""

import argparse
import asyncio
import datetime
import html
import json
import logging
import os
import sys
from zoneinfo import ZoneInfo

import aiohttp

from matrix_client import Matrix
from nextcloud_api import Nextcloud, NextcloudError, parse_ics, parse_ics_time

log = logging.getLogger("reminders")


def load_json(path, default):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except FileNotFoundError:
        return default


def save_json(path, value):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    temporary = path + ".tmp"
    with open(temporary, "w", encoding="utf-8") as handle:
        json.dump(value, handle, indent=2)
    os.replace(temporary, path)


def day_to_remind(now, at):
    """Tomorrow from `at` on; before it, today, for a late run catching up."""
    if now.time() >= at:
        return now.date() + datetime.timedelta(days=1)
    return now.date()


def one_line(text):
    return " ".join(str(text).split())


async def events_on(cloud, names, day, zone):
    """The events of the calendars `names` that start on `day`, all-day ones
    first, and the names no calendar has."""
    start = datetime.datetime.combine(day, datetime.time(0), tzinfo=zone)
    # A day of margin either side: an all-day event is a date with no zone,
    # which the server places at midnight UTC. Whether it is this day's is
    # decided below, in the user's zone.
    window = (start - datetime.timedelta(days=1), start + datetime.timedelta(days=2))
    calendars = await cloud.calendars()
    events, missing = [], []
    for name in names:
        calendar = next((c for c in calendars if c["name"].casefold() == name.casefold()), None)
        if calendar is None:
            missing.append(name)
            continue
        if "VEVENT" not in calendar["components"]:
            log.warning("%s holds tasks, not events: nothing in it is reminded", calendar["name"])
            continue
        for obj in await cloud.calendar_query(calendar["href"], "VEVENT", *window, expand=True):
            parsed = parse_ics(obj["ics"])
            for event in parsed.all("VEVENT") if parsed else []:
                begins, all_day = parse_ics_time(event.raw("DTSTART"), event.params("DTSTART"), zone)
                if not begins or begins[:10] != day.isoformat():
                    continue
                if (event.value("STATUS") or "").upper() == "CANCELLED":
                    continue
                ends, _ = parse_ics_time(event.raw("DTEND"), event.params("DTEND"), zone)
                events.append({
                    "calendar": calendar["name"],
                    "summary": one_line(event.value("SUMMARY") or "(no title)"),
                    "start": begins, "end": ends or "", "allDay": all_day,
                    "location": one_line(event.value("LOCATION") or ""),
                    "notes": (event.value("DESCRIPTION") or "").strip(),
                })
    events.sort(key=lambda e: (not e["allDay"], e["start"], e["summary"].casefold()))
    return events, missing


def message(day, today, events, several):
    """The reminder, as plain text and as HTML."""
    head = f"{'Today' if day == today else 'Tomorrow'}, {day:%A} {day.day} {day:%B}"
    rows = []
    for event in events:
        if event["allDay"]:
            when = "All day"
        elif event["end"][:10] == event["start"][:10] and event["end"] != event["start"]:
            when = f"{event['start'][11:]}–{event['end'][11:]}"
        else:
            when = event["start"][11:]
        what = event["summary"]
        if event["location"]:
            what += f", at {event['location']}"
        note = one_line(event["notes"].splitlines()[0])[:120] if event["notes"] else ""
        if note:
            what += f" — {note}"
        if several:
            what += f"  [{event['calendar']}]"
        rows.append((when, what))
    plain = head + ":\n" + "\n".join(f"• {when}  {what}" for when, what in rows)
    formatted = (f"<b>{html.escape(head)}</b><ul>"
                 + "".join(f"<li><b>{html.escape(when)}</b> {html.escape(what)}</li>"
                           for when, what in rows)
                 + "</ul>")
    return plain, formatted


async def room_for(matrix, config, state):
    """The assistant's own room of that name, or this program's, made the
    first time with the assistant's allowed senders invited."""
    name = config["room"]
    assistant_rooms = load_json(config["assistantRooms"], {})
    if name in assistant_rooms:
        return assistant_rooms[name]
    rooms = state.setdefault("rooms", {})
    if name not in rooms:
        rooms[name] = await matrix.create_room(name, config["owners"])
        save_json(config["statePath"], state)
        log.info("made the room %s (%s)", name, rooms[name])
    return rooms[name]


async def in_room(config, act):
    """Log in as the assistant, act(matrix, room), log out again."""
    state = load_json(config["statePath"], {})
    async with aiohttp.ClientSession() as session:
        matrix = await Matrix.login(session, config["homeserver"], config["login"], config["password"])
        try:
            room = await room_for(matrix, config, state)
            await act(matrix, room)
        finally:
            # A login each time: its device goes again, rather than piling up.
            try:
                await matrix._request("POST", "logout", json_body={})
            except Exception:  # noqa: BLE001 -- a device left behind is harmless
                pass


async def setup(config):
    async def nothing(_matrix, room):
        log.info("the room %s is %s", config["room"], room)
    await in_room(config, nothing)


async def ping(config):
    calendars = ", ".join(config["calendars"])
    plain = (f"Test: reminders arrive in this room at {config['time']} the evening before a day "
             f"with events in {calendars}.")

    async def post(matrix, room):
        await matrix.send_html(room, plain, html.escape(plain))
        print(f"Posted a test message in {config['room']} ({room}).")
    await in_room(config, post)


async def run(config, test=False, day=None):
    zone = ZoneInfo(config["timezone"])
    now = datetime.datetime.now(zone)
    if day is None:
        day = now.date() + datetime.timedelta(days=1) if test else \
            day_to_remind(now, datetime.time.fromisoformat(config["time"]))
    state = load_json(config["statePath"], {})
    if not test and state.get("last", "") >= day.isoformat():
        log.info("%s was reminded already", day)
        return

    nextcloud = config["nextcloud"]
    async with aiohttp.ClientSession() as session:
        cloud = Nextcloud(session, nextcloud["url"], nextcloud["user"], nextcloud["password"],
                          config["timezone"])
        events, missing = await events_on(cloud, config["calendars"], day, zone)
        for name in missing:
            log.warning("there is no calendar called %r in %s's Nextcloud", name, nextcloud["user"])
        plain, formatted = message(day, now.date(), events, len(config["calendars"]) > 1)

        if test:
            print(plain if events else
                  f"Nothing on {day:%A} {day.day} {day:%B} in {', '.join(config['calendars'])}; "
                  "nothing would be posted.")
            return

    if events:
        async def post(matrix, room):
            await matrix.send_html(room, plain, formatted)
        await in_room(config, post)
        log.info("reminded %d events of %s", len(events), day)
    else:
        log.info("nothing on %s in %s", day, ", ".join(config["calendars"]))
    # Read again: in_room may have noted a room it made.
    state = load_json(config["statePath"], {})
    state["last"] = day.isoformat()
    save_json(config["statePath"], state)


def parse_day(text):
    value = (text or "").strip().lower()
    today = datetime.date.today()
    if value in ("", "tomorrow"):
        return None
    if value == "today":
        return today
    try:
        return datetime.date.fromisoformat(value)
    except ValueError:
        raise SystemExit(f"cannot read {text!r} as a day; use YYYY-MM-DD")


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--config", required=True)
    parser.add_argument("--test", nargs="?", const="", metavar="DAY",
                        help="print what DAY (YYYY-MM-DD, default tomorrow) would post; post nothing. "
                             "'ping' posts a test message in the room instead")
    parser.add_argument("--setup", action="store_true", help="make the room if it is missing")
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
    with open(args.config, encoding="utf-8") as handle:
        config = json.load(handle)
    test = args.test is not None
    try:
        if args.setup:
            asyncio.run(setup(config))
        elif test and args.test.strip().lower() == "ping":
            asyncio.run(ping(config))
        else:
            asyncio.run(run(config, test=test, day=parse_day(args.test) if test else None))
    except NextcloudError as error:
        log.error("%s", error)
        sys.exit(1)
    except KeyboardInterrupt:
        sys.exit(0)


if __name__ == "__main__":
    main()
