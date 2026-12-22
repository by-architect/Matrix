#!/usr/bin/env python3
"""Nextcloud tools for the agent: calendar, tasks, contacts, files, search.

Six tools, each with an `op`, rather than twenty small ones: every tool the
model is given costs room in its prompt, and a small model chooses better
among a few. Each read asks Nextcloud for exactly what is wanted -- a date
range, a title word, open tasks only -- and answers with one short line per
item, at most a screenful, saying when there is more.

Changing or removing something takes the item's id, or a few words of its
title: the title is searched for and used when it names exactly one item, and
when it names several the matches come back with their ids to choose from.
That replaces the old "list everything first, then pick an id" dance, which
was the slowest thing the assistant did.

A new event goes to the default calendar (`defaultCalendar`, Reminders)
unless another is named, and that calendar is made when it is missing: the
evening-before reminders (assistant/reminders.nix) read it. An event can carry
alarms (`remind`), which the phone's calendar rings. A new task goes to the
default task list (`defaultTaskList`, Main), made the same way, with the tag
that fits it best: the tags in use are in the tool's description, refreshed
every few minutes, and a task added without one gets the tag its words share
with the tasks already carrying it, when one clearly fits.

Any file can be read: text as it is, and PDFs, Office files, pictures and
recordings through the file reader (file_reader.py). The chat tools save
attachments into Nextcloud through `context.shared["nextcloud"]`.

Times go in and come out in the user's time zone; stored in UTC (see
nextcloud_api.py for why).
"""

import asyncio
import datetime
import json
import logging
import re
import time
import unicodedata
from urllib.parse import unquote

from agent_common import (ChoiceRequired, ToolError, assistant_request, choice, clip, flag, is_date_only, need, number,
                          parse_when, seconds_of)
from file_reader import decode, sniff
from user_files import user_path
from nextcloud_api import (NextcloudError, Nextcloud, alarm, alarms_of, categories_of,
                           main_component, new_calendar, new_event, new_todo, now_utc,
                           parse_ics, parse_ics_time, serialize, set_categories, set_time,
                           touch, utc_stamp, vcard)

log = logging.getLogger("agent-tools.nextcloud")

REPEATS = {
    "daily": "FREQ=DAILY",
    "weekly": "FREQ=WEEKLY",
    "fortnightly": "FREQ=WEEKLY;INTERVAL=2",
    "monthly": "FREQ=MONTHLY",
    "yearly": "FREQ=YEARLY",
    "annually": "FREQ=YEARLY",
}

PRIORITIES = {"high": 1, "medium": 5, "normal": 5, "low": 9, "none": 0}

# The sandbox can write directly to its socket, bypassing the command parser.
# Keep this interface independent of any future additions to the agent tool.
TASK_FIELDS = {"title", "notes", "due", "priority", "tags"}
SHELL_TASK_FIELDS = {
    "list": {"list", "text", "tag", "due_before", "include_done"},
    "add": TASK_FIELDS | {"list"},
    "edit": TASK_FIELDS | {"task", "reopen"},
    "done": {"task"},
}


def shell_task_arguments(query):
    if not isinstance(query, dict) or not isinstance(query.get("op"), str):
        raise ToolError("Invalid task request.")
    op = query["op"]
    if op not in SHELL_TASK_FIELDS or query.keys() - {"op"} - SHELL_TASK_FIELDS[op]:
        raise ToolError("Use matrix tasks list, add, edit or done.")
    for key, value in query.items():
        if key in ("include_done", "reopen"):
            if not isinstance(value, bool):
                raise ToolError(f"Expected a yes or no value for {key}.")
        elif not isinstance(value, str) or "\r" in value or "\x00" in value:
            raise ToolError(f"Invalid task field {key}.")
    if "priority" in query and query["priority"] not in PRIORITIES:
        raise ToolError("Use high, medium, low or none for priority.")
    if "title" in query:
        need(query, "title")
    if op == "edit" and not query.get("reopen") and not TASK_FIELDS.intersection(query):
        raise ToolError("Specify a field to edit or use --reopen.")
    return {**query, "op": "change" if op == "edit" else op}


# Words too common to say which tag a task belongs under (English, Turkish).
STOPWORDS = set("""
the and for with from that this into onto over your you are was were will shall have has had not
but all any can get got make made take put use add new old about after before when what which who
bir ile icin ve veya ama gibi daha cok cok az her hem bu su o ne de da ki mi mu ise olan olarak
sonra once kadar icin gore yap yapmak yapilacak eklemek ekle
""".split())


def nc_errors(handler):
    """Nextcloud's refusals reach the model as tool errors, not crashes."""
    async def wrapped(arguments):
        try:
            return await handler(arguments)
        except NextcloudError as error:
            if assistant_request.get() and error.status == 412:
                raise ChoiceRequired("The destination exists or the item changed. Ask before continuing.") from error
            raise ToolError(str(error))
    wrapped.__name__ = handler.__name__
    return wrapped


def words_of(text):
    """The words that say what something is about: folded (ı, ş, é …),
    three letters or more, without the common ones."""
    # CamelCase tags ("MatrixProject", "DMSPlugins") are words too.
    text = re.sub(r"(?<=[a-z])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])", " ", str(text or ""))
    folded = unicodedata.normalize("NFKD", text.casefold().replace("ı", "i"))
    folded = "".join(char for char in folded if not unicodedata.combining(char))
    return {word for word in re.findall(r"[a-z0-9]+", folded) if len(word) >= 3 and word not in STOPWORDS}


def tags_in(text):
    return [tag.strip().lstrip("#").strip() for tag in str(text or "").split(",") if tag.strip().lstrip("#").strip()]


