"""A month of expanded Nextcloud events in the phone's time zone."""

import asyncio
from calendar import monthrange
from datetime import date, datetime, timedelta, timezone
import re
from urllib.parse import urlsplit
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

import nextcloud_api as dav
from tasks import child, key


def phone_zone(name):
    # Android's ZoneId can also be a fixed offset when set manually.
    offset = re.fullmatch(r"(?:GMT|UTC)?([+-])(\d\d):([0-5]\d)", name)
    if offset:
        delta = timedelta(hours=int(offset[2]), minutes=int(offset[3]))
        return timezone(delta if offset[1] == "+" else -delta)
    if not re.fullmatch(r"[A-Za-z0-9/_.+-]{1,80}", name):
        raise ValueError
    try:
        return ZoneInfo(name)
    except ZoneInfoNotFoundError:
        raise ValueError from None


def moment(event, field, zone):
    raw = event.raw(field)
    if not raw:
        return None, False
    text, day = dav.parse_ics_time(raw, event.params(field), zone)
    return datetime.fromisoformat(text).replace(tzinfo=zone), day


def occurrence(event, name, zone):
    start, all_day = moment(event, "DTSTART", zone)
    if not start or event.raw("STATUS") == "CANCELLED":
        return None
    end, _ = moment(event, "DTEND", zone)
    if not end:
        duration = re.fullmatch(r"P(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?",
                                event.raw("DURATION", ""))
        if duration:
            w, d, h, m, s = map(int, duration.groups("0"))
            end = start + timedelta(weeks=w, days=d, hours=h, minutes=m, seconds=s)
        else:
            end = start + timedelta(days=int(all_day))
    # DTEND is exclusive. A meeting ending at midnight belongs to the previous day.
    last = max(start, end - timedelta(microseconds=1))
    return dict(start=start.date().isoformat(), last=last.date().isoformat(),
                clock="" if all_day else start.strftime("%H:%M"),
                until="" if all_day or end <= start else end.strftime("%H:%M"),
                name=event.value("SUMMARY", "")[:180] or "Untitled event",
                location=event.value("LOCATION", "")[:120], calendar=name[:64])


class Agenda:
    def __init__(self, cloud):
        self.cloud = cloud
        self.home = urlsplit(cloud.dav("calendars", cloud.user)).path + "/"
        self.cache = {}
        self.lock = asyncio.Lock()

    async def month(self, day, shift, tz, hide=""):
        today = date.fromisoformat(day)
        if not -120 <= shift <= 120 or (hide and not re.fullmatch(r"[0-9a-f]{32}(?:,[0-9a-f]{32}){0,199}", hide)):
            raise ValueError
        hidden = set(hide.split(","))
        zone = phone_zone(tz)
        year, index = divmod(today.month - 1 + shift, 12)
        first = datetime(today.year + year, index + 1, 1, tzinfo=zone)
        offset, count = monthrange(first.year, first.month)
        stop = first + timedelta(days=count)
        start = first.date().isoformat()
        days = [(first + timedelta(days=i)).date().isoformat() for i in range(count)]
        async with self.lock:
            # Filter before fetching or applying the event limit. The widget
            # keeps opaque collection IDs, so a rename preserves the choice.
            available = {key(c["href"]): c for c in await self.cloud.calendars(refresh=True)
                         if "VEVENT" in c["components"] and c["href"].endswith("/")
                         and child(self.home, c["href"][:-1])}
            choices = [dict(id=k, name=c["name"][:64]) for k, c in available.items()]
            calendars = [c for k, c in available.items() if k not in hidden]
            gate = asyncio.Semaphore(4)
            fresh = {}

            async def read(cal):
                tag = cal.get("ctag")
                key = (start, tz, cal["href"], cal["name"], tag)
                if tag and key in self.cache:
                    fresh[key] = self.cache[key]
                    return fresh[key]
                result = []
                async with gate:
                    objects = await self.cloud.calendar_query(cal["href"], "VEVENT", first, stop, expand=True)
                for obj in objects:
                    parsed = dav.parse_ics(obj["ics"])
                    for event in parsed.all("VEVENT") if parsed else ():
                        try:
                            item = occurrence(event, cal["name"], zone)
                        except (ValueError, OverflowError):
                            continue
                        if item and item["last"] >= start and item["start"] <= days[-1]:
                            result.append(item)
                fresh[key] = result
                return result

            replies = await asyncio.gather(*(read(c) for c in calendars), return_exceptions=True)
            errors = sum(isinstance(r, Exception) for r in replies)
            self.cache = fresh
        events = sorted((e for r in replies if isinstance(r, list) for e in r),
                        key=lambda e: (e["start"], e["clock"], e["name"]))
        # Compute the dots once per refresh instead of scanning the agenda in
        # every day cell every time the user edits a task.
        shown = events[:500]
        busy = [day for day in days if any(e["start"] <= day <= e["last"] for e in shown)]
        return dict(month=start, offset=offset, days=days, events=shown, busy=busy,
                    choices=choices, hide=hide, unavailable=bool(errors and errors == len(calendars)),
                    partial=bool(errors or len(shown) < len(events)), calendars=len(calendars),
                    synced=int(datetime.now(timezone.utc).timestamp()))
