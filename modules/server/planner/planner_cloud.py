"""Validate planner proposals and keep Nextcloud destinations under host control."""

from datetime import datetime, timedelta
import hashlib
import json
import logging
import re
import time
import uuid

from nextcloud_api import (NextcloudError, categories_of, main_component, new_calendar, new_event,
                           new_todo, parse_ics, parse_ics_time, serialize, set_categories, set_time, touch)

log = logging.getLogger("agent-tools.planner")
FIELDS = {"kind", "title", "start", "end", "due", "project", "location"}


def moment(value):
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}(T\d{2}:\d{2})?", value):
        raise ValueError("Expected a local date or time")
    return datetime.fromisoformat(value)


def validate(result, payload, projects):
    """Check the whole answer before writing the first item."""
    if not isinstance(result, dict) or result.keys() != {"items", "tag"}:
        raise ValueError("Invalid planner output")
    items, tag = result["items"], result["tag"]
    if not isinstance(items, list) or len(items) > 12 or tag not in ["", *projects]:
        raise ValueError("Invalid item count or tag")
    if payload["mode"] == "tag":
        if items:
            raise ValueError("Tagging cannot create items")
        return result
    if tag:
        raise ValueError("Unexpected tag")
    for item in items:
        if not isinstance(item, dict) or item.keys() != FIELDS or not all(
                isinstance(v, str) and len(v) <= 300 and v.isprintable() for v in item.values()):
            raise ValueError("Invalid fields")
        if not item["title"].strip() or item["project"] not in ["", *projects]:
            raise ValueError("Missing title or unknown project")
        if item["kind"] == "event":
            start, end = item["start"], item["end"]
            when = moment(start)
            if item["due"] or (end and (len(start) != len(end) or moment(end) <= when)):
                raise ValueError("Invalid event interval")
        elif item["kind"] in ("personal", "project"):
            if item["start"] or item["end"] or item["location"]:
                raise ValueError("Unexpected task fields")
            if item["due"]:
                moment(item["due"])
        else:
            raise ValueError("Unknown kind")
    return result


def version(todo):
    # Ignore changes to tags and server bookkeeping, including our own writes.
    content = [todo.value(field, "") for field in ("SUMMARY", "DESCRIPTION", "DUE", "STATUS")]
    return hashlib.sha256(json.dumps(content).encode()).hexdigest()


def valid_tag(name):
    return isinstance(name, str) and name.isprintable() and 0 < len(name.strip()) <= 100 and "," not in name


