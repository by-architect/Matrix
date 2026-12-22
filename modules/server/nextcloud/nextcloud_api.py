#!/usr/bin/env python3
"""Just enough of the Nextcloud API for an assistant: CalDAV, CardDAV, WebDAV, OCS.

Nextcloud has no single "API". Calendars and tasks are CalDAV, contacts are
CardDAV, files are WebDAV, and everything else -- shares, users, Talk, the
apps' own endpoints, unified search -- is OCS. This wraps the four so the tool
layer above (tools_nextcloud.py, the agent's Nextcloud tools) can talk about
events and tasks rather than about XML.

Ask the server to filter, never the client. A task list or a calendar can hold
years of entries, and downloading all of them to keep five is what timed out
the first assistant: queries here carry their time range, their search text
and "open tasks only" to the server, which answers with just the matches.

Times are the part worth reading twice. Everything is stored in UTC with a
trailing Z and presented in the configured local zone, so no VTIMEZONE block
is ever written. That is the one simplification here that a general iCalendar
library would not make, and it is deliberate: a VTIMEZONE we generate is a
VTIMEZONE we have to keep correct, and a UTC stamp is correct everywhere.
"""

import asyncio
import datetime
import json
import re
import time
import uuid
import xml.etree.ElementTree as ET
from xml.sax.saxutils import escape as xml_escape
from urllib.parse import quote, unquote, urlparse
from zoneinfo import ZoneInfo

import aiohttp

DAV = "DAV:"
CALDAV = "urn:ietf:params:xml:ns:caldav"
CARDDAV = "urn:ietf:params:xml:ns:carddav"
CALSERVER = "http://calendarserver.org/ns/"
APPLE = "http://apple.com/ns/ical/"

PRODID = "-//Matrix//Agent tools//EN"

XML_HEADER = '<?xml version="1.0" encoding="utf-8"?>'
NS_DECL = (
    'xmlns:d="DAV:" xmlns:cal="urn:ietf:params:xml:ns:caldav" '
    'xmlns:card="urn:ietf:params:xml:ns:carddav" '
    'xmlns:cs="http://calendarserver.org/ns/" '
    'xmlns:ical="http://apple.com/ns/ical/"'
)


class NextcloudError(RuntimeError):
    """Anything the server refused, phrased for a model to read and retry."""

    def __init__(self, message, status=None):
        super().__init__(message)
        self.status = status


# Control characters XML 1.0 does not allow, raw or as references. Nextcloud
# passes them through from what a client stored (a task pasted from a
# terminal), and one of them makes the whole answer unreadable.
XML_INVALID = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f]|&#x0*(?:[0-8bcef]|1[0-9a-f]);"
                         r"|&#0*(?:[0-8]|1[124-9]|2[0-9]|3[01]);", re.I)


def xml_safe(text):
    return XML_INVALID.sub("", text)


# ---------------------------------------------------------------------------
# iCalendar: a line-level model, not an object model
#
# Properties are kept as (name, raw parameter string, raw value) triples and
# written back in the order they were read. That is what makes an edit safe:
# changing a task's status must not discard the RRULE, the ATTENDEEs or the
# X- properties some other client put there, and a parser that only
# understands the fields we happen to care about would do exactly that.
# ---------------------------------------------------------------------------


class Component:
    def __init__(self, name):
        self.name = name.upper()
        self.props = []
        self.children = []

    def child(self, name):
        name = name.upper()
        return next((c for c in self.children if c.name == name), None)

    def all(self, name):
        name = name.upper()
        return [c for c in self.children if c.name == name]

    def get(self, name):
        name = name.upper()
        return next((p for p in self.props if p[0] == name), None)

    def value(self, name, default=None):
        prop = self.get(name)
        return unescape(prop[2]) if prop else default

    def raw(self, name, default=None):
        prop = self.get(name)
        return prop[2] if prop else default

    def params(self, name):
        prop = self.get(name)
        return prop[1] if prop else ""

    def set(self, name, value, params=""):
        name = name.upper()
        for prop in self.props:
            if prop[0] == name:
                prop[1], prop[2] = params, value
                return
        self.props.append([name, params, value])

    def set_text(self, name, value, params=""):
        self.set(name, escape(value), params)

    def remove(self, name):
        name = name.upper()
        self.props = [p for p in self.props if p[0] != name]


def escape(value):
    return (
        str(value)
        .replace("\\", "\\\\")
        .replace(";", "\\;")
        .replace(",", "\\,")
        .replace("\r\n", "\\n")
        .replace("\n", "\\n")
    )