def duration_trigger(seconds):
    """Seconds before the start as an iCalendar duration: 5400 -> -PT1H30M."""
    days, rest = divmod(int(seconds), 86400)
    hours, rest = divmod(rest, 3600)
    minutes = rest // 60
    clock = (f"{hours}H" if hours else "") + (f"{minutes}M" if minutes else "")
    trigger = "-P" + (f"{days}D" if days else "") + (f"T{clock}" if clock else "")
    return trigger if trigger != "-P" else "-PT0M"


def file_path(path):
    path = path.strip().strip("/")
    if assistant_request.get() and path and not user_path(path.split("/")):
        raise ToolError("Choose a user file outside private folders.")
    return path


def check_reference(reference, collection):
    if assistant_request.get() and (not reference.startswith("/remote.php/dav/" + collection + "/")
            or not unquote(reference).isprintable()
            or any(part in ("..", ".") for part in unquote(reference).split("/"))
            or any(c in unquote(reference) for c in ("%", "?", "#", "\\"))):
        raise ToolError("Use the exact identifier returned by Nextcloud.")


def register(registry, config, context):
    nc = {}
    default_calendar = config.get("defaultCalendar")
    default_task_list = config.get("defaultTaskList")
    known = {"tags": {}, "at": 0.0}       # tag -> titles of tasks carrying it

    def cloud():
        # Made on first use: the HTTP session exists only once the server runs.
        if "client" not in nc:
            nc["client"] = Nextcloud(context.session, config["url"], config["user"],
                                     config["password"], context.timezone)
        return nc["client"]

    def when(text, end_of_day=False):
        return parse_when(text, cloud().zone, end_of_day)

    # -------------------------------------------- for the other tool groups
    class Files:
        """Nextcloud's files for the chat tools: an attachment saved, a file sent."""

        async def read_bytes(self, path):
            try:
                data, _ = await cloud().files_read_bytes(file_path(path))
            except NextcloudError as error:
                raise ToolError(str(error))
            return data

        async def write_bytes(self, path, data, mime=None):
            """Saved under `path`, or beside it as "name (2).ext" when that is
            taken: nothing of the user's is written over."""
            path = file_path(path)
            stem, dot, ext = path.rpartition(".")
            if not dot or "/" in ext or " " in ext or len(ext) > 8:
                stem, ext = path, ""
            candidate, count = path, 1
            try:
                while await cloud().files_exists(candidate):
                    if assistant_request.get():
                        raise ChoiceRequired("A file already exists there. Which new name should I use?")
                    count += 1
                    candidate = f"{stem} ({count})" + (f".{ext}" if ext else "")
                return await cloud().files_write_bytes(candidate, data, mime, create=assistant_request.get())
            except NextcloudError as error:
                if assistant_request.get() and error.status == 412:
                    raise ChoiceRequired("That destination has been taken. Which new name should I use?") from error
                raise ToolError(str(error))

    context.shared["nextcloud"] = Files()
    context.shared["nextcloud_client"] = cloud

    # ------------------------------------------------------------- helpers

    async def collections(component, name=None, writable=False):
        found = [c for c in await cloud().calendars() if component in c["components"]]
        if writable:
            found = [c for c in found if c["writable"]]
        if name:
            wanted = name.strip().casefold()
            exact = [c for c in found if c["name"].casefold() == wanted]
            found = exact or [c for c in found if wanted in c["name"].casefold()
                              or wanted in c["href"].casefold()]
            if not found:
                every = [c["name"] for c in await cloud().calendars() if component in c["components"]]
                thing = "task list" if component == "VTODO" else "calendar"
                raise ToolError(f"no {thing} called {name!r}. There are: {', '.join(every)}")
        return found

    async def target(component, name):
        found = await collections(component, name, writable=True)
        if not found:
            thing = "task list" if component == "VTODO" else "calendar"
            raise ToolError(f"this account has no {thing} that can be written to")
        return single_collection(found)

    def single_collection(found):
        if len(found) != 1:
            raise ChoiceRequired("Which collection?\n" + "\n".join(
                f"{c['name']}  {c['href']}" for c in found))
        return found[0]

    async def default_collection(component, name, default):
        """Where something new goes: the collection named, or else the default
        one, made on first use when it is missing."""
        if name or not default:
            return await target(component, name)
        wanted = default.casefold()
        matches = [c for c in await cloud().calendars() if c["name"].casefold() == wanted
                   and component in c["components"] and c["writable"]]
        if matches:
            return single_collection(matches)
        return await cloud().make_calendar(default, ("VEVENT", "VTODO") if component == "VEVENT" else ("VTODO",))

    def describe_vevent(event, href, calendar_name):
        start, all_day = parse_ics_time(event.raw("DTSTART"), event.params("DTSTART"), cloud().zone)
        end, _ = parse_ics_time(event.raw("DTEND"), event.params("DTEND"), cloud().zone)
        return {
            "id": href, "calendar": calendar_name,
            "summary": event.value("SUMMARY", "(no title)"),
            "start": start or "", "end": end or "", "allDay": all_day,
            "location": event.value("LOCATION"),
            # An unrolled occurrence carries RECURRENCE-ID rather than the rule.
            "repeats": event.raw("RRULE") or event.get("RECURRENCE-ID") is not None,
            "alarms": alarms_of(event, cloud().zone),
        }

    def describe_event(obj, calendar_name=None):
        calendar = parse_ics(obj["ics"])
        event = main_component(calendar, "VEVENT")
        if event is None:
            return None
        return describe_vevent(event, obj["href"], calendar_name)

    def event_line(event):
        when_text = event["start"] if event["allDay"] else (
            f"{event['start']}–{event['end'][11:]}" if event["end"][:10] == event["start"][:10]
            else f"{event['start']} – {event['end']}")
        extra = []
        if event["allDay"]:
            extra.append("all day")
        if event["location"]:
            extra.append(f"at {event['location']}")
        if event["repeats"]:
            extra.append("repeats")
        if event.get("alarms"):
            extra.append("alarm " + ", ".join(event["alarms"]))
        if event["calendar"]:
            extra.append(f"[{event['calendar']}]")
        details = f"  ({', '.join(extra)})" if extra else ""
        return f"{when_text}  {event['summary']}{details}  id={event['id']}"

    def describe_task(obj, list_name=None):
        calendar = parse_ics(obj["ics"])
        todo = main_component(calendar, "VTODO")
        if todo is None:
            return None
        due, _ = parse_ics_time(todo.raw("DUE"), todo.params("DUE"), cloud().zone)
        priority = todo.value("PRIORITY")
        status = todo.value("STATUS", "NEEDS-ACTION")
        return {
            "id": obj["href"], "list": list_name, "summary": todo.value("SUMMARY", "(no title)"),
            "due": due or "", "done": status == "COMPLETED" or todo.get("COMPLETED") is not None,
            "priority": int(priority) if priority and priority.isdigit() else 0,
            "notes": (todo.value("DESCRIPTION") or "")[:120],
            "tags": categories_of(todo),
        }

    def task_line(task):
        flags = []
        if task["due"]:
            flags.append(f"due {task['due']}")
        if task["priority"] and task["priority"] <= 4:
            flags.append("high priority")
        if task["done"]:
            flags.append("done")
        if task["list"]:
            flags.append(f"[{task['list']}]")
        details = f"  ({', '.join(flags)})" if flags else ""
        tags = "".join(f" #{tag}" for tag in task.get("tags") or [])
        return f"{task['summary']}{tags}{details}  id={task['id']}"

    async def find_events(start, end, text=None, calendar=None):
        """Every occurrence in the range: a repeating event is unrolled by the
        server (expand), so a monthly payment shows on its day this month,
        not on the day it was first made."""
        events = []
        for cal in await collections("VEVENT", calendar):
            for obj in await cloud().calendar_query(cal["href"], "VEVENT", start, end, text=text, expand=True):
                parsed = parse_ics(obj["ics"])
                for event in parsed.all("VEVENT") if parsed else []:
                    events.append(describe_vevent(event, obj["href"], cal["name"]))
        events.sort(key=lambda e: e["start"])
        return events

    async def find_tasks(text=None, task_list=None, open_only=True):
        tasks = []
        for cal in await collections("VTODO", task_list):
            for obj in await cloud().calendar_query(cal["href"], "VTODO", text=text, open_only=open_only):
                described = describe_task(obj, cal["name"])
                if described:
                    tasks.append(described)
        # Undated tasks last: "some day" above "due today" is a list nobody
        # reads to the bottom of.
        tasks.sort(key=lambda t: (t["due"] == "", t["due"], t["priority"] or 9))
        return tasks

    async def one(component, reference, text_search, by_id=None):
        """The single event or task `reference` means: an id, or title words."""
        by_id = by_id or cloud().get_object
        reference = str(reference).strip()
        if reference.startswith("/") or reference.startswith("http"):
            check_reference(reference, "calendars")
            return await by_id(reference)
        matches = await text_search(reference)
        # A repeating event comes once per occurrence; it is one thing to change.
        matches = list({m["id"]: m for m in reversed(matches)}.values())[::-1]
        if not matches:
            raise ToolError(f"nothing found titled like {reference!r}")
        exact = [m for m in matches if m["summary"].casefold() == reference.casefold()]
        if len(exact) == 1 or len(matches) == 1:
            return await by_id((exact or matches)[0]["id"])
        line = event_line if component == "VEVENT" else task_line
        raise ChoiceRequired("several match; ask which one:\n" + "\n".join(line(m) for m in matches[:10]))

    def repeat_rule(text):
        rule = str(text).strip()
        return REPEATS.get(rule.casefold(), rule.upper())

    def alarms_from(text, title):
        """VALARMs from "1h, 30m, 1d" (before the start) or a time
        ("2026-10-14 22:00"); [] for "none"."""
        made = []
        for item in (part.strip() for part in str(text).split(",")):
            if not item:
                continue
            if item.casefold() in ("none", "no", "never", "off"):
                return []
            try:
                made.append(alarm(duration_trigger(seconds_of(item)), title))
            except ToolError:
                moment = when(item)
                made.append(alarm(utc_stamp(moment), title, ";VALUE=DATE-TIME"))
        return made

    def set_alarms(event, text):
        event.children = [child for child in event.children if child.name != "VALARM"]
        event.children += alarms_from(text, event.value("SUMMARY", "Reminder"))

    # ------------------------------------------------------------ calendar
    into = (f" A new event goes into the {default_calendar} calendar unless calendar names another: "
            "anything the user says is on a day -- an appointment, exam, meeting, class, program, "
            "trip, payment, 'there is X on Friday' -- is added there without asking, and the user "
            "is messaged about it at 21:00 the evening before." if default_calendar else "")

    @registry.tool(
        "calendar",
        "The user's Nextcloud calendar. op=list: events between from and to (default today and "
        "the next 7 days), optionally only those whose title contains text. op=add: new event "
        f"(title, start; end, all_day, calendar, location, notes, repeat, remind optional).{into} "
        "remind = alarms the phone rings: '1h', '30m', '1d' before the start, or a time "
        "('2026-10-14 22:00'); several with commas -- use it when the user wants a reminder "
        "rather than adding a second event. op=change: event = an id or title words, then only "
        "the fields to change (calendar= moves it to that calendar; remind=none drops its "
        "alarms). op=remove: event. op=calendars: the calendars there are. Dates: YYYY-MM-DD or "
        "YYYY-MM-DD HH:MM in the user's time zone (today/tomorrow also work).",
        {
            "op": {"type": "string", "enum": ["list", "add", "change", "remove", "calendars"]},
            "from": {"type": "string"}, "to": {"type": "string"},
            "text": {"type": "string", "description": "For list: words in the title"},
            "event": {"type": "string", "description": "For change/remove: id or title words"},
            "title": {"type": "string"},
            "start": {"type": "string"}, "end": {"type": "string"},
            "all_day": {"type": "boolean"},
            "calendar": {"type": "string", "description": (
                f"Calendar name (default {default_calendar})" if default_calendar else "Calendar name")},
            "location": {"type": "string"}, "notes": {"type": "string"},
            "repeat": {"type": "string", "description": "daily, weekly, monthly, yearly, none, or an RRULE"},
            "remind": {"type": "string", "description": "Alarms: 1h, 30m, 1d before, or a time; none removes"},
        }, ["op"], timeout=60, read_only=False)
    @nc_errors
    async def calendar(arguments):
        op = choice(arguments, "op", ["list", "add", "change", "remove", "calendars"], "list")
        if op == "calendars":
            rows = [f"{c['name']}: {'events' if 'VEVENT' in c['components'] else ''}"
                    f"{' tasks' if 'VTODO' in c['components'] else ''}"
                    f"{'' if c['writable'] else ' (read-only)'}" for c in await cloud().calendars()]
            return "\n".join(rows)

        if op == "list":
            start = when(arguments.get("from") or "today")
            end = when(arguments["to"], end_of_day=True) if arguments.get("to") else \
                start + datetime.timedelta(days=7)
            if end <= start:
                raise ToolError("to must be after from")
            if (end - start).days > 400:
                raise ToolError("ask for at most a year at a time")
            events = await find_events(start, end, arguments.get("text"), arguments.get("calendar"))
            head = f"{len(events)} events from {start:%a %d %b} to {end:%a %d %b}"
            if arguments.get("text"):
                head += f" with {arguments['text']!r} in the title"
            more = f"\n… {len(events) - 40} more; ask for a shorter range" if len(events) > 40 else ""
            return head + ":\n" + ("\n".join(event_line(e) for e in events[:40]) or "none") + more

        if op == "add":
            title = need(arguments, "title")
            raw_start = need(arguments, "start", "YYYY-MM-DD HH:MM, or YYYY-MM-DD for all day")
            all_day = flag(arguments, "all_day") or is_date_only(raw_start)
            start = when(raw_start)
            if arguments.get("end"):
                end = when(arguments["end"])
                if all_day:
                    # DTEND is exclusive for dates: "ending on Friday" means
                    # through Friday, so the stored date is the Saturday.
                    end = end + datetime.timedelta(days=1)
            else:
                end = start + (datetime.timedelta(days=1) if all_day else datetime.timedelta(hours=1))
            cal = await default_collection("VEVENT", arguments.get("calendar"), default_calendar)
            event = new_event()
            event.set_text("SUMMARY", title)
            set_time(event, "DTSTART", start, all_day)
            set_time(event, "DTEND", end, all_day)
            if arguments.get("location"):
                event.set_text("LOCATION", arguments["location"])
            if arguments.get("notes"):
                event.set_text("DESCRIPTION", arguments["notes"])
            if arguments.get("repeat") and str(arguments["repeat"]).lower() not in ("none", "never"):
                event.set("RRULE", repeat_rule(arguments["repeat"]))
            if arguments.get("remind"):
                set_alarms(event, arguments["remind"])
            event.set("LAST-MODIFIED", utc_stamp(now_utc()))
            href = cal["href"].rstrip("/") + "/" + event.value("UID") + ".ics"
            await cloud().put_object(href, serialize(new_calendar(event)), create=True)
            return f"Added to {cal['name']}: " + event_line(describe_event(
                {"href": href, "ics": serialize(new_calendar(event))}, cal["name"]))

        reference = need(arguments, "event", "an id from op=list, or words of the title")

        async def by_title(words):
            now = datetime.datetime.now(cloud().zone)
            return await find_events(now - datetime.timedelta(days=60),
                                     now + datetime.timedelta(days=400), words)

        obj = await one("VEVENT", reference, by_title)
        calendar_obj = parse_ics(obj["ics"])
        event = main_component(calendar_obj, "VEVENT")
        if event is None:
            raise ToolError("that id is not an event")
        if op == "remove":
            summary = event.value("SUMMARY", "(no title)")
            await cloud().delete_object(obj["href"])
            return f"Removed {summary}."

        _, was_all_day = parse_ics_time(event.raw("DTSTART"), event.params("DTSTART"), cloud().zone)
        all_day = flag(arguments, "all_day", was_all_day) if "all_day" in arguments else was_all_day
        changed = False
        if arguments.get("title"):
            event.set_text("SUMMARY", arguments["title"])
            changed = True
        if arguments.get("location") is not None:
            event.set_text("LOCATION", arguments["location"])
            changed = True
        if arguments.get("notes") is not None:
            event.set_text("DESCRIPTION", arguments["notes"])
            changed = True
        if arguments.get("start"):
            old_start, _ = parse_ics_time(event.raw("DTSTART"), event.params("DTSTART"), cloud().zone)
            old_end, _ = parse_ics_time(event.raw("DTEND"), event.params("DTEND"), cloud().zone)
            new_start = when(arguments["start"])
            set_time(event, "DTSTART", new_start, all_day)
            if not arguments.get("end") and old_start and old_end and not was_all_day:
                # Moving an event keeps its length.
                length = when(old_end) - when(old_start)
                set_time(event, "DTEND", new_start + length, all_day)
            changed = True
        if arguments.get("end"):
            set_time(event, "DTEND", when(arguments["end"]), all_day)
            changed = True
        if arguments.get("repeat") is not None:
            if str(arguments["repeat"]).strip().casefold() in ("", "none", "never"):
                event.remove("RRULE")
            else:
                event.set("RRULE", repeat_rule(arguments["repeat"]))
            changed = True
        if arguments.get("remind") is not None:
            set_alarms(event, arguments["remind"])
            changed = True
        # Resolve the destination before writing any other changes.
        destination = await target("VEVENT", arguments["calendar"]) if arguments.get("calendar") else None
        href = obj["href"]
        if changed:
            touch(event)
            await cloud().put_object(href, serialize(calendar_obj), etag=obj.get("etag"))
        moved = ""
        if destination:
            if not href.startswith(destination["href"]):
                try:
                    href = await cloud().move_object(href, destination["href"])
                except NextcloudError:
                    # A server that will not MOVE between calendars: a copy
                    # there, then the old one away.
                    new_href = destination["href"].rstrip("/") + "/" + href.rstrip("/").rsplit("/", 1)[-1]
                    await cloud().put_object(new_href, serialize(calendar_obj), create=True)
                    await cloud().delete_object(href)
                    href = new_href
                moved = f"Moved to {destination['name']}. "
        elif not changed:
            raise ToolError("say what to change: title, start, end, location, notes, repeat, remind or calendar")
        return moved + "Changed: " + event_line(describe_event({"href": href, "ics": serialize(calendar_obj)},
                                                               arguments.get("calendar") or ""))

    # --------------------------------------------------------------- tasks
    async def refresh_tags():
        tags = {}
        for cal in await collections("VTODO"):
            for obj in await cloud().calendar_query(cal["href"], "VTODO"):
                task = describe_task(obj, cal["name"])
                for tag in (task or {}).get("tags") or []:
                    tags.setdefault(tag, []).append(task["summary"])
        known["tags"], known["at"] = tags, time.monotonic()
        return tags

    async def keep_tags():
        while True:
            try:
                await refresh_tags()
            except Exception as error:  # noqa: BLE001 -- the next round tries again
                log.warning("reading the task tags: %s", error)
            await asyncio.sleep(900)

    context.background(keep_tags)

    def tag_names():
        return sorted(known["tags"], key=lambda tag: (-len(known["tags"][tag]), tag.casefold()))

    def guess_tag(title, notes):
        """The tag whose name or tasks share the most words with this one,
        when one clearly does."""
        mine = words_of(f"{title} {notes}")
        best, best_score = None, 0
        for tag, titles in known["tags"].items():
            score = 3 * len(mine & words_of(tag))
            score += max((len(mine & words_of(other)) for other in titles), default=0)
            if score > best_score:
                best, best_score = tag, score
        return best if best_score >= 2 else None

    def tasks_description():
        tags = tag_names()
        listed = (f" Tags in use: {', '.join(tags[:40])}." if tags else
                  " op=tags lists the tags in use.")
        into_list = (f" A new task goes into the {default_task_list} list unless list names another."
                     if default_task_list else "")
        return (
            "The user's Nextcloud tasks (to-dos). op=add whenever the user says to add a task or "
            "mentions something they have to do: title is a short, clear version of it (fix "
            "typos, start with a verb, keep their language), details go in notes, and tags is the "
            f"ONE tag in use that fits it best (a new tag only when none fits).{into_list}{listed} "
            "op=list: open tasks (or done ones with include_done), optionally only with text in "
            "the title, a tag, due before a date, or in one list. op=done: tick a task off "
            "(task = id or title words). op=change: task, then only the fields to change (tags "
            "replaces them). op=remove: delete a task that was a mistake (use done for finished "
            "ones). op=tags: every tag in use, with how many tasks carry it.")

    async def shell_task_by_id(reference):
        # Resolve one filename against a list provided by Nextcloud. Only a
        # returned task with this exact ID can become the target of a write.
        folder, _, name = reference.rpartition("/")
        if re.fullmatch(r"[^/\\%?#\x00-\x1f]+\.ics", unquote(name)):
            for cal in await collections("VTODO", writable=True):
                if cal["href"].rstrip("/") == folder:
                    obj = await cloud().calendar_object(cal["href"], reference)
                    if obj is not None:
                        if not obj.get("etag"):
                            raise ToolError("Nextcloud returned no version for this task. Check it before editing.")
                        return obj
                    break
        raise ToolError("Use a writable task ID from matrix tasks list.")

    @registry.tool(
        "tasks", tasks_description,
        {
            "op": {"type": "string", "enum": ["list", "add", "done", "change", "remove", "tags"]},
            "task": {"type": "string", "description": "For done/change/remove: id or title words"},
            "text": {"type": "string", "description": "For list: words in the title"},
            "tag": {"type": "string", "description": "For list: only tasks with this tag"},
            "due_before": {"type": "string", "description": "For list: YYYY-MM-DD"},
            "include_done": {"type": "boolean"},
            "list": {"type": "string", "description": (
                f"Task list name (default {default_task_list})" if default_task_list else "Task list name")},
            "title": {"type": "string"}, "due": {"type": "string"},
            "priority": {"type": "string", "enum": ["high", "medium", "low", "none"]},
            "notes": {"type": "string"},
            "tags": {"type": "string", "description": "Comma-separated; best one tag in use"},
            "reopen": {"type": "boolean", "description": "For change: mark a done task open again"},
        }, ["op"], timeout=60, read_only=False)
    @nc_errors
    async def tasks(arguments):
        return await run_tasks(arguments)

    if config.get("shellTasks"):
        from shell_socket import activation_socket, serve

        @nc_errors
        async def shell_tasks(query):
            return await run_tasks(shell_task_arguments(query), from_shell=True)

        context.background(lambda: serve(activation_socket("matrix-nextcloud-tasks.socket"),
                                         shell_tasks, "Nextcloud task"))

    async def run_tasks(arguments, from_shell=False):
        op = choice(arguments, "op", ["list", "add", "done", "change", "remove", "tags"], "list")
        if op == "tags":
            tags = await refresh_tags()
            if not tags:
                return "No task carries a tag yet."
            return "Tags in use:\n" + "\n".join(f"{tag}: {len(tags[tag])} tasks" for tag in tag_names())

        if op == "list":
            found = await find_tasks(arguments.get("text"), arguments.get("list"),
                                     open_only=not flag(arguments, "include_done"))
            if arguments.get("due_before"):
                limit_day = when(arguments["due_before"], end_of_day=True).strftime("%Y-%m-%d")
                found = [t for t in found if t["due"] and t["due"][:10] <= limit_day]
            if arguments.get("tag"):
                wanted = str(arguments["tag"]).strip().lstrip("#").casefold()
                found = [t for t in found if wanted in (tag.casefold() for tag in t["tags"])]
            head = f"{len(found)} {'tasks' if flag(arguments, 'include_done') else 'open tasks'}"
            more = f"\n… {len(found) - 40} more; narrow it with text, tag, list or due_before" if len(found) > 40 else ""
            return head + ":\n" + ("\n".join(task_line(t) for t in found[:40]) or "none") + more

        if op == "add":
            title = need(arguments, "title")
            if from_shell and "list" in arguments:
                name = need(arguments, "list")
                matches = await collections("VTODO", name, writable=True)
                if len(matches) != 1 or matches[0]["name"].casefold() != name.casefold():
                    raise ToolError("Specify one exact writable task list. Matches: "
                                    + ", ".join(cal["name"] for cal in matches))
                task_list = matches[0]
            else:
                task_list = await default_collection("VTODO", arguments.get("list"), default_task_list)
            if time.monotonic() - known["at"] > 600:
                try:
                    await refresh_tags()
                except NextcloudError:
                    pass
            todo = new_todo()
            todo.set_text("SUMMARY", title)
            if arguments.get("due"):
                set_time(todo, "DUE", when(arguments["due"]), is_date_only(arguments["due"]))
            if arguments.get("notes"):
                todo.set_text("DESCRIPTION", arguments["notes"])
            if arguments.get("priority"):
                todo.set("PRIORITY", str(PRIORITIES.get(str(arguments["priority"]).lower(), 5)))
            tags, picked = tags_in(arguments.get("tags")), ""
            if tags:
                # A tag already in use keeps its own spelling.
                spelled = {tag.casefold(): tag for tag in known["tags"]}
                tags = [spelled.get(tag.casefold(), tag) for tag in tags]
            else:
                guessed = guess_tag(title, arguments.get("notes") or "")
                if guessed:
                    tags, picked = [guessed], f" (tag {guessed} picked as the closest; op=change tags= to change it)"
            set_categories(todo, tags)
            todo.set("PERCENT-COMPLETE", "0")
            todo.set("LAST-MODIFIED", utc_stamp(now_utc()))
            href = task_list["href"].rstrip("/") + "/" + todo.value("UID") + ".ics"
            await cloud().put_object(href, serialize(new_calendar(todo)), create=True)
            for tag in tags:
                known["tags"].setdefault(tag, []).append(title)
            new = [tag for tag in tags if len(known["tags"].get(tag, [])) == 1]
            note = f" New tag: {', '.join(new)}." if new else ""
            return (f"Added to {task_list['name']}: {title}" + "".join(f" #{tag}" for tag in tags)
                    + (f", due {arguments['due']}" if arguments.get("due") else "") + picked + note)

        reference = need(arguments, "task", "an id from op=list, or words of the title")

        async def by_title(words):
            return await find_tasks(words, open_only=(op != "change" or not flag(arguments, "reopen")))

        obj = await one("VTODO", reference, by_title, shell_task_by_id if from_shell else None)
        calendar_obj = parse_ics(obj["ics"])
        todo = main_component(calendar_obj, "VTODO")
        if todo is None:
            raise ToolError("that id is not a task")
        summary = todo.value("SUMMARY", "(no title)")
        if op == "remove":
            await cloud().delete_object(obj["href"])
            return f"Removed task {summary}."
        if op == "done":
            todo.set("STATUS", "COMPLETED")
            todo.set("PERCENT-COMPLETE", "100")
            todo.set("COMPLETED", utc_stamp(now_utc()))
        else:
            if arguments.get("title"):
                todo.set_text("SUMMARY", arguments["title"])
            if arguments.get("notes") is not None:
                todo.set_text("DESCRIPTION", arguments["notes"])
            if arguments.get("priority"):
                todo.set("PRIORITY", str(PRIORITIES.get(str(arguments["priority"]).lower(), 5)))
            if arguments.get("due") is not None:
                if str(arguments["due"]).strip().casefold() in ("", "none", "never"):
                    todo.remove("DUE")
                else:
                    set_time(todo, "DUE", when(arguments["due"]), is_date_only(arguments["due"]))
            if arguments.get("tags") is not None:
                set_categories(todo, tags_in(arguments["tags"]))
            if flag(arguments, "reopen"):
                todo.set("STATUS", "NEEDS-ACTION")
                todo.set("PERCENT-COMPLETE", "0")
                todo.remove("COMPLETED")
        touch(todo)
        await cloud().put_object(obj["href"], serialize(calendar_obj), etag=obj.get("etag"))
        return ("Done: " if op == "done" else "Changed: ") + task_line(
            describe_task({"href": obj["href"], "ics": serialize(calendar_obj)}, ""))

    # ------------------------------------------------------------ contacts
    def card_fields(card):
        fields = {}
        for line in card["vcard"].replace("\r\n", "\n").split("\n"):
            if ":" not in line:
                continue
            head, value = line.split(":", 1)
            key = head.split(";")[0].rsplit(".", 1)[-1].upper()
            if value.strip():
                fields.setdefault(key, []).append(value.strip())
        return fields

    def describe_card(card):
        fields = card_fields(card)
        name = (fields.get("FN") or [""])[0]
        if not name and fields.get("N"):
            name = " ".join(reversed([p for p in fields["N"][0].split(";") if p][:2]))
        bits = [name or "(unnamed)"]
        if fields.get("TEL"):
            bits.append("phone " + ", ".join(fields["TEL"][:3]))
        if fields.get("EMAIL"):
            bits.append("email " + ", ".join(fields["EMAIL"][:3]))
        if fields.get("ORG"):
            bits.append(fields["ORG"][0].replace(";", " "))
        if fields.get("BDAY"):
            bits.append("birthday " + fields["BDAY"][0])
        return "; ".join(bits) + f"  id={card['href']}"

    @registry.tool(
        "contacts",
        "The user's Nextcloud contacts. op=find: contacts whose name, email, "
        "phone or company contains text. op=add: name (email, phone, "
        "organisation optional). Choose book by name or path if several exist. op=remove: contact id from find.",
        {
            "op": {"type": "string", "enum": ["find", "add", "remove"]},
            "recipient": {"type": "string", "enum": ["phone", "email"],
                          "description": "For find before a call, SMS or email. Require exactly one recipient."},
            "text": {"type": "string"}, "name": {"type": "string"},
            "email": {"type": "string"}, "phone": {"type": "string"},
            "organisation": {"type": "string"},
            "book": {"type": "string", "description": "Address book for add"},
            "id": {"type": "string", "description": "For remove"},
        }, ["op"], timeout=60, read_only=False)
    @nc_errors
    async def contacts(arguments):
        op = choice(arguments, "op", ["find", "add", "remove"], "find")
        books = await cloud().addressbooks()
        if not books:
            raise ToolError("this account has no address book")
        if op == "find":
            text = need(arguments, "text", "a name, number or email to look for")
            found = []
            for book in books:
                found += await cloud().addressbook_query(book["href"], text)
            rows = sorted(describe_card(c) for c in found)
            if arguments.get("recipient"):
                channel = choice(arguments, "recipient", ["phone", "email"])
                field = "TEL" if channel == "phone" else "EMAIL"
                if len(found) != 1 or len(set(card_fields(found[0]).get(field, []))) != 1:
                    raise ChoiceRequired(f"Which {channel} for {text!r}? Ask for one contact and address.\n"
                                         + "\n".join(rows[:10]))
            more = f"\n… {len(rows) - 25} more" if len(rows) > 25 else ""
            return f"{len(rows)} contacts matching {text!r}:\n" + ("\n".join(rows[:25]) or "none") + more
        if op == "add":
            name = need(arguments, "name")
            wanted = str(arguments.get("book") or "").strip().casefold()
            matches = [b for b in books if not wanted or wanted in (b["name"].casefold(), b["href"].casefold())]
            if not matches:
                raise ChoiceRequired("Which address book? " + ", ".join(b["name"] for b in books))
            book = single_collection(matches)
            uid, card = vcard(name, email=arguments.get("email"), phone=arguments.get("phone"),
                              organisation=arguments.get("organisation"))
            href = book["href"].rstrip("/") + "/" + uid + ".vcf"
            await cloud().put_card(href, card, create=True)
            return f"Added contact {name} to {book['name']}."
        href = need(arguments, "id", "the id contacts op=find shows")
        if not str(href).startswith("/remote.php/dav/addressbooks/"):
            raise ToolError("id must be a contact id as contacts op=find shows it")
        check_reference(href, "addressbooks")
        if assistant_request.get() and (not href.endswith(".vcf")
                or not any(href.rpartition("/")[0] == b["href"].rstrip("/") for b in books)):
            raise ToolError("Choose a single contact returned by contacts op=find.")
        await cloud().delete_object(href)
        return "Removed the contact."

    # --------------------------------------------------------- cloud_files
    @registry.tool(
        "cloud_files",
        "Files in the user's Nextcloud. op=list a folder. op=read any file: text as it is; PDF, "
        "Word, Excel, PowerPoint, OpenDocument as their text; a picture described with its "
        "text written out; a recording transcribed (question=… asks something about it). "
        "op=write (create or replace a text file), op=mkdir, op=copy (path to new dest), op=move (path to "
        "dest), op=delete (goes to the Nextcloud trash), op=share (a public link, or with= "
        "another Nextcloud user). To find a file by name use cloud_search.",
        {
            "op": {"type": "string", "enum": ["list", "read", "write", "mkdir", "copy", "move", "delete", "share"]},
            "path": {"type": "string", "description": "e.g. Documents/notes.md; empty for the top"},
            "content": {"type": "string", "description": "For write: the whole new content"},
            "question": {"type": "string", "description": "For read: what to find out about the file"},
            "dest": {"type": "string", "description": "New path for a copy or move"},
            "with": {"type": "string", "description": "For share: a Nextcloud user name"},
            "read_only": {"type": "boolean", "description": "For share"},
        }, ["op"], timeout=200, read_only=False)
    @nc_errors
    async def cloud_files(arguments):
        op = choice(arguments, "op", ["list", "read", "write", "mkdir", "copy", "move", "delete", "share"], "list")
        if assistant_request.get() and op in ("move", "delete", "share"):
            raise ToolError("The assistant can read files and create new copies only.")
        path = file_path(str(arguments.get("path") or ""))
        if op == "list":
            entries = await cloud().files_list(path)
            if assistant_request.get():
                entries = [e for e in entries if user_path(e["path"].strip("/").split("/"))]
            entries.sort(key=lambda e: (e["type"] != "folder", e["name"].casefold()))
            rows = [f"{e['name']}{'/' if e['type'] == 'folder' else ''}"
                    + (f"  ({e['size']} bytes)" if e["type"] == "file" and e["size"] is not None else "")
                    for e in entries]
            more = f"\n… {len(rows) - 60} more" if len(rows) > 60 else ""
            return f"/{path}: {len(rows)} entries\n" + "\n".join(rows[:60]) + more
        if not path:
            raise ToolError("path is required")
        if op == "read":
            data, mime = await cloud().files_read_bytes(path)
            name = path.rsplit("/", 1)[-1]
            if sniff(data, name, mime) == "text" and not arguments.get("question"):
                text = decode(data)
                return f"/{path}" + (" (cut)" if len(text) > 20000 else "") + ":\n" + text[:20000]
            return await context.reader().read(data, name, mime, str(arguments.get("question") or "").strip())
        if op == "write":
            if arguments.get("content") is None:
                raise ToolError("content is required (the whole new file)")
            await cloud().files_write(path, arguments["content"], create=assistant_request.get())
            return f"Wrote /{path} ({len(arguments['content'])} characters)."
        if op == "mkdir":
            await cloud().files_mkdir(path)
            return f"Made the folder /{path}."
        if op == "copy":
            dest = file_path(str(need(arguments, "dest")))
            if not dest:
                raise ToolError("Give the new copy a name.")
            if assistant_request.get():
                folder, _, name = path.rpartition("/")
                if not any(e["name"] == name and e["type"] == "file" for e in await cloud().files_list(folder)):
                    raise ToolError("Choose a single file to copy.")
            await cloud().files_copy(path, dest)
            return f"Copied /{path} to /{dest}."
        if op == "move":
            dest = str(need(arguments, "dest")).strip().strip("/")
            await cloud().files_move(path, dest)
            return f"Moved /{path} to /{dest}."
        if op == "delete":
            await cloud().files_delete(path)
            return f"Deleted /{path} (it is in the Nextcloud trash)."
        share_with = arguments.get("with")
        form = {"path": "/" + path, "shareType": "0" if share_with else "3",
                "permissions": "1" if flag(arguments, "read_only") else "31"}
        if share_with:
            form["shareWith"] = share_with
        data = await cloud().ocs("POST", "/apps/files_sharing/api/v1/shares", data=form)
        return f"Shared /{path} " + (f"with {share_with}." if share_with else
                                     f"by link: {(data or {}).get('url')}")

    # -------------------------------------------------------- cloud_search
    @registry.tool(
        "cloud_search",
        "Search the user's Nextcloud the way its search box does: files by "
        "name, and also calendar, tasks, contacts, notes, mail, talk and more. "
        "where narrows it to one kind (files, calendar, tasks, contacts…).",
        {
            "text": {"type": "string"},
            "where": {"type": "string", "description": "Optional: files, calendar, tasks, contacts, notes, …"},
            "limit": {"type": "integer", "description": "Per kind (default 6)"},
        }, ["text"], timeout=60)
    @nc_errors
    async def cloud_search(arguments):
        text = need(arguments, "text")
        limit = number(arguments, "limit", 6, 1, 25)
        providers = await cloud().search_providers()
        where = str(arguments.get("where") or "").strip().casefold()
        if where:
            aliases = {"tasks": "tasks", "calendar": "calendar", "events": "calendar",
                       "contacts": "contacts", "files": "files"}
            key = aliases.get(where, where)
            providers = [p for p in providers if key in (p[0] or "").casefold()
                         or key in (p[1] or "").casefold()]
            if not providers:
                raise ToolError("nothing to search by that name")
        groups = []
        for provider_id, provider_name in providers[:12]:
            try:
                entries = await cloud().search(provider_id, text, limit)
            except NextcloudError:
                continue
            if assistant_request.get() and "file" in provider_id.casefold():
                entries = [e for e in entries
                           if user_path([p for p in (e.get("subline") or "").split("/") if p]
                                        + [e.get("title") or ""])]
            if entries:
                groups.append(f"{provider_name}:\n" + "\n".join(
                    f"  {e.get('title')}" + (f" — {e.get('subline')}" if e.get("subline") else "")
                    for e in entries[:limit]))
        return clip("\n".join(groups) or f"Nothing found for {text!r}.", 6000)

    # ------------------------------------------------------------ cloud_api
    @registry.tool(
        "cloud_api",
        "Any other Nextcloud call, for what the other tools do not cover "
        "(users, groups, notifications, Talk, an app's API). kind=ocs takes the "
        "path after /ocs/v2.php (e.g. /apps/notifications/api/v2/notifications); "
        "kind=dav an absolute path under /remote.php/dav.",
        {
            "kind": {"type": "string", "enum": ["ocs", "dav"]},
            "method": {"type": "string", "enum": ["GET", "POST", "PUT", "DELETE", "PROPFIND", "REPORT", "MKCOL", "MOVE"]},
            "path": {"type": "string"},
            "params": {"type": "object", "description": "OCS query parameters"},
            "data": {"type": "object", "description": "OCS form fields"},
            "body": {"type": "string", "description": "DAV request body"},
        }, ["kind", "method", "path"], timeout=90, read_only=False, destructive=True)
    @nc_errors
    async def cloud_api(arguments):
        kind = choice(arguments, "kind", ["ocs", "dav"])
        method = str(need(arguments, "method")).upper()
        path = str(need(arguments, "path"))
        if assistant_request.get():
            if method not in ("GET", "PROPFIND", "REPORT"):
                raise ToolError("Use the dedicated Nextcloud tools for changes.")
            if kind == "dav":
                # Do not let a raw DAV request bypass the file tool's path checks.
                collection = "addressbooks" if path.startswith("/remote.php/dav/addressbooks/") else "calendars"
                check_reference(path, collection)
            elif (not re.fullmatch(r"/apps/[A-Za-z0-9_/-]+", path) or path.startswith("/apps/files")
                  or arguments.get("data")):
                raise ToolError("Use an app's read-only OCS endpoint.")
        if kind == "ocs":
            if method not in ("GET", "POST", "PUT", "DELETE"):
                raise ToolError("OCS takes GET, POST, PUT or DELETE")
            data = await cloud().ocs(method, path, params=arguments.get("params"),
                                     data=arguments.get("data"))
            return clip(json.dumps(data, indent=1, ensure_ascii=False, default=str), 8000)
        if not path.startswith("/remote.php/dav/"):
            raise ToolError("a dav path starts with /remote.php/dav/")
        status, _, body = await cloud().request(method, path, body=arguments.get("body"),
                                                headers={"Depth": "1"} if method in ("PROPFIND", "REPORT") else {},
                                                timeout=80)
        return f"{status}\n" + clip(body, 8000)