class PlannerCloud:
    def __init__(self, nc, config, queue):
        self.nc, self.config, self.queue = nc, config, queue
        self.configured = set(filter(valid_tag, config["projectTags"]))
        self.projects = sorted(self.configured, key=str.casefold)
        self.refresh_at = 0
        self.ready = False

    async def refresh_projects(self):
        folder = self.config["projectsFolder"]
        if not folder or self.refresh_at > time.monotonic():
            return
        try:
            entries = await self.nc.files_list(folder)
        except NextcloudError:
            log.warning("Planner could not refresh project folder names")
            return
        names = [entry["name"] for entry in entries if entry["type"] == "folder"
                 and valid_tag(entry["name"]) and not entry["name"].startswith(".")]
        self.projects = sorted(self.configured.union(names), key=str.casefold)
        self.refresh_at = time.monotonic() + 900

    def task_lists(self):
        return {self.config[key].casefold() for key in ("personalList", "projectList")}

    async def watched_lists(self):
        calendars = await self.nc.calendars(refresh=True)
        for name in self.task_lists():
            matches = [c for c in calendars if c["name"].casefold() == name and "VTODO" in c["components"]]
            if len(matches) == 1 and matches[0]["writable"]:
                yield matches[0]

    async def scan(self):
        await self.refresh_projects()
        initial = not self.queue.get("lists")
        async for cal in self.watched_lists():
            key = "ctag:" + cal["href"]
            if cal.get("ctag") and self.queue.get(key) == cal["ctag"]:
                continue
            objects = await self.nc.calendar_query(cal["href"], "VTODO", open_only=True)
            with self.queue.db:
                for obj in objects:
                    todo = main_component(parse_ics(obj["ics"]), "VTODO")
                    if todo is None or not obj.get("etag"):
                        continue
                    tags = categories_of(todo)
                    source = "task:" + obj["href"]
                    payload = None
                    if (not initial and self.projects and todo.value("SUMMARY")
                            and todo.value("STATUS") not in ("COMPLETED", "CANCELLED")
                            and not self.has_project(tags)):
                        payload = {"mode": "tag", "title": todo.value("SUMMARY")[:500],
                                   "notes": todo.value("DESCRIPTION", "")[:4000], "tags": tags}
                    self.queue.enqueue(source, version(todo), payload, [cal["href"], obj["href"]])
                self.queue.save(key, cal.get("ctag") or "")
        with self.queue.db:
            self.queue.save("lists", "ready")
        if not self.ready:
            self.ready = True
            self.queue.wake.set()

    def has_project(self, tags):
        return bool({tag.casefold() for tag in tags} & {name.casefold() for name in self.projects})

    async def tag(self, row, project):
        folder, href = json.loads(row["target"])
        if folder not in [c["href"] async for c in self.watched_lists()]:
            return
        obj = await self.nc.calendar_object(folder, href)
        if not obj or not obj.get("etag"):
            return
        calendar = parse_ics(obj["ics"])
        todo = main_component(calendar, "VTODO")
        if todo is None or version(todo) != row["revision"] or todo.get("COMPLETED"):
            return
        tags = categories_of(todo)
        if self.has_project(tags) or not self.queue.active(row):
            return
        set_categories(todo, tags + [project])
        touch(todo)
        await self.nc.put_object(href, serialize(calendar), etag=obj["etag"])

    async def destination(self, kind):
        component = "VEVENT" if kind == "event" else "VTODO"
        name = self.config[{"event": "calendar", "personal": "personalList", "project": "projectList"}[kind]]
        calendars = await self.nc.calendars(refresh=True)
        named = [c for c in calendars if c["name"].casefold() == name.casefold()]
        matches = [c for c in named if component in c["components"]]
        if matches:
            if len(matches) != 1 or not matches[0]["writable"]:
                raise ValueError("Ambiguous or read-only destination")
            return matches[0]
        # A Main task list may already own /main/ without accepting events.
        # Keep its contents and capabilities intact.
        slug = re.sub("[^a-z0-9]+", "-", name.casefold()).strip("-") or "calendar"
        if any(c["href"].rstrip("/").endswith("/" + slug) for c in calendars):
            slug += "-events" if component == "VEVENT" else "-tasks"
        shared = name.casefold() in self.task_lists() and name.casefold() == self.config["calendar"].casefold()
        components = ("VEVENT", "VTODO") if shared and not named else (component,)
        return await self.nc.make_calendar(name, components, slug=slug)

    def fill(self, component, item):
        component.set_text("SUMMARY", item["title"].strip())
        if component.name == "VEVENT":
            day = len(item["start"]) == 10
            start = moment(item["start"]).replace(tzinfo=self.nc.zone)
            end = moment(item["end"]).replace(tzinfo=self.nc.zone) if item["end"] else (
                start + (timedelta(days=1) if day else timedelta(hours=1)))
            set_time(component, "DTSTART", start, day)
            set_time(component, "DTEND", end, day)
            component.remove("LOCATION")
            if item["location"]:
                component.set_text("LOCATION", item["location"])
        else:
            component.remove("DUE")
            if item["due"]:
                set_time(component, "DUE", moment(item["due"]).replace(tzinfo=self.nc.zone),
                         len(item["due"]) == 10)
        set_categories(component, [item["project"]] if item["project"] else [])
        touch(component)

    async def duplicate(self, folder, component):
        title = component.value("SUMMARY")
        field = "DTSTART" if component.name == "VEVENT" else "DUE"

        def date_of(entry):
            return parse_ics_time(entry.raw(field), entry.params(field), self.nc.zone)[0]

        for obj in await self.nc.calendar_query(folder, component.name, text=title, open_only=field == "DUE"):
            found = main_component(parse_ics(obj["ics"]), component.name)
            if (found and found.value("SUMMARY", "").strip().casefold() == title.casefold()
                    and date_of(found) == date_of(component)):
                return True
        return False

    async def write(self, row, item, slot, saved):
        if saved and saved["revision"] == row["revision"]:
            return
        cal = await self.destination(item["kind"])
        folder = cal["href"].rstrip("/") + "/"
        uid = str(uuid.uuid5(uuid.NAMESPACE_URL, "matrix-planner/" + slot))
        href = folder + uid + ".ics"
        kind = "VEVENT" if item["kind"] == "event" else "VTODO"
        if saved:
            # Only update our own unchanged item after a Matrix message edit.
            if href != saved["href"] or not saved.get("etag"):
                return
            obj = await self.nc.calendar_object(folder, href)
            if not obj or obj.get("etag") != saved["etag"]:
                return
            calendar = parse_ics(obj["ics"])
            component = main_component(calendar, kind)
            if component is None or component.value("UID") != uid:
                return
        else:
            component = new_event(uid) if kind == "VEVENT" else new_todo(uid)
            calendar = new_calendar(component)
        self.fill(component, item)
        if not saved and await self.duplicate(folder, component):
            return
        if not self.queue.active(row):
            return
        result = await self.nc.put_object(href, serialize(calendar), create=not saved,
                                          etag=saved["etag"] if saved else None)
        if kind == "VTODO":
            self.queue.save("task:" + href, version(component))
        return dict(href=href, revision=row["revision"], etag=result.get("etag"))

    async def apply(self, row, result):
        if not self.queue.active(row):
            return
        if result["tag"]:
            await self.tag(row, result["tag"])
        # An edit may reorder commitments or omit one. Match by kind and title
        # first. A renamed item is only unambiguous when it is the sole match.
        for kind in dict.fromkeys(item["kind"] for item in result["items"]):
            items = [item for item in result["items"] if item["kind"] == kind]
            key = f"outputs:{row['source']}:{kind}"
            outputs = json.loads(self.queue.get(key) or "[]")
            used = set()
            for item in items:
                title = hashlib.sha256(item["title"].strip().casefold().encode()).hexdigest()
                index = next((i for i, old in enumerate(outputs) if i not in used and old["title"] == title),
                             0 if len(items) == len(outputs) == 1 else len(outputs))
                saved = outputs[index] if index < len(outputs) else None
                written = await self.write(row, item, f"{key}:{index}", saved)
                if written:
                    with self.queue.db:
                        outputs[index:index + 1] = [dict(written, title=title)]
                        self.queue.save(key, json.dumps(outputs))
                if saved or written:
                    used.add(index)
