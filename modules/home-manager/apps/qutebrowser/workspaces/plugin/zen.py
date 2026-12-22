"""Bringing spaces, folders, pinned tabs and containers over from Zen.

Zen keeps them in <profile>/zen-sessions.jsonlz4 and the containers in
<profile>/containers.json. The first is Mozilla's lz4 file ("mozLz40\\0",
the size, one lz4 block); the block is unpacked here in plain Python, so no
lz4 package is needed. Since the workspaces file has Zen's layout, the data
goes into the store almost as it is:
  - containers are matched by name, missing ones are made;
  - a space already brought over before (the same id) is replaced, the
    others are added after the spaces there are;
  - essentials are added up to the 12 Essentials hold, the rest become
    pinned tabs of their space.
"""

import configparser
import glob
import json
import os

from . import model

MAGIC = b"mozLz40\0"

# Where Zen keeps its profiles: the usual install, and the Flatpak.
ZEN_FOLDERS = ("~/.zen", "~/.var/app/app.zen_browser.zen/.zen")


class ZenError(Exception):

    """Zen's files can't be read; the text is shown to the user."""


def lz4_block_decompress(src, size=None):
    """Unpack one raw lz4 block (the format inside mozLz4 files)."""
    dst = bytearray()
    i, n = 0, len(src)
    while i < n:
        token = src[i]
        i += 1
        literal = token >> 4
        if literal == 15:
            while True:
                b = src[i]
                i += 1
                literal += b
                if b != 255:
                    break
        dst += src[i:i + literal]
        i += literal
        if i >= n:
            break          # the last sequence holds only literals
        offset = src[i] | (src[i + 1] << 8)
        i += 2
        length = token & 15
        if length == 15:
            while True:
                b = src[i]
                i += 1
                length += b
                if b != 255:
                    break
        length += 4
        start = len(dst) - offset
        if offset == 0 or start < 0:
            raise ZenError("The lz4 data is broken.")
        if length <= offset:
            dst += dst[start:start + length]
        else:              # the copy overlaps what it writes: a repeat
            pattern = bytes(dst[start:])
            dst += (pattern * (length // offset + 1))[:length]
    if size is not None and len(dst) != size:
        raise ZenError("The lz4 data is cut short.")
    return bytes(dst)


def read_mozlz4(path):
    """The bytes inside a Mozilla .jsonlz4 / .baklz4 file."""
    try:
        with open(path, "rb") as f:
            raw = f.read()
    except OSError as e:
        raise ZenError(f"Can't read {path}: {e.strerror}") from None
    if raw[:8] != MAGIC:
        raise ZenError(f"{path} is not a Mozilla lz4 file.")
    size = int.from_bytes(raw[8:12], "little")
    try:
        return lz4_block_decompress(raw[12:], size)
    except IndexError:
        raise ZenError(f"{path} is cut short.") from None


def profiles():
    """Zen's profiles that have spaces saved, the last-used one first.

    Each is a dict: name, path, session (the zen-sessions file), mtime.
    """
    found = {}
    for base in ZEN_FOLDERS:
        base = os.path.expanduser(base)
        ini = configparser.ConfigParser(interpolation=None)
        try:
            ini.read(os.path.join(base, "profiles.ini"), encoding="utf-8")
        except configparser.Error:
            continue
        dirs = {}
        for section in ini.sections():
            if section.startswith("Profile") and ini.has_option(section, "Path"):
                path = ini.get(section, "Path")
                if ini.get(section, "IsRelative", fallback="1") == "1":
                    path = os.path.join(base, path)
                dirs[path] = ini.get(section, "Name", fallback=os.path.basename(path))
        for path in glob.glob(os.path.join(base, "*", "zen-sessions.jsonlz4")):
            folder = os.path.dirname(path)
            dirs.setdefault(folder, os.path.basename(folder))
        for folder, name in dirs.items():
            session = os.path.join(folder, "zen-sessions.jsonlz4")
            if os.path.isfile(session):
                found[os.path.realpath(folder)] = {
                    "name": name, "path": folder, "session": session,
                    "mtime": os.path.getmtime(session)}
    return sorted(found.values(), key=lambda p: p["mtime"], reverse=True)


def find_profile(text=None):
    """A Zen profile by its name or folder; without one, the last used."""
    found = profiles()
    if not found:
        raise ZenError("No Zen profile with saved spaces was found in "
                       + " or ".join(ZEN_FOLDERS) + ".")
    if not text:
        return found[0]
    text = os.path.expanduser(text.strip())
    if os.path.isdir(text) and os.path.isfile(
            os.path.join(text, "zen-sessions.jsonlz4")):
        return {"name": os.path.basename(text.rstrip("/")), "path": text,
                "session": os.path.join(text, "zen-sessions.jsonlz4"),
                "mtime": 0}
    lower = text.lower()
    for match in (lambda p: p["name"].lower() == lower,
                  lambda p: os.path.basename(p["path"]).lower() == lower,
                  lambda p: lower in os.path.basename(p["path"]).lower()):
        hits = [p for p in found if match(p)]
        if hits:
            return hits[0]
    raise ZenError(f"No Zen profile {text!r}; there are: "
                   + ", ".join(p["name"] for p in found) + ".")


def read_profile(profile):
    """(sidebar data, containers data) from a Zen profile."""
    try:
        sidebar = json.loads(read_mozlz4(profile["session"]))
    except ValueError:
        raise ZenError("Zen's session file is not valid JSON.") from None
    if not isinstance(sidebar, dict) or not sidebar.get("spaces"):
        raise ZenError("Zen's session file has no spaces in it.")
    containers = None
    try:
        with open(os.path.join(profile["path"], "containers.json"),
                  encoding="utf-8") as f:
            containers = json.load(f)
    except (OSError, ValueError):
        pass
    return sidebar, containers


def merge(store, sidebar, containers=None):
    """Merge Zen's data into the store; returns what came over, as counts."""
    src = model.Store.from_json(dict(sidebar, containers=containers or {}))
    counts = {"spaces": 0, "replaced": 0, "folders": len(src.folders),
              "tabs": len(src.tabs), "containers": 0}

    # Containers, matched by name.
    container_map = {0: 0}
    for identity in src.containers:
        same = [c for c in store.containers
                if c["name"].lower() == identity["name"].lower()]
        if same:
            container_map[identity["userContextId"]] = same[0]["userContextId"]
        else:
            color = identity["color"] if identity["color"] in \
                model.CONTAINER_COLORS else "gray"
            made = store.add_container(identity["name"], color,
                                       identity["icon"])
            container_map[identity["userContextId"]] = made["userContextId"]
            counts["containers"] += 1
    for space in src.spaces:
        space.container = container_map.get(space.container, 0)
    for tab in src.tabs.values():
        tab.container = container_map.get(tab.container, 0)

    # A fresh store holds one empty space: it gives way to Zen's.
    lone = None
    if (len(store.spaces) == 1 and not store.tabs and not store.folders
            and store.spaces[0].uuid not in {s.uuid for s in src.spaces}):
        lone = store.spaces[0].uuid

    # Spaces brought over before are emptied and filled again.
    for space in src.spaces:
        try:
            old = store.space(space.uuid)
        except model.ModelError:
            continue
        for tab_id in store.space_tabs(space.uuid):
            del store.tabs[tab_id]
        for folder_id in [f for f, folder in store.folders.items()
                          if folder.space == space.uuid]:
            del store.folders[folder_id]
        old.pinned, old.normal, old.selected = [], [], None
        counts["replaced"] += 1

    # Ids taken already (another space has the same tab) get new ones; an
    # essential brought over before is the same tab, updated where it is.
    same_essentials = {t for t in src.essentials if t in store.essentials}
    remap = {}
    for item in list(src.folders) + list(src.tabs):
        if item in same_essentials:
            continue
        if item in store.tabs or item in store.folders:
            remap[item] = model.new_tab_id()

    def r(item):
        return remap.get(item, item)

    for space in src.spaces:
        try:
            target = store.space(space.uuid)
        except model.ModelError:
            target = store.add_space(space.name, icon=space.icon,
                                     container=space.container,
                                     uuid=space.uuid)
            counts["spaces"] += 1
        target.name, target.icon = space.name, space.icon
        target.container, target.theme = space.container, space.theme
        target.collapsed_pins = space.collapsed_pins
        target.pinned = [r(i) for i in space.pinned]
        target.normal = [r(i) for i in space.normal]
        target.selected = r(space.selected) if space.selected else None
    for folder in src.folders.values():
        folder.id, folder.parent = r(folder.id), r(folder.parent) \
            if folder.parent else None
        folder.children = [r(c) for c in folder.children]
        store.folders[folder.id] = folder
    for tab_id, tab in src.tabs.items():
        tab.id = r(tab_id)
        tab.folder = r(tab.folder) if tab.folder else None
        store.tabs[tab.id] = tab
    for tab_id in src.essentials:
        tab = store.tabs[r(tab_id)]
        if tab.id in store.essentials:
            continue
        if len(store.essentials) < model.MAX_ESSENTIALS:
            store.essentials.append(tab.id)
        else:
            tab.essential, tab.pinned = False, True
            store.space(tab.space).pinned.append(tab.id)

    if lone is not None:
        store.remove_space(lone)
        store.active = src.active
    return counts
