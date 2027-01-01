"""The Home widget can only change versions of tasks it has been shown."""

from hashlib import sha256
import re
from urllib.parse import unquote, urlsplit

import nextcloud_api as dav


class Changed(Exception):
    """A list or a displayed task version has disappeared."""


def key(value):
    return sha256(value.encode()).hexdigest()[:32]


def child(folder, href):
    # DAV hrefs are server-supplied. Never send account credentials to another
    # origin or use a path outside the selected collection.
    if not href.startswith(folder) or folder.startswith("//"):
        return False
    name = unquote(href[len(folder):])
    return name not in (".", "..") and bool(re.fullmatch(r"[^/\\%?#\x00-\x1f]+", name))


def title_text(value):
    if not isinstance(value, str) or not value.strip() or len(value) > 1024 or re.search(r"[\x00-\x1f]", value):
        raise ValueError("Enter a single-line task title.")
    return value.strip()


class Tasks:
    def __init__(self, cloud):
        self.cloud = cloud
        self.home = urlsplit(cloud.dav("calendars", cloud.user)).path + "/"
        self.folder = None
        self.ctag = None
        self.objects = {}

    async def lists(self):
        return {key(cal["href"]): cal for cal in await self.cloud.calendars(refresh=True)
                if "VTODO" in cal["components"] and cal["href"].endswith("/")
                and child(self.home, cal["href"][:-1])}

    async def view(self, selected=""):
        calendars = await self.lists()
        if selected not in calendars:
            selected = next(iter(calendars), "")
        view = dict(lists=[dict(id=k, name=c["name"]) for k, c in calendars.items()],
                    selected=selected, writable=False, tasks=[])
        if not selected:
            self.folder, self.objects = None, {}
            return view

        cal = calendars[selected]
        folder, tag = cal["href"], cal.get("ctag")
        view["writable"] = cal["writable"]
        # Most polls only fetch collection names and change tags.
        if folder != self.folder or not tag or tag != self.ctag:
            objects = {}
            for obj in await self.cloud.calendar_query(folder, "VTODO"):
                if not child(folder, obj["href"]) or not obj["href"].endswith(".ics"):
                    continue
                calendar = dav.parse_ics(obj["ics"])
                todo = calendar and dav.main_component(calendar, "VTODO")
                if todo is None:
                    continue
                version = key(obj["href"] + "\n" + (obj["etag"] or ""))
                objects[version] = (obj, todo)
            self.folder, self.ctag, self.objects = folder, tag, objects

        for version, (obj, todo) in self.objects.items():
            done = todo.raw("STATUS") == "COMPLETED" or bool(todo.raw("COMPLETED"))
            editable = cal["writable"] and bool(re.fullmatch(r'"[^"\r\n]+"', obj["etag"] or ""))
            view["tasks"].append(dict(id=version, title=todo.value("SUMMARY", ""), done=done, editable=editable))
        view["tasks"].sort(key=lambda t: (t["done"], t["title"].casefold(), t["id"]))
        return view

    async def change(self, selected, action, version="", title=""):
        cal = (await self.lists()).get(selected)
        if not cal or cal["href"] != self.folder:
            raise Changed
        if not cal["writable"]:
            raise PermissionError
        self.ctag = None  # Refresh even if the server times out after applying a change.
        if action == "add":
            todo = dav.new_todo()
            todo.set_text("SUMMARY", title_text(title))
            dav.touch(todo)
            await self.cloud.put_object(self.folder + todo.raw("UID") + ".ics",
                                        dav.serialize(dav.new_calendar(todo)), create=True)
            return

        if version not in self.objects:
            raise Changed
        obj, _ = self.objects[version]
        etag = obj["etag"]
        if not re.fullmatch(r'"[^"\r\n]+"', etag or ""):
            raise PermissionError
        if action == "delete":
            await self.cloud.request("DELETE", obj["href"], headers={"If-Match": etag})
        else:
            calendar = dav.parse_ics(obj["ics"])
            todo = dav.main_component(calendar, "VTODO")
            if action == "edit":
                todo.set_text("SUMMARY", title_text(title))
            elif action == "complete":
                todo.set("STATUS", "COMPLETED")
                todo.set("PERCENT-COMPLETE", "100")
                todo.set("COMPLETED", dav.utc_stamp(dav.now_utc()))
            elif action == "reopen":
                todo.set("STATUS", "NEEDS-ACTION")
                todo.set("PERCENT-COMPLETE", "0")
                todo.remove("COMPLETED")
            else:
                raise ValueError("Unknown task action.")
            dav.touch(todo)
            await self.cloud.put_object(obj["href"], dav.serialize(calendar), etag=etag)
        del self.objects[version]