def unescape(value):
    out, index = [], 0
    while index < len(value):
        char = value[index]
        if char == "\\" and index + 1 < len(value):
            following = value[index + 1]
            out.append({"n": "\n", "N": "\n"}.get(following, following))
            index += 2
        else:
            out.append(char)
            index += 1
    return "".join(out)


def unfold(text):
    """Logical lines: a leading space or tab continues the line before it."""
    lines = []
    for line in text.replace("\r\n", "\n").replace("\r", "\n").split("\n"):
        if line[:1] in (" ", "\t") and lines:
            lines[-1] += line[1:]
        else:
            lines.append(line)
    return lines


def fold(line):
    """Back to 75-octet lines. Counted in bytes, because the limit is bytes."""
    raw = line.encode("utf-8")
    if len(raw) <= 74:
        return line

    chunks, current, size, limit = [], [], 0, 74
    for char in line:
        width = len(char.encode("utf-8"))
        if size + width > limit:
            chunks.append("".join(current))
            current, size, limit = [], 0, 73
        current.append(char)
        size += width
    chunks.append("".join(current))
    return "\r\n ".join(chunks)


def split_line(line):
    """NAME;PARAM=value:the value -> (name, ";PARAM=value", "the value").

    The colon is found outside quotes: a parameter may legitimately contain
    one, as ATTENDEE;CN="Smith: the second" does.
    """
    quoted = False
    for index, char in enumerate(line):
        if char == '"':
            quoted = not quoted
        elif char == ":" and not quoted:
            head, value = line[:index], line[index + 1:]
            break
    else:
        return line, "", ""

    if ";" in head:
        cut = head.index(";")
        return head[:cut].upper(), head[cut:], value
    return head.upper(), "", value


def param(params, key):
    for part in params.split(";"):
        if "=" in part:
            name, value = part.split("=", 1)
            if name.strip().upper() == key.upper():
                return value.strip().strip('"')
    return None


def parse_ics(text):
    root, stack = None, []
    for line in unfold(text):
        if not line.strip():
            continue
        name, params, value = split_line(line)
        if name == "BEGIN":
            component = Component(value)
            if stack:
                stack[-1].children.append(component)
            else:
                root = component
            stack.append(component)
        elif name == "END":
            if stack:
                stack.pop()
        elif stack:
            stack[-1].props.append([name, params, value])
    return root


def serialize(component):
    lines = ["BEGIN:" + component.name]
    for name, params, value in component.props:
        lines.append(fold(f"{name}{params}:{value}"))
    for child in component.children:
        lines.append(serialize(child))
    lines.append("END:" + component.name)
    return "\r\n".join(lines)


# ---------------------------------------------------------------------------
# Times
# ---------------------------------------------------------------------------


