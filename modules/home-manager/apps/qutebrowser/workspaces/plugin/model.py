"""Workspaces data: spaces, folders, tabs and containers, kept in Zen's layout.

Pure Python (no Qt, no qutebrowser), so it is tested on its own:
tests/qutebrowser-workspaces/test_model.py.

What is kept, as in Zen (zen-browser/desktop, src/zen):
  - A space (Zen's "workspace") has a name, an icon and a default container.
  - Essentials: tabs shown in every space, as icons at the top.
  - Pinned tabs of a space, loose or in folders and subfolders (5 levels
    below the top one at most). They stay when closed: closing one only
    unloads it and takes it back to the page it was pinned on.
  - Normal tabs of a space, below the pinned ones.
  - Containers: Firefox's contextual identities, each with its own cookies
    and site storage.
  - Temporary containers (as Firefox's Temporary Containers add-on): a
    container made for one tab and the tabs opened from it, kept in memory
    only, gone with its cookies when its last tab goes. A tab's container
    is then negative: -1 is "Temporary 1", shown in white. A space with no
    container of its own opens each new tab in a new one (and so does one
    with Space.temporary): no tab of a space runs without a container.

The file (to_json / from_json) is the "sidebar" object of Zen's
zen-sessions.jsonlz4, uncompressed, plus a few keys of ours:
  spaces, tabs, folders, groups, splitViewData   Zen's
  activeZenSpace                                 the space shown
  containers                                     Firefox's containers.json
  qutebrowser                                    sidebar state, other windows
and, on a tab, qutebrowserTempContainer (its temporary container's number;
userContextId is 0 then, so Zen reads it as no container) and
qutebrowserRoute (its own way out: "tor", "dns" or "vpn:NAME"; route.py), and, on a
space, qutebrowserTemporaryTabs. Tabs are listed in order; a folder sits
right after the item named by its prevSiblingInfo ("start": first in its
folder or space), the way Zen puts folders back.
"""

import re
import time
import urllib.parse
import uuid as uuidlib

MAX_SUBFOLDERS = 5          # zen.folders.max-subfolders
MAX_ESSENTIALS = 12         # zen.tabs.essentials.max
DEFAULT_SPACE_NAME = "Space"
FOLDER_GROUP_COLOR = "zen-workspace-color"
FORMAT_VERSION = 1

# Firefox's own four containers have no name in containers.json: only an
# l10nId (older Firefox) or nothing but their number (newer Firefox, Zen).
BUILTIN_CONTAINER_NAMES = {
    "user-context-personal": "Personal",
    "user-context-work": "Work",
    "user-context-banking": "Banking",
    "user-context-shopping": "Shopping",
}
BUILTIN_CONTAINER_IDS = {1: "Personal", 2: "Work", 3: "Banking", 4: "Shopping"}

# The container colors of Firefox (and Zen).
CONTAINER_COLORS = {
    "blue": "#37adff",
    "turquoise": "#00c79a",
    "green": "#51cd00",
    "yellow": "#ffcb00",
    "orange": "#ff9f00",
    "red": "#ff613d",
    "pink": "#ff4bda",
    "purple": "#af51f5",
    "cyan": "#00c8d7",
    "gray": "#8f8f9d",
    "toolbar": "#7c7c7d",
}

ESSENTIALS = ("essentials", None)

# What asks for a new temporary container (:ws-open temp, the pickers); the
# temporary containers themselves are negative ids on tabs.
NEW_TEMPORARY = "temporary"
# Every temporary container is white (Firefox has no white container).
TEMPORARY_COLOR = "white"
COLOR_HEX = dict(CONTAINER_COLORS, white="#ffffff")
_TEMPORARY_WORDS = ("temp", "tmp", "temporary", "new temporary")

# Pages a Zen/Firefox session can hold that qutebrowser can't open.
_UNLOADABLE_PREFIXES = ("about:", "chrome:", "moz-extension:", "resource:",
                        "jar:", "moz-", "javascript:")


def pinned_of(space_uuid):
    """Where the top-level pinned items of a space are."""
    return ("pinned", space_uuid)


def normal_of(space_uuid):
    """Where the normal tabs of a space are."""
    return ("normal", space_uuid)


def folder_of(folder_id):
    """Where the items inside a folder are."""
    return ("folder", folder_id)


def now_ms():
    return int(time.time() * 1000)


def new_tab_id():
    """A tab or folder id the way Zen makes them: <ms>-<uuid>."""
    return f"{now_ms()}-{uuidlib.uuid4()}"


def new_space_uuid():
    """A space id the way Zen makes them: {uuid}."""
    return "{%s}" % uuidlib.uuid4()


def default_theme():
    """The theme a new Zen space gets (nsZenThemePicker.getTheme([]))."""
    return {"type": "gradient", "gradientColors": [], "opacity": 0.5,
            "texture": 0}


class ModelError(Exception):

    """Something the workspaces can't do; the text is shown to the user."""


# --- URLs and history entries ----------------------------------------------

def loadable(url):
    """Whether qutebrowser can open this address."""
    return bool(url) and not url.startswith(_UNLOADABLE_PREFIXES)


def ascii_url(url):
    """The address with every non-ASCII part encoded (qutebrowser needs it)."""
    if url.isascii():
        return url
    parts = urllib.parse.urlsplit(url)
    netloc = parts.netloc
    host = parts.hostname or ""
    if host and not host.isascii():
        try:
            netloc = netloc.replace(host, host.encode("idna").decode("ascii"))
        except UnicodeError:
            pass
    safe = "/%:@!$&'()*+,;=-._~?#"
    return urllib.parse.urlunsplit((
        parts.scheme,
        urllib.parse.quote(netloc, safe=safe + "[]"),
        urllib.parse.quote(parts.path, safe=safe),
        urllib.parse.quote(parts.query, safe=safe),
        urllib.parse.quote(parts.fragment, safe=safe),
    ))


def clean_entry(entry):
    """One history entry as we keep it, or None when it can't be opened."""
    if not isinstance(entry, dict):
        return None
    url = entry.get("url")
    if not isinstance(url, str) or not url:
        return None
    if url.startswith("about:reader?"):
        inner = urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)
        url = inner.get("url", [url])[0]
    if not loadable(url):
        return None
    title = entry.get("title")
    out = {"url": ascii_url(url),
           "title": title if isinstance(title, str) and title else url}
    original = entry.get("originalURI")
    if isinstance(original, str) and original != url and loadable(original):
        out["originalURI"] = ascii_url(original)
    if isinstance(entry.get("lastVisited"), str):
        out["lastVisited"] = entry["lastVisited"]
    if isinstance(entry.get("zoom"), (int, float)) and not isinstance(
            entry.get("zoom"), bool):
        out["zoom"] = entry["zoom"]
    if isinstance(entry.get("scroll"), str):
        out["scroll"] = entry["scroll"]
    return out


def entries_from_qb(data):
    """History entries and the active one (1-based) from qutebrowser's tab data.

    data is what qutebrowser's SessionManager._save_tab gives: {"history":
    [{url, title, original-url?, active?, last_visited, zoom?, scroll-pos?}]}.
    """
    entries = []
    index = 0
    for item in (data or {}).get("history") or []:
        url = item.get("url")
        if not url:
            continue
        entry = {"url": url, "title": item.get("title") or url}
        if item.get("original-url") and item["original-url"] != url:
            entry["originalURI"] = item["original-url"]
        if item.get("last_visited"):
            entry["lastVisited"] = item["last_visited"]
        if "zoom" in item:
            entry["zoom"] = item["zoom"]
        pos = item.get("scroll-pos")
        if pos:
            entry["scroll"] = "{},{}".format(pos.get("x", 0), pos.get("y", 0))
        entries.append(entry)
        if item.get("active"):
            index = len(entries)
    if entries and not index:
        index = len(entries)
    return entries, index


def qb_from_entries(entries, index, pinned=False):
    """qutebrowser's tab data (for SessionManager._load_tab) from history entries."""
    history = []
    for number, entry in enumerate(entries, start=1):
        item = {"url": ascii_url(entry["url"]),
                "title": entry.get("title") or entry["url"],
                "pinned": pinned}
        if entry.get("originalURI"):
            item["original-url"] = ascii_url(entry["originalURI"])
        if entry.get("lastVisited"):
            item["last_visited"] = entry["lastVisited"]
        if "zoom" in entry:
            item["zoom"] = entry["zoom"]
        if entry.get("scroll"):
            try:
                x, y = (int(float(v)) for v in entry["scroll"].split(",", 1))
            except ValueError:
                pass
            else:
                item["scroll-pos"] = {"x": x, "y": y}
        if number == index:
            item["active"] = True
        history.append(item)
    return {"history": history}


# --- the pieces --------------------------------------------------------------

class Space:

    """A space (Zen's workspace): its pinned tree and its normal tabs."""

    def __init__(self, uuid, name, icon=None, container=0, theme=None,
                 collapsed_pins=False, extra=None, temporary=False):
        self.uuid = uuid
        self.name = name
        self.icon = icon
        self.container = container
        self.temporary = temporary   # each new tab in a new temporary container
        self.theme = theme if theme is not None else default_theme()
        self.collapsed_pins = collapsed_pins
        self.extra = extra or {}
        self.pinned = []      # top-level pinned items: tab and folder ids
        self.normal = []      # normal tab ids
        self.selected = None  # the tab last selected in this space

    def __repr__(self):
        return f"<Space {self.name!r} {self.uuid}>"


class Folder:

    """A folder of pinned tabs (and subfolders) in one space."""

    def __init__(self, folder_id, name, space=None, parent=None,
                 collapsed=False, icon=None, extra=None):
        self.id = folder_id
        self.name = name
        self.space = space
        self.parent = parent
        self.collapsed = collapsed
        self.icon = icon
        self.extra = extra or {}
        self.children = []

    def __repr__(self):
        return f"<Folder {self.name!r} {self.id}>"


class Tab:

    """A tab: where it sits, its history and what Zen keeps about it."""

    def __init__(self, tab_id, space, *, pinned=False, essential=False,
                 folder=None, entries=None, index=1, container=0, image=None,
                 static_label=None, pinned_icon=None, pin_initial=None,
                 last_accessed=0, route=None, extra=None):
        self.id = tab_id
        self.space = space
        self.pinned = pinned or essential
        self.essential = essential
        self.folder = folder
        self.entries = entries or [{"url": "about:blank",
                                    "title": "about:blank"}]
        self.index = max(1, min(index or 1, len(self.entries)))
        self.container = container
        self.image = image
        self.static_label = static_label
        self.pinned_icon = pinned_icon
        self.pin_initial = pin_initial
        self.last_accessed = last_accessed
        self.route = route   # its own way out (VPN, Tor, custom DNS), or None: route.py
        self.extra = extra or {}

    @property
    def entry(self):
        return self.entries[self.index - 1]

    @property
    def url(self):
        return self.entry["url"]

    @property
    def title(self):
        return self.static_label or self.entry.get("title") or self.url

    def set_location(self, url, title=""):
        """Make the tab a fresh one on this address (no history)."""
        self.entries = [{"url": url, "title": title or url}]
        self.index = 1

    def changed_from_pin(self):
        """Whether a pinned tab is on another page than the one it was pinned on."""
        return bool(self.pinned and self.pin_initial
                    and self.pin_initial.get("url") != self.url)

    def __repr__(self):
        return f"<Tab {self.title!r} {self.id}>"


def _position(items, before=None, after=None, index=None):
    if before is not None and before in items:
        return items.index(before)
    if after is not None and after in items:
        return items.index(after) + 1
    if index is not None:
        return max(0, min(index, len(items)))
    return len(items)