def utc_stamp(moment):
    return moment.astimezone(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def now_utc():
    return datetime.datetime.now(datetime.timezone.utc)


def parse_input_time(text, zone, end_of_day=False):
    """A time as a person or a model writes it, in the configured zone.

    Accepts "2026-09-24", "2026-09-24 15:00", "2026-09-24T15:00:00" and the
    same with a trailing Z or an offset. A bare date becomes midnight, or the
    last minute of the day when it is closing a range.
    """
    if isinstance(text, datetime.datetime):
        return text if text.tzinfo else text.replace(tzinfo=zone)

    value = str(text).strip().replace("/", "-")
    if not value:
        raise NextcloudError("empty date")

    if len(value) == 10:
        day = datetime.date.fromisoformat(value)
        clock = datetime.time(23, 59, 59) if end_of_day else datetime.time(0, 0)
        return datetime.datetime.combine(day, clock, tzinfo=zone)

    value = value.replace(" ", "T")
    if value.endswith("Z"):
        value = value[:-1] + "+00:00"
    if value.count(":") == 1 and "+" not in value[10:]:
        value += ":00"

    moment = datetime.datetime.fromisoformat(value)
    return moment if moment.tzinfo else moment.replace(tzinfo=zone)


def parse_ics_time(value, params, zone):
    """An ICS DTSTART/DUE back into something displayable.

    Returns (text, is_all_day). Floating times -- no Z, no TZID -- are read as
    local, which is what every calendar client does with them.
    """
    if not value:
        return None, False

    if param(params, "VALUE") == "DATE" or (len(value) == 8 and "T" not in value):
        day = datetime.datetime.strptime(value, "%Y%m%d").date()
        return day.isoformat(), True

    text = value
    if text.endswith("Z"):
        moment = datetime.datetime.strptime(text, "%Y%m%dT%H%M%SZ").replace(
            tzinfo=datetime.timezone.utc
        )
    else:
        moment = datetime.datetime.strptime(text[:15], "%Y%m%dT%H%M%S")
        tzid = param(params, "TZID")
        try:
            moment = moment.replace(tzinfo=ZoneInfo(tzid) if tzid else zone)
        except Exception:
            moment = moment.replace(tzinfo=zone)

    return moment.astimezone(zone).strftime("%Y-%m-%d %H:%M"), False


# ---------------------------------------------------------------------------
# The server
# ---------------------------------------------------------------------------


class Nextcloud:
    """CalDAV, CardDAV, WebDAV and OCS against one Nextcloud account."""

    def __init__(self, session, base_url, user, password, timezone="UTC"):
        self.session = session
        self.base = base_url.rstrip("/")
        self.user = user
        self.auth = aiohttp.BasicAuth(user, password)
        self.zone = ZoneInfo(timezone)
        self.timezone = timezone
        # Calendars change rarely and are asked for by every call; a minute's
        # cache saves a PROPFIND per tool call.
        self._calendars = (0.0, None)

    # -- plumbing ----------------------------------------------------------

    def url(self, path):
        """Absolute URL for a path or an href the server handed back.

        DAV responses carry absolute-path hrefs, already percent-encoded, so
        those are used as they are; anything we compose ourselves is encoded
        here. Encoding an href twice is how a calendar called "Ev işleri"
        turns into a 404.
        """
        if path.startswith("http://") or path.startswith("https://"):
            return path
        if not path.startswith("/"):
            path = "/" + quote(path)
        return self.base + path

    def dav(self, *parts):
        encoded = "/".join(quote(str(p).strip("/")) for p in parts if p not in (None, ""))
        return f"{self.base}/remote.php/dav/{encoded}"

    async def request(self, method, path, *, body=None, data=None, headers=None,
                      params=None, timeout=60, allowed=None):
        """One request. `body` is sent as it is (XML, a calendar file);
        `data` is a dict of form fields (OCS POST/PUT)."""
        request_headers = {"User-Agent": "matrix-agent-tools"}
        request_headers.update(headers or {})
        if data is None:
            data = body.encode("utf-8") if isinstance(body, str) else body

        try:
            async with self.session.request(
                method, self.url(path), data=data, headers=request_headers,
                params=params, auth=self.auth,
                timeout=aiohttp.ClientTimeout(total=timeout),
                allow_redirects=False,
            ) as response:
                text = await response.text()
                ok = allowed or range(200, 300)
                if response.status not in ok:
                    raise NextcloudError(
                        f"{method} {path} -> {response.status} "
                        f"{text.strip()[:300] or response.reason}", response.status
                    )
                # Preserve case-insensitive ETag lookups for conditional updates.
                return response.status, response.headers.copy(), text
        except asyncio.TimeoutError:
            raise NextcloudError(f"Nextcloud did not answer {method} {path} within {timeout}s; "
                                 "ask for a shorter range or fewer items")
        except aiohttp.ClientError as error:
            raise NextcloudError(f"cannot reach Nextcloud at {self.base}: {error}")

    async def request_bytes(self, method, path, *, data=None, headers=None, timeout=180,
                            limit=None, allowed=None):
        """request() for files: the body as bytes, refused past `limit`."""
        request_headers = {"User-Agent": "matrix-agent-tools"}
        request_headers.update(headers or {})
        try:
            async with self.session.request(
                method, self.url(path), data=data, headers=request_headers, auth=self.auth,
                timeout=aiohttp.ClientTimeout(total=timeout), allow_redirects=False,
            ) as response:
                if response.status not in (allowed or range(200, 300)):
                    text = (await response.text())[:300]
                    raise NextcloudError(f"{method} {path} -> {response.status} {text.strip() or response.reason}",
                                         response.status)
                if limit and int(response.headers.get("Content-Length") or 0) > limit:
                    raise NextcloudError(f"{path} is larger than {limit // (1024 * 1024)} MB")
                body = bytearray()
                async for chunk in response.content.iter_chunked(1 << 16):
                    body += chunk
                    if limit and len(body) > limit:
                        raise NextcloudError(f"{path} is larger than {limit // (1024 * 1024)} MB")
                return response.status, dict(response.headers), bytes(body)
        except asyncio.TimeoutError:
            raise NextcloudError(f"Nextcloud did not answer {method} {path} within {timeout}s")
        except aiohttp.ClientError as error:
            raise NextcloudError(f"cannot reach Nextcloud at {self.base}: {error}")

    async def multistatus(self, method, path, body, depth="1", timeout=60):
        """PROPFIND/REPORT flattened to [{href, status, props}].

        props is keyed by "{namespace}tag" and holds the Element, because
        half of what we read out of a propstat is an attribute or a child
        element rather than text.
        """
        _, _, text = await self.request(
            method, path, body=body, timeout=timeout,
            headers={"Depth": depth, "Content-Type": "application/xml; charset=utf-8"},
        )

        root = ET.fromstring(xml_safe(text))
        entries = []
        for response in root.findall(f"{{{DAV}}}response"):
            href = response.findtext(f"{{{DAV}}}href") or ""
            props = {}
            for propstat in response.findall(f"{{{DAV}}}propstat"):
                status = propstat.findtext(f"{{{DAV}}}status") or ""
                if " 200 " not in status:
                    continue
                container = propstat.find(f"{{{DAV}}}prop")
                if container is not None:
                    for element in container:
                        props[element.tag] = element
            entries.append({"href": unquote(href), "raw_href": href, "props": props})
        return entries

    async def ocs(self, method, path, params=None, data=None):
        """The OCS API, which is how Nextcloud exposes everything that is not
        a DAV collection -- shares, users, notifications, most apps.

        The OCS-APIRequest header is not optional: without it Nextcloud
        answers an HTML login page with status 200, which parses as neither
        JSON nor an error.
        """
        if not path.startswith("/"):
            path = "/" + path
        query = dict(params or {})
        query.setdefault("format", "json")

        _, _, text = await self.request(
            method, "/ocs/v2.php" + path, params=query, data=data,
            headers={"OCS-APIRequest": "true", "Accept": "application/json"},
        )

        try:
            payload = json.loads(text)
        except ValueError:
            raise NextcloudError(f"OCS {path} did not answer JSON: {text[:200]}")

        meta = payload.get("ocs", {}).get("meta", {})
        if meta.get("statuscode") not in (100, 200, None):
            raise NextcloudError(f"OCS {path}: {meta.get('statuscode')} {meta.get('message')}")
        return payload.get("ocs", {}).get("data")

    # -- collections -------------------------------------------------------

    async def calendars(self, *, refresh=False):
        """Every calendar and task list this account can see.

        Birthday calendars and subscriptions are included but flagged
        read-only: they are real collections a person may ask about, and
        PUTting into them fails in a way worth reporting as "that one is
        read-only" rather than as a 403.
        """
        cached_at, cached = self._calendars
        if not refresh and cached is not None and time.monotonic() - cached_at < 60:
            return cached
        found = await self._list_calendars()
        self._calendars = (time.monotonic(), found)
        return found

    async def _list_calendars(self):
        body = (
            f"{XML_HEADER}<d:propfind {NS_DECL}><d:prop>"
            "<d:resourcetype/><d:displayname/>"
            "<cal:supported-calendar-component-set/>"
            "<ical:calendar-color/><d:current-user-privilege-set/><cs:getctag/>"
            "</d:prop></d:propfind>"
        )
        entries = await self.multistatus(
            "PROPFIND", self.dav("calendars", self.user) + "/", body
        )

        calendars = []
        for entry in entries:
            href = entry["href"]
            if "/trashbin/" in href or href.rstrip("/").endswith(("/inbox", "/outbox")):
                continue

            resourcetype = entry["props"].get(f"{{{DAV}}}resourcetype")
            if resourcetype is None or resourcetype.find(f"{{{CALDAV}}}calendar") is None:
                continue

            components = [
                element.get("name")
                for element in entry["props"].get(
                    f"{{{CALDAV}}}supported-calendar-component-set", []
                )
            ] or ["VEVENT", "VTODO"]

            privileges = entry["props"].get(f"{{{DAV}}}current-user-privilege-set")
            writable = privileges is None or any(
                privilege.find(f"{{{DAV}}}write") is not None
                or privilege.find(f"{{{DAV}}}write-content") is not None
                for privilege in privileges
            )
            subscribed = resourcetype.find(f"{{{CALSERVER}}}subscribed") is not None

            name_element = entry["props"].get(f"{{{DAV}}}displayname")
            color_element = entry["props"].get(f"{{{APPLE}}}calendar-color")
            ctag = entry["props"].get(f"{{{CALSERVER}}}getctag")
            calendars.append({
                "ctag": ctag.text if ctag is not None else None,
                "name": (name_element.text if name_element is not None else None)
                        or href.rstrip("/").rsplit("/", 1)[-1],
                "href": entry["raw_href"],
                "components": components,
                "color": color_element.text if color_element is not None else None,
                "writable": writable and not subscribed,
            })
        return calendars

    async def make_calendar(self, name, components=("VEVENT", "VTODO"), *, slug=None):
        """A new calendar called `name`, at an address made from the name.

        MKCALENDAR, with the display name and what it may hold set in the
        same request, so it never exists half made. The address is the name
        in lower case ("Reminders" -> reminders/), which a calendar deleted
        into Nextcloud's trash still holds: then this fails, and the trash
        is where to look.
        """
        slug = slug or re.sub(r"[^a-z0-9]+", "-", name.casefold()).strip("-") or "calendar"
        body = (
            f"{XML_HEADER}<cal:mkcalendar {NS_DECL}><d:set><d:prop>"
            f"<d:displayname>{xml_escape(name)}</d:displayname>"
            "<cal:supported-calendar-component-set>"
            + "".join(f'<cal:comp name="{component}"/>' for component in components)
            + "</cal:supported-calendar-component-set>"
            "</d:prop></d:set></cal:mkcalendar>"
        )
        await self.request(
            "MKCALENDAR", self.dav("calendars", self.user, slug) + "/", body=body,
            headers={"Content-Type": "application/xml; charset=utf-8"}, allowed=(201,),
        )
        self._calendars = (0.0, None)
        made = [c for c in await self.calendars() if c["href"].rstrip("/").endswith("/" + slug)]
        if not made:
            raise NextcloudError(f"made the calendar {name!r}, but it is not in the list")
        return made[0]

    async def addressbooks(self):
        body = (
            f"{XML_HEADER}<d:propfind {NS_DECL}><d:prop>"
            "<d:resourcetype/><d:displayname/>"
            "</d:prop></d:propfind>"
        )
        entries = await self.multistatus(
            "PROPFIND", self.dav("addressbooks", "users", self.user) + "/", body
        )

        books = []
        for entry in entries:
            resourcetype = entry["props"].get(f"{{{DAV}}}resourcetype")
            if resourcetype is None or resourcetype.find(f"{{{CARDDAV}}}addressbook") is None:
                continue
            name_element = entry["props"].get(f"{{{DAV}}}displayname")
            books.append({
                "name": (name_element.text if name_element is not None else None)
                        or entry["href"].rstrip("/").rsplit("/", 1)[-1],
                "href": entry["raw_href"],
            })
        return books

    # -- calendar objects --------------------------------------------------

    async def calendar_query(self, calendar_href, component, start=None, end=None,
                             text=None, open_only=False, expand=False):
        """The objects of one component type in one calendar, filtered there.

        A REPORT rather than a PROPFIND: calendar-data is only defined for
        REPORT, and its filters are what keep "what is on this week" from
        downloading a decade. `text` is matched (any case) in the title by
        the server; `open_only` keeps tasks without a COMPLETED stamp -- a
        test on STATUS would drop the many tasks that have no STATUS at all.

        `expand` (with a range) has the server unroll repeating events: each
        occurrence in the range comes back as its own VEVENT, at the time it
        happens, in UTC (dates stay dates). Without it a monthly event is
        one master starting the month it was made. Events only: Nextcloud
        drops tasks from an expanded answer.
        """
        data = "<cal:calendar-data/>"
        if expand and start and end:
            data = (f'<cal:calendar-data><cal:expand start="{utc_stamp(start)}" '
                    f'end="{utc_stamp(end)}"/></cal:calendar-data>')
        filters = ""
        if start and end:
            filters += f'<cal:time-range start="{utc_stamp(start)}" end="{utc_stamp(end)}"/>'
        if open_only:
            filters += '<cal:prop-filter name="COMPLETED"><cal:is-not-defined/></cal:prop-filter>'
        if text:
            filters += (
                '<cal:prop-filter name="SUMMARY">'
                f'<cal:text-match collation="i;unicode-casemap">{xml_escape(text)}</cal:text-match>'
                "</cal:prop-filter>"
            )

        body = (
            f"{XML_HEADER}<cal:calendar-query {NS_DECL}>"
            f"<d:prop><d:getetag/>{data}</d:prop>"
            '<cal:filter><cal:comp-filter name="VCALENDAR">'
            f'<cal:comp-filter name="{component}">{filters}</cal:comp-filter>'
            "</cal:comp-filter></cal:filter></cal:calendar-query>"
        )
        return await self._objects("REPORT", calendar_href, body)

    async def calendar_by_uid(self, calendar_href, component, uid):
        body = (
            f"{XML_HEADER}<cal:calendar-query {NS_DECL}>"
            "<d:prop><d:getetag/><cal:calendar-data/></d:prop>"
            '<cal:filter><cal:comp-filter name="VCALENDAR">'
            f'<cal:comp-filter name="{component}">'
            '<cal:prop-filter name="UID">'
            f'<cal:text-match collation="i;octet">{uid}</cal:text-match>'
            "</cal:prop-filter></cal:comp-filter>"
            "</cal:comp-filter></cal:filter></cal:calendar-query>"
        )
        return await self._objects("REPORT", calendar_href, body)

    async def calendar_object(self, calendar_href, href):
        """Look up one item within a known collection without fetching a user-provided URL."""
        body = (
            f"{XML_HEADER}<cal:calendar-multiget {NS_DECL}>"
            "<d:prop><d:getetag/><cal:calendar-data/></d:prop>"
            f"<d:href>{xml_escape(href)}</d:href></cal:calendar-multiget>"
        )
        items = await self._objects("REPORT", calendar_href, body)
        return next((item for item in items if item["href"] == href), None)

    async def _objects(self, method, href, body):
        entries = await self.multistatus(method, href, body, timeout=120)
        objects = []
        for entry in entries:
            data = entry["props"].get(f"{{{CALDAV}}}calendar-data")
            if data is None or not (data.text or "").strip():
                continue
            etag = entry["props"].get(f"{{{DAV}}}getetag")
            objects.append({
                "href": entry["raw_href"],
                "etag": etag.text if etag is not None else None,
                "ics": data.text,
            })
        return objects

    async def get_object(self, href):
        _, headers, text = await self.request("GET", href)
        return {"href": href, "etag": headers.get("ETag"), "ics": text}

    async def put_object(self, href, ics, etag=None, create=False):
        headers = {"Content-Type": "text/calendar; charset=utf-8"}
        if create:
            headers["If-None-Match"] = "*"
        elif etag:
            # Refuse to overwrite an edit made from a phone between our read
            # and our write. The model is told to re-read and try again.
            headers["If-Match"] = etag
        status, response_headers, _ = await self.request(
            "PUT", href, body=ics, headers=headers
        )
        return {"href": href, "status": status, "etag": response_headers.get("ETag")}

    async def delete_object(self, href):
        await self.request("DELETE", href, allowed=(200, 202, 204, 404))
        return {"href": href, "deleted": True}

    async def move_object(self, href, calendar_href):
        """An event or task into another calendar, under the same file name:
        a WebDAV MOVE, which keeps it whole (its alarms, its other fields)."""
        destination = calendar_href.rstrip("/") + "/" + href.rstrip("/").rsplit("/", 1)[-1]
        await self.request("MOVE", href, headers={"Destination": self.url(destination), "Overwrite": "F"},
                           allowed=(201, 204))
        return destination

    # -- files -------------------------------------------------------------

    def files_path(self, path):
        clean = (path or "").strip().strip("/")
        return self.dav("files", self.user) + ("/" + quote(clean) if clean else "/")

    async def files_list(self, path=""):
        body = (
            f"{XML_HEADER}<d:propfind {NS_DECL}><d:prop>"
            "<d:resourcetype/><d:getcontentlength/><d:getlastmodified/>"
            "<d:getcontenttype/>"
            "</d:prop></d:propfind>"
        )
        entries = await self.multistatus("PROPFIND", self.files_path(path), body)

        root = unquote(urlparse(self.files_path(path)).path).rstrip("/")
        items = []
        for entry in entries:
            href = entry["href"].rstrip("/")
            if href == root:
                continue
            resourcetype = entry["props"].get(f"{{{DAV}}}resourcetype")
            directory = (
                resourcetype is not None
                and resourcetype.find(f"{{{DAV}}}collection") is not None
            )
            size = entry["props"].get(f"{{{DAV}}}getcontentlength")
            modified = entry["props"].get(f"{{{DAV}}}getlastmodified")
            items.append({
                "name": href.rsplit("/", 1)[-1],
                "path": href.split(f"/files/{self.user}", 1)[-1] or "/",
                "type": "folder" if directory else "file",
                "size": int(size.text) if size is not None and size.text else None,
                "modified": modified.text if modified is not None else None,
            })
        return items

    async def files_read(self, path, limit=60000):
        _, headers, text = await self.request("GET", self.files_path(path), timeout=120)
        truncated = len(text) > limit
        return {
            "path": path,
            "contentType": headers.get("Content-Type"),
            "truncated": truncated,
            "content": text[:limit],
        }

    async def files_write(self, path, content, *, create=False):
        headers = {"Content-Type": "text/plain; charset=utf-8"}
        if create:
            headers["If-None-Match"] = "*"
        status, _, _ = await self.request(
            "PUT", self.files_path(path), body=content,
            headers=headers, timeout=120,
        )
        return {"path": path, "status": status}

    async def files_read_bytes(self, path, limit=40 * 1024 * 1024):
        _, headers, data = await self.request_bytes("GET", self.files_path(path), limit=limit)
        return data, (headers.get("Content-Type") or "").split(";")[0]

    async def files_write_bytes(self, path, data, content_type="application/octet-stream", *, create=False):
        """A file of any kind; the folders on the way are made first."""
        folders = path.strip("/").split("/")[:-1]
        for depth in range(1, len(folders) + 1):
            await self.files_mkdir("/".join(folders[:depth]))
        headers = {"Content-Type": content_type or "application/octet-stream"}
        if create:
            headers["If-None-Match"] = "*"
        await self.request_bytes("PUT", self.files_path(path), data=data, headers=headers)
        return path.strip("/")

    async def files_exists(self, path):
        status, _, _ = await self.request("HEAD", self.files_path(path), allowed=(200, 404))
        return status == 200

    async def files_delete(self, path):
        await self.request("DELETE", self.files_path(path), allowed=(200, 202, 204, 404))
        return {"path": path, "deleted": True}

    async def files_move(self, source, destination):
        await self.request(
            "MOVE", self.files_path(source),
            headers={"Destination": self.files_path(destination), "Overwrite": "F"},
        )
        return {"from": source, "to": destination}

    async def files_copy(self, source, destination):
        await self.request("COPY", self.files_path(source),
                           headers={"Destination": self.files_path(destination), "Overwrite": "F", "Depth": "0"},
                           allowed=(201,))

    async def files_mkdir(self, path):
        await self.request("MKCOL", self.files_path(path), allowed=(201, 405))
        return {"path": path, "created": True}

    # -- search ------------------------------------------------------------

    async def search_providers(self):
        data = await self.ocs("GET", "/search/providers")
        return [(p.get("id"), p.get("name")) for p in data or []]

    async def search(self, provider, term, limit=8):
        """Nextcloud's own search (the magnifier in its web page), one provider."""
        data = await self.ocs("GET", f"/search/providers/{quote(provider)}/search",
                              params={"term": term, "limit": str(limit)})
        return (data or {}).get("entries", [])

    # -- contacts ----------------------------------------------------------

    async def addressbook_query(self, addressbook_href, text=None):
        """The cards of one address book, or those where `text` appears.

        The text is looked for by the server in every place a person can
        hide -- full name, name parts, nickname, organisation, email, phone
        -- at once (test="anyof").
        """
        card_filter = ""
        if text:
            match = (f'<card:text-match collation="i;unicode-casemap" match-type="contains">'
                     f"{xml_escape(text)}</card:text-match>")
            card_filter = '<card:filter test="anyof">' + "".join(
                f'<card:prop-filter name="{field}">{match}</card:prop-filter>'
                for field in ("FN", "N", "NICKNAME", "ORG", "EMAIL", "TEL")
            ) + "</card:filter>"
        body = (
            f"{XML_HEADER}<card:addressbook-query {NS_DECL}>"
            "<d:prop><d:getetag/><card:address-data/></d:prop>"
            f"{card_filter}</card:addressbook-query>"
        )
        entries = await self.multistatus(
            "REPORT", addressbook_href, body, timeout=120
        )

        cards = []
        for entry in entries:
            data = entry["props"].get(f"{{{CARDDAV}}}address-data")
            if data is None or not (data.text or "").strip():
                continue
            etag = entry["props"].get(f"{{{DAV}}}getetag")
            cards.append({
                "href": entry["raw_href"],
                "etag": etag.text if etag is not None else None,
                "vcard": data.text,
            })
        return cards

    async def put_card(self, href, card, create=False):
        headers = {"Content-Type": "text/vcard; charset=utf-8"}
        if create:
            headers["If-None-Match"] = "*"
        status, _, _ = await self.request("PUT", href, body=card, headers=headers)
        return {"href": href, "status": status}


# ---------------------------------------------------------------------------
# Building the objects we write
# ---------------------------------------------------------------------------


def new_calendar(component):
    calendar = Component("VCALENDAR")
    calendar.props = [
        ["VERSION", "", "2.0"],
        ["PRODID", "", PRODID],
        ["CALSCALE", "", "GREGORIAN"],
    ]
    calendar.children.append(component)
    return calendar


def new_event(uid=None):
    event = Component("VEVENT")
    event.set("UID", uid or str(uuid.uuid4()).upper())
    event.set("DTSTAMP", utc_stamp(now_utc()))
    event.set("CREATED", utc_stamp(now_utc()))
    return event


def new_todo(uid=None):
    todo = Component("VTODO")
    todo.set("UID", uid or str(uuid.uuid4()).upper())
    todo.set("DTSTAMP", utc_stamp(now_utc()))
    todo.set("CREATED", utc_stamp(now_utc()))
    todo.set("STATUS", "NEEDS-ACTION")
    return todo


def set_time(component, name, moment, all_day=False):
    """A DTSTART/DTEND/DUE, as a UTC stamp or a floating date.

    All-day entries must stay dates: writing midnight UTC instead moves the
    entry a day in either direction for anyone east or west of Greenwich,
    which is the classic way birthdays drift.
    """
    if all_day:
        day = moment.date() if isinstance(moment, datetime.datetime) else moment
        component.set(name, day.strftime("%Y%m%d"), ";VALUE=DATE")
    else:
        component.set(name, utc_stamp(moment))


def categories_of(component):
    """The tags of a task or event: every CATEGORIES line, split on its
    unescaped commas."""
    tags = []
    for name, _, value in component.props:
        if name != "CATEGORIES":
            continue
        for part in re.split(r"(?<!\\),", value):
            tag = unescape(part).strip()
            if tag and tag.casefold() not in (t.casefold() for t in tags):
                tags.append(tag)
    return tags


def set_categories(component, tags):
    component.remove("CATEGORIES")
    if tags:
        component.set("CATEGORIES", ",".join(escape(tag) for tag in tags))


def alarm(trigger, description, params=""):
    """A VALARM that shows `description` at `trigger`: "-PT1H" (an hour
    before the start), or a UTC stamp with params ";VALUE=DATE-TIME"."""
    component = Component("VALARM")
    component.set("ACTION", "DISPLAY")
    component.set_text("DESCRIPTION", description)
    component.set("TRIGGER", trigger, params)
    return component


def alarms_of(component, zone=None):
    """What the alarms of an event say, short: "1h before", "at Mon 12 Oct 21:00"."""
    said = []
    for child in component.all("VALARM"):
        trigger, params = child.raw("TRIGGER") or "", child.params("TRIGGER")
        if param(params, "VALUE") == "DATE-TIME" or re.fullmatch(r"\d{8}T\d{6}Z", trigger):
            try:
                moment = datetime.datetime.strptime(trigger, "%Y%m%dT%H%M%SZ").replace(
                    tzinfo=datetime.timezone.utc)
                said.append("at " + moment.astimezone(zone or datetime.timezone.utc).strftime("%a %d %b %H:%M"))
            except ValueError:
                said.append("at " + trigger)
            continue
        match = re.fullmatch(r"(-?)P(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?", trigger)
        if not match:
            said.append(trigger)
            continue
        sign, weeks, days, hours, minutes, _ = match.groups()
        parts = [f"{n}{unit}" for n, unit in ((weeks, "w"), (days, "d"), (hours, "h"), (minutes, "m")) if n]
        said.append((" ".join(parts) or "0m") + (" before" if sign == "-" else " after"))
    return said


def touch(component):
    component.set("LAST-MODIFIED", utc_stamp(now_utc()))
    component.set("DTSTAMP", utc_stamp(now_utc()))
    try:
        sequence = int(component.value("SEQUENCE", "0"))
    except ValueError:
        sequence = 0
    component.set("SEQUENCE", str(sequence + 1))


def main_component(calendar, name):
    """The component an edit applies to.

    A recurring event's file holds the master plus one VEVENT per modified
    occurrence, each carrying RECURRENCE-ID. Editing the first one found
    would silently edit a single occurrence, so the master -- the one without
    a RECURRENCE-ID -- is what this returns.
    """
    components = calendar.all(name) if calendar.name == "VCALENDAR" else []
    if not components:
        return None
    return next((c for c in components if c.get("RECURRENCE-ID") is None), components[0])


def vcard(full_name, email=None, phone=None, organisation=None, uid=None):
    """A vCard 3.0, which is what Nextcloud Contacts stores.

    Written by hand rather than through the Component model above: vCard
    shares iCalendar's line syntax but not its component nesting, and N
    before FN is required by 3.0 even when the two say the same thing.
    """
    identifier = uid or str(uuid.uuid4()).upper()
    parts = full_name.split()
    family = parts[-1] if len(parts) > 1 else full_name
    given = " ".join(parts[:-1]) if len(parts) > 1 else ""

    lines = [
        "BEGIN:VCARD",
        "VERSION:3.0",
        f"UID:{identifier}",
        f"N:{escape(family)};{escape(given)};;;",
        f"FN:{escape(full_name)}",
    ]
    if organisation:
        lines.append(f"ORG:{escape(organisation)}")
    if email:
        lines.append(f"EMAIL;TYPE=INTERNET:{email}")
    if phone:
        lines.append(f"TEL;TYPE=CELL:{phone}")
    lines.append(f"REV:{utc_stamp(now_utc())}")
    lines.append("END:VCARD")
    return identifier, "\r\n".join(fold(line) for line in lines)