class Store:

    """Every space, folder, tab and container, and the order they are in."""

    def __init__(self):
        self.spaces = []
        self.folders = {}
        self.tabs = {}
        self.essentials = []
        self.active = None
        self.containers = []        # Firefox identities: dicts
        self.last_container_id = 0
        self.ui = {}                # the "qutebrowser" key
        self.extra = {}             # other top-level keys, kept as they are

    @classmethod
    def new(cls, name=DEFAULT_SPACE_NAME):
        store = cls()
        store.add_space(name)
        return store

    # --- lookups ---------------------------------------------------------

    def space(self, uuid):
        for space in self.spaces:
            if space.uuid == uuid:
                return space
        raise ModelError(f"There is no space {uuid}.")

    @property
    def active_space(self):
        return self.space(self.active)

    def space_index(self, uuid):
        return [s.uuid for s in self.spaces].index(uuid)

    def find_space(self, text):
        """A space by its id, name, number (from 1) or the start of its name."""
        text = (text or "").strip()
        if not text:
            return None
        for space in self.spaces:
            if space.uuid == text:
                return space
        lower = text.lower()
        for space in self.spaces:
            if space.name.lower() == lower:
                return space
        if text.isdigit() and 1 <= int(text) <= len(self.spaces):
            return self.spaces[int(text) - 1]
        starts = [s for s in self.spaces if s.name.lower().startswith(lower)]
        return starts[0] if len(starts) == 1 else None

    def tab(self, tab_id):
        try:
            return self.tabs[tab_id]
        except KeyError:
            raise ModelError("That tab is gone.") from None

    def folder(self, folder_id):
        try:
            return self.folders[folder_id]
        except KeyError:
            raise ModelError("That folder is gone.") from None

    def where(self, item_id):
        """The list an item sits in: ESSENTIALS, pinned_of, folder_of or normal_of."""
        if item_id in self.folders:
            folder = self.folders[item_id]
            if folder.parent:
                return folder_of(folder.parent)
            return pinned_of(folder.space)
        tab = self.tab(item_id)
        if tab.essential:
            return ESSENTIALS
        if tab.folder:
            return folder_of(tab.folder)
        if tab.pinned:
            return pinned_of(tab.space)
        return normal_of(tab.space)

    def items(self, where):
        """The (live) list of ids at a place."""
        kind, key = where
        if kind == "essentials":
            return self.essentials
        if kind == "pinned":
            return self.space(key).pinned
        if kind == "normal":
            return self.space(key).normal
        if kind == "folder":
            return self.folder(key).children
        raise ModelError(f"Unknown place {where!r}.")

    def level(self, folder_id):
        """How deep a folder is: 0 for a top-level one."""
        level = 0
        folder = self.folder(folder_id)
        while folder.parent:
            level += 1
            folder = self.folders[folder.parent]
        return level

    def height(self, folder_id):
        """How many levels of subfolders a folder has under it."""
        subs = [c for c in self.folder(folder_id).children if c in self.folders]
        return 1 + max((self.height(c) for c in subs), default=-1) if subs else 0

    def subtree(self, folder_id):
        """Every item id under a folder, depth first."""
        out = []
        for child in self.folder(folder_id).children:
            out.append(child)
            if child in self.folders:
                out.extend(self.subtree(child))
        return out

    def folder_tabs(self, folder_id):
        return [i for i in self.subtree(folder_id) if i in self.tabs]

    def pinned_order(self, uuid):
        """The pinned tabs of a space, top to bottom, folders opened."""
        out = []

        def walk(ids):
            for item in ids:
                if item in self.folders:
                    walk(self.folders[item].children)
                else:
                    out.append(item)
        walk(self.space(uuid).pinned)
        return out

    def space_tabs(self, uuid):
        """Every tab of a space (pinned and normal), not the essentials."""
        return self.pinned_order(uuid) + list(self.space(uuid).normal)

    def visible_rows(self, uuid, keep=None):
        """The tabs the sidebar shows for a space, top to bottom.

        Essentials, then the pinned tabs (not those in closed folders, except
        keep: the selected tab stays shown, as in Zen), then the normal tabs.
        """
        rows = list(self.essentials)
        space = self.space(uuid)

        def walk(ids, hidden):
            for item in ids:
                if item in self.folders:
                    folder = self.folders[item]
                    walk(folder.children, hidden or folder.collapsed)
                elif not hidden or item == keep:
                    rows.append(item)
        walk(space.pinned, space.collapsed_pins)
        rows.extend(space.normal)
        return rows

    def folder_path(self, folder_id):
        names = []
        folder = self.folder(folder_id)
        while True:
            names.append(folder.name)
            if not folder.parent:
                break
            folder = self.folders[folder.parent]
        return "/".join(reversed(names))

    def folder_by_path(self, uuid, path):
        parts = [p.strip() for p in (path or "").split("/") if p.strip()]
        if not parts:
            return None
        items = self.space(uuid).pinned
        folder = None
        for part in parts:
            matches = [i for i in items if i in self.folders
                       and self.folders[i].name.lower() == part.lower()]
            if not matches:
                return None
            folder = self.folders[matches[0]]
            items = folder.children
        return folder

    def location(self, item_id):
        """Where an item is, in words: "Work › Docs" or "Essentials"."""
        where = self.where(item_id)
        if where == ESSENTIALS:
            return "Essentials"
        kind, key = where
        if kind == "folder":
            folder = self.folders[key]
            return f"{self.space(folder.space).name} › {self.folder_path(key)}"
        return self.space(key).name

    # --- spaces ----------------------------------------------------------

    def add_space(self, name, icon=None, container=0, index=None, uuid=None):
        name = (name or "").strip() or DEFAULT_SPACE_NAME
        space = Space(uuid or new_space_uuid(), name, icon=icon,
                      container=container)
        self.spaces.insert(_position(self.spaces, index=index), space)
        if self.active is None:
            self.active = space.uuid
        return space

    def remove_space(self, uuid):
        """Remove a space with its tabs and folders; returns the removed tab ids."""
        space = self.space(uuid)
        if len(self.spaces) == 1:
            raise ModelError("The last space can't be removed.")
        removed = self.space_tabs(uuid)
        for tab_id in removed:
            del self.tabs[tab_id]
        for folder_id in [f for f, folder in self.folders.items()
                          if folder.space == uuid]:
            del self.folders[folder_id]
        position = self.space_index(uuid)
        self.spaces.remove(space)
        if self.active == uuid:
            self.active = self.spaces[min(position, len(self.spaces) - 1)].uuid
        for tab_id in self.essentials:
            if self.tabs[tab_id].space == uuid:
                self.tabs[tab_id].space = self.active
        return removed

    def move_space(self, uuid, index):
        space = self.space(uuid)
        self.spaces.remove(space)
        self.spaces.insert(_position(self.spaces, index=index), space)

    def set_active(self, uuid):
        self.space(uuid)
        self.active = uuid

    # --- tabs ------------------------------------------------------------

    def add_tab(self, space, where=None, *, before=None, after=None,
                index=None, tab_id=None, **fields):
        """A new tab in a space; normal unless where says otherwise."""
        self.space(space)
        where = where or normal_of(space)
        tab = Tab(tab_id or new_tab_id(), space, **fields)
        if tab.id in self.tabs or tab.id in self.folders:
            tab.id = new_tab_id()
        kind, key = where
        if kind == "essentials" and len(self.essentials) >= MAX_ESSENTIALS:
            raise ModelError(f"Essentials hold {MAX_ESSENTIALS} tabs at most.")
        items = self.items(where)
        self.tabs[tab.id] = tab
        items.insert(_position(items, before, after, index), tab.id)
        self._set_tab_place(tab, where, was_pinned=tab.pinned)
        return tab

    def remove_tab(self, tab_id):
        self.items(self.where(tab_id)).remove(tab_id)
        del self.tabs[tab_id]
        for space in self.spaces:
            if space.selected == tab_id:
                space.selected = None

    def rekey_tab(self, tab_id, new_id):
        """Give a tab another id, in its place (as Firefox does when it
        reopens a tab in another container: for Zen's sync it is a new tab)."""
        tab = self.tab(tab_id)
        if new_id in self.tabs or new_id in self.folders:
            raise ModelError("That id is taken.")
        items = self.items(self.where(tab_id))
        items[items.index(tab_id)] = new_id
        del self.tabs[tab_id]
        tab.id = new_id
        self.tabs[new_id] = tab
        for space in self.spaces:
            if space.selected == tab_id:
                space.selected = new_id

    def _set_tab_place(self, tab, where, was_pinned):
        kind, key = where
        if kind == "essentials":
            tab.essential, tab.pinned, tab.folder = True, True, None
        elif kind == "pinned":
            tab.essential, tab.pinned, tab.folder = False, True, None
            tab.space = key
        elif kind == "folder":
            tab.essential, tab.pinned, tab.folder = False, True, key
            tab.space = self.folders[key].space
        else:
            tab.essential, tab.pinned, tab.folder = False, False, None
            tab.space = key
            tab.pin_initial = None
        if tab.pinned and not was_pinned and tab.pin_initial is None:
            # Zen keeps the page a tab was pinned on, to go back to it.
            tab.pin_initial = {"url": tab.url, "title": tab.entry.get("title")
                               or tab.url}

    def move(self, item_id, where, *, before=None, after=None, index=None):
        """Move a tab or folder; it becomes pinned, normal or essential by place."""
        kind, key = where
        target = self.items(where)
        if item_id in self.folders:
            if kind not in ("pinned", "folder"):
                raise ModelError("Folders live among the pinned tabs.")
            if kind == "folder":
                if key == item_id or key in self.subtree(item_id):
                    raise ModelError("A folder can't go inside itself.")
                if self.level(key) + 1 + self.height(item_id) > MAX_SUBFOLDERS:
                    raise ModelError(
                        f"Folders go {MAX_SUBFOLDERS} levels deep at most.")
        else:
            tab = self.tab(item_id)
            if (kind == "essentials" and not tab.essential
                    and len(self.essentials) >= MAX_ESSENTIALS):
                raise ModelError(
                    f"Essentials hold {MAX_ESSENTIALS} tabs at most.")
        self.items(self.where(item_id)).remove(item_id)
        target.insert(_position(target, before, after, index), item_id)
        if item_id in self.folders:
            folder = self.folders[item_id]
            folder.parent = key if kind == "folder" else None
            space = key if kind == "pinned" else self.folders[key].space
            self._set_folder_space(item_id, space)
        else:
            tab = self.tabs[item_id]
            self._set_tab_place(tab, where, was_pinned=tab.pinned)

    def _set_folder_space(self, folder_id, space):
        folder = self.folders[folder_id]
        folder.space = space
        for child in folder.children:
            if child in self.folders:
                self._set_folder_space(child, space)
            else:
                self.tabs[child].space = space

    def pin(self, tab_id, folder_id=None):
        """Pin a tab: at the end of the pinned tabs, or into a folder."""
        tab = self.tab(tab_id)
        where = folder_of(folder_id) if folder_id else pinned_of(tab.space)
        self.move(tab_id, where)

    def unpin(self, tab_id):
        """Make a pinned (or essential) tab a normal one, at the top of the list."""
        tab = self.tab(tab_id)
        space = tab.space if tab.space else self.active
        if tab.essential:
            space = self.active
        self.move(tab_id, normal_of(space), index=0)

    def step(self, tab_id, up):
        """Move a tab one row up or down the sidebar (Alt+Shift+K / J).

        Normal tabs move among themselves, and from the top one up into the
        pinned tabs, at their end. Pinned tabs move row by row, into an open
        folder they meet and out of the folder at its ends, and from the last
        pinned row down into the normal tabs, at their top. Essentials move
        among themselves. Returns whether it moved.
        """
        where = self.where(tab_id)
        kind, key = where
        items = self.items(where)
        i = items.index(tab_id)
        to = i - 1 if up else i + 1
        if kind in ("essentials", "normal"):
            if 0 <= to < len(items):
                self.move(tab_id, where, index=to)
            elif kind == "normal" and up:
                self.move(tab_id, pinned_of(key))
            else:
                return False
            return True
        if 0 <= to < len(items):
            beside = items[to]
            folder = self.folders.get(beside)
            if folder is not None and not folder.collapsed:
                # Into the open folder: at its end going up, its top going down.
                self.move(tab_id, folder_of(beside),
                          index=len(folder.children) if up else 0)
            else:
                self.move(tab_id, where, index=to)
        elif kind == "folder":
            # Out of the folder, just above or below it.
            if up:
                self.move(tab_id, self.where(key), before=key)
            else:
                self.move(tab_id, self.where(key), after=key)
        elif up:
            return False
        else:
            self.unpin(tab_id)
        return True

    def set_essential(self, tab_id, on):
        tab = self.tab(tab_id)
        if on and not tab.essential:
            self.move(tab_id, ESSENTIALS)
        elif not on and tab.essential:
            self.unpin(tab_id)

    def move_to_space(self, item_id, uuid):
        """Move a tab or folder to another space, in the same kind of place."""
        self.space(uuid)
        if item_id in self.folders:
            self.move(item_id, pinned_of(uuid))
            return
        tab = self.tab(item_id)
        if tab.essential:
            tab.space = uuid
        elif tab.pinned:
            self.move(item_id, pinned_of(uuid))
        else:
            self.move(item_id, normal_of(uuid), index=0)

    # --- folders ---------------------------------------------------------

    def add_folder(self, space, name, *, parent=None, before=None, after=None,
                   index=None, collapsed=False, icon=None, folder_id=None):
        self.space(space)
        if parent:
            parent_folder = self.folder(parent)
            if self.level(parent) + 1 > MAX_SUBFOLDERS:
                raise ModelError(
                    f"Folders go {MAX_SUBFOLDERS} levels deep at most.")
            space = parent_folder.space
        folder = Folder(folder_id or new_tab_id(),
                        (name or "").strip() or "New Folder", space=space,
                        parent=parent, collapsed=collapsed, icon=icon)
        if folder.id in self.folders or folder.id in self.tabs:
            folder.id = new_tab_id()
        self.folders[folder.id] = folder
        items = self.items(folder_of(parent) if parent else pinned_of(space))
        items.insert(_position(items, before, after, index), folder.id)
        return folder

    def ensure_folder_path(self, space, path):
        """The folder at "A/B/C" in a space, made where it is missing."""
        parts = [p.strip() for p in (path or "").split("/") if p.strip()]
        if not parts:
            raise ModelError("Give a folder name.")
        parent = None
        items = self.space(space).pinned
        for part in parts:
            matches = [i for i in items if i in self.folders
                       and self.folders[i].name.lower() == part.lower()]
            if matches:
                folder = self.folders[matches[0]]
            else:
                folder = self.add_folder(space, part, parent=parent)
            parent = folder.id
            items = folder.children
        return self.folders[parent]

    def remove_folder(self, folder_id, keep_items=True):
        """Remove a folder; its items move up (keep_items) or go too.

        Returns the ids of the tabs that went.
        """
        folder = self.folder(folder_id)
        items = self.items(self.where(folder_id))
        position = items.index(folder_id)
        if keep_items:
            children = list(folder.children)
            items[position:position + 1] = children
            for child in children:
                if child in self.folders:
                    self.folders[child].parent = folder.parent
                else:
                    self.tabs[child].folder = folder.parent
            del self.folders[folder_id]
            return []
        removed = self.folder_tabs(folder_id)
        for item in self.subtree(folder_id):
            if item in self.folders:
                del self.folders[item]
            else:
                del self.tabs[item]
                for space in self.spaces:
                    if space.selected == item:
                        space.selected = None
        items.remove(folder_id)
        del self.folders[folder_id]
        return removed

    def collapse_all(self, uuid):
        for folder in self.folders.values():
            if folder.space == uuid:
                folder.collapsed = True

    # --- containers ------------------------------------------------------

    def container(self, container_id):
        """The identity of a container; a temporary one gets a made-up one."""
        if isinstance(container_id, int) and container_id < 0:
            number = -container_id
            return {"userContextId": container_id, "public": True,
                    "icon": "circle", "temporary": True,
                    "color": TEMPORARY_COLOR,
                    "name": f"Temporary {number}"}
        for identity in self.containers:
            if identity["userContextId"] == container_id:
                return identity
        return None

    def temporary_in_use(self):
        """The numbers of the temporary containers some tab is in."""
        return {-t.container for t in self.tabs.values() if t.container < 0}

    def container_name(self, container_id):
        identity = self.container(container_id)
        return identity["name"] if identity else ""

    def find_container(self, text):
        """A container by its name or number; None for "none"/"default"/0.

        "temp" (or tmp, temporary) asks for a new temporary container: its
        userContextId is NEW_TEMPORARY. "temp2" (or "Temporary 2") is the
        temporary container 2 while some tab is in it.
        """
        text = (text or "").strip()
        if text.lower() in ("", "none", "default", "no container", "0"):
            return None
        lower = text.lower()
        if lower in _TEMPORARY_WORDS:
            return {"userContextId": NEW_TEMPORARY,
                    "name": "a new temporary container"}
        match = re.fullmatch(r"(?:temp|tmp|temporary)\s*(\d+)", lower)
        if match:
            number = int(match.group(1))
            if number not in self.temporary_in_use():
                raise ModelError(f"No tab is in the temporary container {number}.")
            return self.container(-number)
        for identity in self.containers:
            if identity["name"].lower() == lower:
                return identity
        if text.isdigit():
            identity = self.container(int(text))
            if identity:
                return identity
        raise ModelError(f"There is no container {text!r}.")

    def add_container(self, name, color="blue", icon="fingerprint"):
        name = (name or "").strip()
        if not name:
            raise ModelError("Give the container a name.")
        if any(i["name"].lower() == name.lower() for i in self.containers):
            raise ModelError(f"There is a container {name!r} already.")
        if color not in CONTAINER_COLORS:
            raise ModelError("Colors: " + ", ".join(CONTAINER_COLORS) + ".")
        self.last_container_id = max(
            [self.last_container_id] + [i["userContextId"]
                                        for i in self.containers]) + 1
        identity = {"userContextId": self.last_container_id, "public": True,
                    "icon": icon or "fingerprint", "color": color,
                    "name": name}
        self.containers.append(identity)
        return identity

    def remove_container(self, container_id):
        """Remove a container; returns the tabs that were in it (now in none)."""
        if not isinstance(container_id, int) or container_id < 0:
            raise ModelError("A temporary container goes by itself, with its "
                             "last tab.")
        identity = self.container(container_id)
        if identity is None:
            raise ModelError("There is no such container.")
        self.containers.remove(identity)
        for space in self.spaces:
            if space.container == container_id:
                space.container = 0
        moved = []
        for tab in self.tabs.values():
            if tab.container == container_id:
                tab.container = 0
                moved.append(tab.id)
        return moved

    # --- checks (for the tests) -------------------------------------------

    def check(self):
        """Raise AssertionError when the ids and the places disagree."""
        seen = {}
        places = [ESSENTIALS] + [p(s.uuid) for s in self.spaces
                                 for p in (pinned_of, normal_of)]
        places += [folder_of(f) for f in self.folders]
        for where in places:
            for item in self.items(where):
                assert item not in seen, f"{item} in {seen.get(item)} and {where}"
                seen[item] = where
                assert self.where(item) == where, (item, self.where(item), where)
        assert set(seen) == set(self.tabs) | set(self.folders), "lost items"
        for tab in self.tabs.values():
            assert tab.space in [s.uuid for s in self.spaces], tab
            assert 1 <= tab.index <= len(tab.entries), tab
        for folder in self.folders.values():
            assert self.level(folder.id) <= MAX_SUBFOLDERS, folder
            if folder.parent:
                assert self.folders[folder.parent].space == folder.space

    # --- the file --------------------------------------------------------

    def to_json(self):
        """The data in Zen's sidebar layout (see the module docstring)."""
        selected = {s.selected for s in self.spaces if s.selected}
        tabs = [self._tab_json(self.tabs[t], selected) for t in self.essentials]
        folders = []
        for space in self.spaces:
            self._walk_json(space.pinned, None, tabs, folders, selected)
            tabs.extend(self._tab_json(self.tabs[t], selected)
                        for t in space.normal)
        groups = [{"pinned": True, "essential": False, "splitView": False,
                   "id": f["id"], "name": f["name"],
                   "color": FOLDER_GROUP_COLOR, "collapsed": f["collapsed"]}
                  for f in folders]
        out = dict(self.extra)
        out.update({
            "lastCollected": now_ms(),
            "spaces": [self._space_json(s) for s in self.spaces],
            "tabs": tabs,
            "folders": folders,
            "groups": groups,
            "splitViewData": [],
            "activeZenSpace": self.active,
            "containers": {"version": 5,
                           "lastUserContextId": self.last_container_id,
                           "identities": [dict(i) for i in self.containers]},
            "qutebrowser": dict(self.ui, formatVersion=FORMAT_VERSION),
        })
        return out

    def _walk_json(self, ids, parent, tabs, folders, selected):
        previous = None
        for item in ids:
            if item in self.folders:
                folder = self.folders[item]
                if previous is None:
                    sibling = {"type": "start", "id": None}
                elif previous in self.folders:
                    sibling = {"type": "group", "id": previous}
                else:
                    sibling = {"type": "tab", "id": previous}
                data = dict(folder.extra)
                data.update({
                    "pinned": True, "essential": False,
                    "splitViewGroup": False, "id": folder.id,
                    "name": folder.name, "collapsed": folder.collapsed,
                    "saveOnWindowClose": True, "parentId": parent,
                    "prevSiblingInfo": sibling, "emptyTabIds": [],
                    "userIcon": folder.icon, "isLiveFolder": False,
                    "workspaceId": folder.space,
                })
                folders.append(data)
                self._walk_json(folder.children, folder.id, tabs, folders,
                                selected)
            else:
                tabs.append(self._tab_json(self.tabs[item], selected))
            previous = item

    @staticmethod
    def _space_json(space):
        data = dict(space.extra)
        data.update({"uuid": space.uuid, "name": space.name,
                     "icon": space.icon, "containerTabId": space.container,
                     "theme": space.theme,
                     "hasCollapsedPinnedTabs": space.collapsed_pins})
        if space.temporary:
            data["qutebrowserTemporaryTabs"] = True
        return data

    @staticmethod
    def _tab_json(tab, selected):
        data = dict(tab.extra)
        data.update({
            "entries": [dict(e) for e in tab.entries],
            "index": tab.index,
            "lastAccessed": tab.last_accessed,
            "pinned": tab.pinned or tab.essential,
            "userContextId": max(tab.container, 0),
            "image": tab.image,
            "zenWorkspace": tab.space,
            "zenSyncId": tab.id,
            "zenEssential": tab.essential,
            "zenPinnedIcon": tab.pinned_icon,
            "zenIsEmpty": False,
            "zenStaticLabel": tab.static_label,
            "zenHasStaticIcon": False,
            "_zenPinnedInitialState": ({"entry": dict(tab.pin_initial),
                                        "image": None}
                                       if tab.pin_initial else None),
            "_zenIsActiveTab": tab.id in selected,
            "groupId": tab.folder,
        })
        if tab.container < 0:
            data["qutebrowserTempContainer"] = -tab.container
        if tab.route:
            data["qutebrowserRoute"] = tab.route
        return data

    @classmethod
    def from_json(cls, data):
        """A store from our file or from Zen's sidebar data (tolerant of both)."""
        return _Loader(data).store


class _Loader:

    """Builds a Store from Zen-layout data, repairing what doesn't fit."""

    _KNOWN_TOP = {"lastCollected", "spaces", "tabs", "folders", "groups",
                  "splitViewData", "activeZenSpace", "containers",
                  "qutebrowser"}
    _KNOWN_SPACE = {"uuid", "name", "icon", "containerTabId", "theme",
                    "hasCollapsedPinnedTabs", "qutebrowserTemporaryTabs"}
    _KNOWN_FOLDER = {"pinned", "essential", "splitViewGroup", "id", "name",
                     "collapsed", "saveOnWindowClose", "parentId",
                     "prevSiblingInfo", "emptyTabIds", "userIcon",
                     "isLiveFolder", "workspaceId"}
    _KNOWN_TAB = {"entries", "index", "lastAccessed", "pinned",
                  "userContextId", "image", "zenWorkspace", "zenSyncId",
                  "zenEssential", "zenPinnedIcon", "zenIsEmpty",
                  "zenStaticLabel", "zenHasStaticIcon",
                  "_zenPinnedInitialState", "_zenIsActiveTab", "groupId",
                  "qutebrowserTempContainer", "qutebrowserRoute",
                  # Firefox/Zen state that means nothing here:
                  "hidden", "attributes", "searchMode", "userTypedValue",
                  "userTypedClear", "zenDefaultUserContextId", "zenGlanceId",
                  "zenIsGlance", "zenLiveFolderItemId", "scroll", "storage",
                  "formdata", "extData", "requestedIndex", "muted",
                  "muteReason", "splitViewId", "_zenChangeLabelFlag"}

    def __init__(self, data):
        self.data = data if isinstance(data, dict) else {}
        self.store = Store()
        self.alias = {}      # skipped tab id -> the kept item before it (None: start)
        self.prev = {}       # folder id -> prevSiblingInfo
        self._load_top()
        self._load_containers()
        self._load_spaces()
        self._load_folders()
        self._load_tabs()
        self._fix_spaces_of_folders()
        self._place()
        self._pick_selected()

    def _load_top(self):
        st = self.store
        st.extra = {k: v for k, v in self.data.items()
                    if k not in self._KNOWN_TOP}
        ui = self.data.get("qutebrowser")
        if isinstance(ui, dict):
            st.ui = {k: v for k, v in ui.items() if k != "formatVersion"}

    def _load_containers(self):
        st = self.store
        raw = self.data.get("containers")
        if not isinstance(raw, dict):
            return
        for identity in raw.get("identities") or []:
            if not isinstance(identity, dict):
                continue
            cid = identity.get("userContextId")
            if not isinstance(cid, int) or isinstance(cid, bool) or cid <= 0:
                continue
            if not identity.get("public", True) or st.container(cid):
                continue
            name = (identity.get("name")
                    or BUILTIN_CONTAINER_NAMES.get(
                        str(identity.get("l10nId", "")).rstrip("2"))
                    or BUILTIN_CONTAINER_IDS.get(cid)
                    or f"Container {cid}")
            color = identity.get("color")
            st.containers.append({
                "userContextId": cid, "public": True,
                "icon": identity.get("icon") or "fingerprint",
                "color": color if color in CONTAINER_COLORS else "gray",
                "name": str(name),
            })
        ids = [i["userContextId"] for i in st.containers]
        last = raw.get("lastUserContextId")
        st.last_container_id = max([last if isinstance(last, int) else 0]
                                   + ids)

    def _load_spaces(self):
        st = self.store
        for raw in self.data.get("spaces") or []:
            if not isinstance(raw, dict):
                continue
            uuid = raw.get("uuid")
            if not isinstance(uuid, str) or not uuid:
                continue
            if any(s.uuid == uuid for s in st.spaces):
                continue
            container = raw.get("containerTabId")
            if not isinstance(container, int) or isinstance(container, bool):
                container = 0
            if container and not st.container(container):
                container = 0
            icon = raw.get("icon")
            st.spaces.append(Space(
                uuid, str(raw.get("name") or DEFAULT_SPACE_NAME),
                icon=icon if isinstance(icon, str) and icon else None,
                container=container,
                theme=raw.get("theme") if isinstance(raw.get("theme"), dict)
                else None,
                collapsed_pins=bool(raw.get("hasCollapsedPinnedTabs")),
                extra={k: v for k, v in raw.items()
                       if k not in self._KNOWN_SPACE},
                temporary=raw.get("qutebrowserTemporaryTabs") is True,
            ))
        if not st.spaces:
            st.add_space(DEFAULT_SPACE_NAME)
        uuids = {s.uuid for s in st.spaces}
        active = self.data.get("activeZenSpace")
        st.active = active if active in uuids else st.spaces[0].uuid

    def _load_folders(self):
        st = self.store
        raw = [f for f in self.data.get("folders") or []
               if isinstance(f, dict) and isinstance(f.get("id"), str)]
        # Split views are groups inside folders here, not folders: their tabs
        # go to the folder around them.
        self.split_parent = {f["id"]: f.get("parentId") for f in raw
                             if f.get("splitViewGroup")}
        for folder in raw:
            for tab_id in folder.get("emptyTabIds") or []:
                self.alias[tab_id] = None
        self.raw_folders = {}
        for folder in raw:
            if folder.get("splitViewGroup") or folder["id"] in self.raw_folders:
                continue
            self.raw_folders[folder["id"]] = folder
        for folder_id, folder in self.raw_folders.items():
            icon = folder.get("userIcon")
            st.folders[folder_id] = Folder(
                folder_id, str(folder.get("name") or "Folder"),
                parent=self.real_parent(folder.get("parentId")),
                collapsed=bool(folder.get("collapsed")),
                icon=icon if isinstance(icon, str) and icon else None,
                extra={k: v for k, v in folder.items()
                       if k not in self._KNOWN_FOLDER},
            )
            self.prev[folder_id] = folder.get("prevSiblingInfo")
        # A folder whose parents go round in a circle goes to the top.
        for folder_id, folder in st.folders.items():
            seen = {folder_id}
            parent = folder.parent
            while parent:
                if parent in seen:
                    folder.parent = None
                    break
                seen.add(parent)
                parent = st.folders[parent].parent

    def real_parent(self, group_id):
        seen = set()
        while group_id in self.split_parent and group_id not in seen:
            seen.add(group_id)
            group_id = self.split_parent[group_id]
        return group_id if group_id in self.raw_folders else None

    def _load_tabs(self):
        st = self.store
        uuids = {s.uuid for s in st.spaces}
        self.order = []
        self.selected = {}
        last_kept = {}
        for raw in self.data.get("tabs") or []:
            if not isinstance(raw, dict):
                continue
            raw_id = raw.get("zenSyncId")
            if raw.get("zenIsEmpty") or raw.get("zenIsGlance"):
                if isinstance(raw_id, str):
                    self.alias[raw_id] = None
                continue
            essential = bool(raw.get("zenEssential"))
            folder = None if essential else self.real_parent(raw.get("groupId"))
            pinned = essential or bool(raw.get("pinned")) or folder is not None
            space = raw.get("zenWorkspace") if raw.get("zenWorkspace") in uuids \
                else None
            key = ("essentials" if essential else
                   ("folder", folder) if folder else
                   ("pinned", space) if pinned else ("normal", space))
            entries, index = self._entries(raw)
            pin_initial = None
            initial = raw.get("_zenPinnedInitialState")
            if isinstance(initial, dict):
                entry = clean_entry(initial.get("entry"))
                if entry:
                    pin_initial = {"url": entry["url"], "title": entry["title"]}
            if not entries and pinned and pin_initial:
                entries, index = [dict(pin_initial)], 1
            if not entries:
                if isinstance(raw_id, str):
                    self.alias[raw_id] = last_kept.get(key)
                continue
            tab_id = raw_id if isinstance(raw_id, str) and raw_id else ""
            if not tab_id or tab_id in st.tabs or tab_id in st.folders:
                tab_id = new_tab_id()
            container = raw.get("userContextId")
            if not isinstance(container, int) or isinstance(container, bool):
                container = 0
            if container and not st.container(container):
                container = 0
            temporary = raw.get("qutebrowserTempContainer")
            if isinstance(temporary, int) and not isinstance(temporary, bool) \
                    and temporary > 0:
                container = -temporary
            route = raw.get("qutebrowserRoute")
            if not (route in ("tor", "dns")
                    or (isinstance(route, str) and route.startswith("vpn:")
                        and len(route) > 4 and "/" not in route)):
                route = None
            image = raw.get("image")
            label = raw.get("zenStaticLabel")
            icon = raw.get("zenPinnedIcon")
            accessed = raw.get("lastAccessed")
            st.tabs[tab_id] = Tab(
                tab_id, space, pinned=pinned, essential=essential,
                folder=folder, entries=entries, index=index,
                container=container,
                image=image if isinstance(image, str)
                and image.startswith("data:image/") else None,
                static_label=label if isinstance(label, str) and label else None,
                pinned_icon=icon if isinstance(icon, str) and icon else None,
                pin_initial=pin_initial if pinned else None,
                last_accessed=accessed if isinstance(accessed, int) else 0,
                route=route,
                extra={k: v for k, v in raw.items()
                       if k not in self._KNOWN_TAB},
            )
            if (isinstance(raw_id, str) and raw_id and raw_id != tab_id
                    and raw_id not in st.tabs and raw_id not in st.folders):
                self.alias[raw_id] = tab_id
            last_kept[key] = tab_id
            self.order.append(tab_id)
            if raw.get("_zenIsActiveTab"):
                self.selected.setdefault(space, tab_id)

    @staticmethod
    def _entries(raw):
        entries = raw.get("entries")
        if not isinstance(entries, list) or not entries:
            typed = raw.get("userTypedValue")
            entry = clean_entry({"url": typed}) if isinstance(typed, str) \
                else None
            return ([entry], 1) if entry else ([], 0)
        index = raw.get("index")
        if not isinstance(index, int) or isinstance(index, bool):
            index = len(entries)
        index = max(1, min(index, len(entries)))
        kept = []
        active = 0
        for number, entry in enumerate(entries, start=1):
            entry = clean_entry(entry)
            if entry:
                kept.append(entry)
            if number == index:
                active = len(kept)
        if kept and not active:
            active = 1
        return kept, active

    def _fix_spaces_of_folders(self):
        st = self.store
        uuids = {s.uuid for s in st.spaces}
        for folder_id, folder in st.folders.items():
            space = self.raw_folders[folder_id].get("workspaceId")
            folder.space = space if space in uuids else None
        for tab in st.tabs.values():
            if tab.folder and st.folders[tab.folder].space is None and tab.space:
                st.folders[tab.folder].space = tab.space

        def settle(folder_id, space):
            folder = st.folders[folder_id]
            folder.space = space
            for child_id, child in st.folders.items():
                if child.parent == folder_id:
                    settle(child_id, space)
        for folder_id, folder in st.folders.items():
            if not folder.parent:
                settle(folder_id, folder.space or st.active)
        for tab in st.tabs.values():
            if tab.folder:
                tab.space = st.folders[tab.folder].space
            elif tab.space is None:
                tab.space = st.active

    def _place(self):
        st = self.store
        places = {}
        for tab_id in self.order:
            tab = st.tabs[tab_id]
            if tab.essential:
                st.essentials.append(tab_id)
            elif tab.folder:
                places.setdefault(folder_of(tab.folder), [[], []])[0].append(tab_id)
            elif tab.pinned:
                places.setdefault(pinned_of(tab.space), [[], []])[0].append(tab_id)
            else:
                st.space(tab.space).normal.append(tab_id)
        for folder_id, folder in st.folders.items():
            where = folder_of(folder.parent) if folder.parent \
                else pinned_of(folder.space)
            places.setdefault(where, [[], []])[1].append(folder_id)
        for where, (tab_ids, folder_ids) in places.items():
            st.items(where)[:] = self._ordered(tab_ids, folder_ids)

    def _ordered(self, tab_ids, folder_ids):
        """Tabs in their order, each folder after its prevSiblingInfo item."""
        seq = list(tab_ids)
        starts = 0
        pending = list(folder_ids)
        while pending:
            progressed = False
            for folder_id in list(pending):
                info = self.prev.get(folder_id) or {}
                kind = info.get("type") if isinstance(info, dict) else None
                ref = info.get("id") if isinstance(info, dict) else None
                while ref in self.alias:
                    ref = self.alias[ref]
                if kind in ("tab", "group") and ref is not None:
                    if ref in seq:
                        seq.insert(seq.index(ref) + 1, folder_id)
                        pending.remove(folder_id)
                        progressed = True
                    continue
                seq.insert(starts, folder_id)
                starts += 1
                pending.remove(folder_id)
                progressed = True
            if not progressed:
                seq.extend(pending)
                break
        return seq

    def _pick_selected(self):
        st = self.store
        for space in st.spaces:
            tab_id = self.selected.get(space.uuid)
            if tab_id in st.tabs and (tab_id in st.essentials
                                      or st.tabs[tab_id].space == space.uuid):
                space.selected = tab_id
