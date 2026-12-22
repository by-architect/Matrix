# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
"""Zen's Spaces sync records, made from and put into the workspaces' store.

A port of zen-browser's src/zen/sync (ZenSpacesSyncModel.sys.mjs: what a
profile's containers, spaces, folders, tabs and their order look like as sync
records; ZenSpacesSyncApplier.sys.mjs: how a batch of incoming records goes
into a profile) onto model.Store, so a qutebrowser shares its spaces with Zen
through Mozilla's Firefox Sync like one more Zen. It keeps Zen's MPL 2.0
(plugin/NOTICE.md). Pure Python, no Qt: tests/qutebrowser-workspaces/
test_zen_sync.py.

The records (cleartext {id, kind, data}, as Zen's engine "Spaces", version 3):
  container  {guid, name, icon, color}; Firefox's own four are builtin-1..4
  space      {uuid, name, icon, theme, containerGuid, children}
  folder     {folderId, name, icon, workspaceUuid, parentFolderId, live,
              children}
  tab        {tabId, url, title, icon, containerGuid, essential, pinned,
              workspaceUuid, folderId, staticLabel, hasStaticIcon,
              defaultContainer}; a pinned tab's url and title are the page
              it was pinned on
  layout     {spaces: the spaces' order, essentials: {container guid or
              "default": the Essentials' order}}
  split      a split view: qutebrowser has none, so these are held (below)
Normal tabs are records too when "normal tabs" is on (Zen's
zen.spaces-sync.normal-tabs).

As in Zen: what changed here is found by comparing each record as it would be
now with a digest of the last one the server took (State.uploaded): another
digest is an upload, a record gone is a deletion (a tombstone). Incoming
records always win; one that comes out different after it went in is sent
back next time (Zen's self-healing). Unlike Zen, the store is updated at once,
so the comparison after an incoming batch sees the result straight away.

What is kept besides (State, in the sync folder, not in the workspaces file):
  remote      each record's last data from the server or sent to it, so the
              fields the workspaces don't use (a live folder's settings, a
              tab's own icon flag, ...) go back unchanged
  held        records received but not made into anything here: split views,
              unknown kinds, pages qutebrowser can't open (about:, extension
              pages), normal tabs while normal tabs are off. They are never
              deleted from the server, and their places in a space's or
              folder's order are kept.
  containers  a container's number here -> its sync guid
"""

import base64
import hashlib
import json
import uuid as uuidlib

from . import model

KIND_CONTAINER = "container"
KIND_SPACE = "space"
KIND_TAB = "tab"
KIND_FOLDER = "folder"
KIND_SPLIT = "split"
KIND_LAYOUT = "layout"
LAYOUT_ID = "layout"
STATE_VERSION = 1

BUILTIN_PREFIX = "builtin-"
# Firefox's own containers, made when a record names one this profile lacks
# (ZenSpacesSyncModel.ensureBuiltinContainer).
BUILTIN_CONTAINERS = {
    1: ("Personal", "fingerprint", "blue"),
    2: ("Work", "briefcase", "orange"),
    3: ("Banking", "dollar", "green"),
    4: ("Shopping", "cart", "pink"),
}
LOCAL_ICON_PREFIXES = ("data:", "chrome:", "about:", "resource:")


def canonical_json(value):
    """JSON with sorted keys, so equal data always gives the same text."""
    return json.dumps(value, sort_keys=True, separators=(",", ":"),
                      ensure_ascii=False)


def digest(kind, data):
    return base64.b64encode(hashlib.sha256(canonical_json(
        {"kind": kind, "data": data}).encode("utf-8")).digest()).decode("ascii")


def syncable_icon(icon):
    """An icon another device can show without loading anything."""
    if isinstance(icon, str) and icon.startswith(LOCAL_ICON_PREFIXES):
        return icon
    return ""


def _stash(kind, data):
    """A record's data as kept in State.remote: without a data: icon (the
    tab keeps it as its image; the rest is small)."""
    out = dict(data)
    if kind == KIND_TAB and str(out.get("icon") or "").startswith("data:"):
        out.pop("icon")
    return out


class State:

    """What the sync knows besides the store (saved as JSON)."""

    def __init__(self, data=None):
        data = data if isinstance(data, dict) else {}
        if data.get("version") != STATE_VERSION:
            data = {}
        self.joined = bool(data.get("joined"))
        self.sync_id = data.get("syncID")
        self.last_modified = float(data.get("lastModified") or 0)
        self.uploaded = dict(data.get("uploaded") or {})
        self.remote = dict(data.get("remote") or {})
        self.held = dict(data.get("held") or {})
        self.containers = {str(k): v for k, v in
                           (data.get("containers") or {}).items()}
        self.normal_tabs = data.get("normalTabs")
        self.last_sync = data.get("lastSync")

    def to_json(self):
        return {"version": STATE_VERSION, "joined": self.joined,
                "syncID": self.sync_id, "lastModified": self.last_modified,
                "uploaded": self.uploaded, "remote": self.remote,
                "held": self.held, "containers": self.containers,
                "normalTabs": self.normal_tabs, "lastSync": self.last_sync}

    def forget_server(self):
        """Everything about the server's records goes (the container guids
        stay): the next sync reads them all again."""
        self.uploaded.clear()
        self.remote.clear()
        self.held.clear()
        self.last_modified = 0.0
        self.sync_id = None

    def remote_data(self, record_id):
        entry = self.remote.get(record_id)
        return entry.get("data") if isinstance(entry, dict) and \
            isinstance(entry.get("data"), dict) else {}

    def guid_owner(self, guid):
        for cid, known in self.containers.items():
            if known == guid:
                return int(cid)
        return None


# --- containers -----------------------------------------------------------------------

def _builtin(store, cid):
    """Whether container cid is one of Firefox's own four (by its number and
    name: a container made here may have one of those numbers)."""
    preset = BUILTIN_CONTAINERS.get(cid)
    identity = store.container(cid) if preset else None
    return bool(identity and identity.get("name", "").lower()
                == preset[0].lower())


def guid_for(store, state, cid, create=True):
    """The sync guid of a container here (None: none, or a temporary one)."""
    if not isinstance(cid, int) or isinstance(cid, bool) or cid <= 0:
        return None
    if store.container(cid) is None:
        state.containers.pop(str(cid), None)
        return None
    guid = state.containers.get(str(cid))
    if guid:
        return guid
    if _builtin(store, cid):
        # Kept by number from now on (a rename must not change it).
        guid = f"{BUILTIN_PREFIX}{cid}"
        state.containers[str(cid)] = guid
        return guid
    if not create:
        return None
    guid = str(uuidlib.uuid4())
    state.containers[str(cid)] = guid
    return guid


def container_for_guid(store, state, guid):
    """The container here a guid names, or None."""
    if not isinstance(guid, str) or not guid:
        return None
    owner = state.guid_owner(guid)
    if owner is not None:
        if store.container(owner) is not None:
            return owner
        state.containers.pop(str(owner), None)
    if guid.startswith(BUILTIN_PREFIX):
        try:
            number = int(guid[len(BUILTIN_PREFIX):])
        except ValueError:
            return None
        if str(number) not in state.containers and _builtin(store, number):
            return number
    return None


def ensure_container(store, state, guid):
    """container_for_guid, making Firefox's own container when a record
    names builtin-N and this profile has none (as Zen does)."""
    found = container_for_guid(store, state, guid)
    if found is not None or not isinstance(guid, str) \
            or not guid.startswith(BUILTIN_PREFIX):
        return found
    try:
        number = int(guid[len(BUILTIN_PREFIX):])
    except ValueError:
        return None
    preset = BUILTIN_CONTAINERS.get(number)
    if preset is None:
        return None
    name, icon, color = preset
    same = [i for i in store.containers if i["name"].lower() == name.lower()]
    identity = same[0] if same else store.add_container(name, color, icon)
    state.containers[str(identity["userContextId"])] = guid
    return identity["userContextId"]


# --- projecting the store -----------------------------------------------------------------

class Projector:

    """The records the store makes now: {id: (kind, data)}."""

    def __init__(self, store, state, normal_tabs):
        self.store = store
        self.state = state
        self.normal_tabs = normal_tabs

    def syncable(self, tab):
        return bool(tab.pinned or tab.essential or self.normal_tabs)

    def _folder_has_tabs(self, folder_id):
        return any(self.syncable(self.store.tabs[t])
                   for t in self.store.folder_tabs(folder_id))

    def _sequence(self, ids):
        out = []
        for item in ids:
            if item in self.store.folders:
                if self._folder_has_tabs(item):
                    out.append(item)
            elif item in self.store.tabs and self.syncable(self.store.tabs[item]):
                out.append(item)
        return out

    def _merge_held(self, local, remote):
        """local's order, with the held ids of remote at their places."""
        if not isinstance(remote, list):
            return local
        out = list(local)
        at = -1
        for rid in remote:
            if rid in out:
                at = out.index(rid)
            elif rid in self.state.held:
                out.insert(at + 1, rid)
                at += 1
        return out

    def identity(self, tab):
        """(url, title) as Zen's #tabIdentity makes them, or None."""
        initial = tab.pin_initial if (tab.pinned or tab.essential) else None
        url = initial.get("url") if initial else None
        title = initial.get("title") if initial else None
        if not url or url == "about:blank":
            entry = tab.entries[min(max(tab.index, 1), len(tab.entries)) - 1] \
                if tab.entries else None
            if entry and entry.get("url") and entry["url"] != "about:blank":
                url = entry["url"]
                if title is None:
                    title = entry.get("title")
        if not url or url == "about:blank":
            return None
        return url, title or ""

    def tab_container(self, tab):
        """A tab keeps the container it was made in (Zen can't change it):
        a synced tab says what the server said; a new one says its own."""
        remote = self.state.remote_data(tab.id)
        if "containerGuid" in remote:
            return remote["containerGuid"]
        return guid_for(self.store, self.state, tab.container)

    def space_container(self, space):
        if space.container > 0:
            return guid_for(self.store, self.state, space.container)
        remote = self.state.remote_data(space.uuid).get("containerGuid")
        # A guid of a container that isn't here (yet) stays as it was.
        if remote and container_for_guid(self.store, self.state, remote) is None:
            return remote
        return None

    def records(self):
        st, out = self.store, {}
        for identity in st.containers:
            cid = identity["userContextId"]
            guid = guid_for(st, self.state, cid)
            if not guid:
                continue
            data = dict(self.state.remote_data(guid))
            data.update({"guid": guid, "name": identity.get("name") or "",
                         "icon": identity.get("icon") or "",
                         "color": identity.get("color") or ""})
            out[guid] = (KIND_CONTAINER, data)
        for space in st.spaces:
            data = dict(self.state.remote_data(space.uuid))
            children = self._sequence(space.pinned)
            if self.normal_tabs:
                children += [t for t in space.normal]
            data.update({
                "uuid": space.uuid, "name": space.name or "",
                "icon": space.icon or None, "theme": space.theme,
                "containerGuid": self.space_container(space),
                "children": self._merge_held(children, data.get("children")),
            })
            out[space.uuid] = (KIND_SPACE, data)
        for folder in st.folders.values():
            data = dict(self.state.remote_data(folder.id))
            data.setdefault("live", None)
            data.update({
                "folderId": folder.id, "name": folder.name or "",
                "icon": folder.icon or None,
                "workspaceUuid": folder.space or None,
                "parentFolderId": folder.parent or None,
                "children": self._merge_held(self._sequence(folder.children),
                                             data.get("children")),
            })
            out[folder.id] = (KIND_FOLDER, data)
        for tab_id in self._tab_order():
            tab = st.tabs[tab_id]
            if not self.syncable(tab):
                continue
            identity = self.identity(tab)
            if identity is None:
                continue
            remote = self.state.remote_data(tab.id)
            data = dict(remote)
            icon = syncable_icon(tab.image) or syncable_icon(remote.get("icon"))
            default = remote.get("defaultContainer")
            if default is None:
                home = [s for s in st.spaces if s.uuid == tab.space]
                default = bool(tab.container > 0 and not tab.essential and home
                               and home[0].container == tab.container)
            data.update({
                "tabId": tab.id, "url": identity[0], "title": identity[1],
                "icon": icon, "containerGuid": self.tab_container(tab),
                "essential": bool(tab.essential),
                "pinned": bool(tab.pinned or tab.essential),
                "workspaceUuid": None if tab.essential else tab.space,
                "folderId": None if tab.essential else (tab.folder or None),
                "staticLabel": tab.static_label
                if isinstance(tab.static_label, str) else None,
                "hasStaticIcon": bool(remote.get("hasStaticIcon")),
                "defaultContainer": bool(default),
            })
            out[tab.id] = (KIND_TAB, data)
        if st.spaces:
            data = dict(self.state.remote_data(LAYOUT_ID))
            groups = {}
            for tab_id in st.essentials:
                key = self.tab_container(st.tabs[tab_id]) or "default"
                groups.setdefault(key, []).append(tab_id)
            remote_groups = data.get("essentials") if isinstance(
                data.get("essentials"), dict) else {}
            for key, ids in remote_groups.items():
                merged = self._merge_held(groups.get(key, []), ids)
                if merged:
                    groups[key] = merged
            data.update({"spaces": [s.uuid for s in st.spaces],
                         "essentials": groups})
            out[LAYOUT_ID] = (KIND_LAYOUT, data)
        return out

    def _tab_order(self):
        """Tab ids in the sidebar's order (the essentials, then each space)."""
        st = self.store
        order = list(st.essentials)
        for space in st.spaces:
            order += st.pinned_order(space.uuid) + list(space.normal)
        seen = set(order)
        order += [t for t in st.tabs if t not in seen]
        return order


def project(store, state, normal_tabs):
    return Projector(store, state, normal_tabs).records()


def outgoing(state, projected, skip=()):
    """{id: (kind, data)} to upload, None for a tombstone."""
    out = {}
    for record_id, (kind, data) in projected.items():
        if record_id in skip:
            continue
        if state.uploaded.get(record_id) != digest(kind, data):
            out[record_id] = (kind, data)
    for record_id in list(state.uploaded):
        if record_id not in projected and record_id not in skip \
                and record_id not in state.held:
            out[record_id] = None
    return out


def mark_uploaded(state, projected, ids):
    """The server took these records (or tombstones)."""
    for record_id in ids:
        if record_id in projected:
            kind, data = projected[record_id]
            state.uploaded[record_id] = digest(kind, data)
            state.remote[record_id] = {"kind": kind, "data": _stash(kind, data)}
        else:
            state.uploaded.pop(record_id, None)
            state.remote.pop(record_id, None)


def cleartext(record_id, entry):
    if entry is None:
        return {"id": record_id, "deleted": True}
    kind, data = entry
    return {"id": record_id, "kind": kind, "data": data}


# --- applying incoming records -----------------------------------------------------------------

class Host:

    """What applying needs from the live window (manager.Manager does it;
    the tests use a stand-in that only changes the store)."""

    def tab_state(self, tab_id):
        """"loaded", "pending" (a tab without its page yet) or "unloaded"."""
        return "unloaded"

    def close_tab(self, tab_id):
        """Close a tab (its page too) and take it out of the store."""
        raise NotImplementedError

    def delete_folder(self, folder_id):
        """Remove a folder with its tabs."""
        raise NotImplementedError

    def delete_space(self, uuid, ask=True):
        """Remove a space: Zen deleted it elsewhere (ask: as Zen, ask first),
        or joining with Zen's spaces replaces this profile's."""
        raise NotImplementedError

    def delete_container(self, container):
        raise NotImplementedError

    def retargeted(self, tab_id):
        """A tab without its page got a new address."""


class Result:

    def __init__(self):
        self.applied = set()     # acknowledged ids (their digests are noted)
        self.failed = {}         # id -> why
        self.held = set()
        self.changed = False     # the store changed


class Applier:

    """Puts a batch of incoming records into the store (Zen's applyBatch)."""

    def __init__(self, store, state, host, normal_tabs):
        self.store = store
        self.state = state
        self.host = host
        self.normal_tabs = normal_tabs
        self.result = Result()

    def apply(self, records):
        st = self.store
        incoming = {KIND_CONTAINER: [], KIND_SPACE: [], KIND_TAB: [],
                    KIND_FOLDER: []}
        layout = None
        deleted = []
        handled = []
        for record in records:
            record_id = record.get("id")
            if not isinstance(record_id, str) or not record_id:
                continue
            if record.get("deleted"):
                if record_id != LAYOUT_ID:
                    deleted.append(record_id)
                handled.append((record_id, None))
                continue
            clear = record.get("cleartext") or {}
            kind, data = clear.get("kind"), clear.get("data")
            if not isinstance(data, dict):
                continue
            if kind == KIND_TAB and data.get("pinned") is False \
                    and not self.normal_tabs:
                self._hold(record_id, kind, data)
                continue
            if kind == KIND_TAB and not self._openable(data):
                self._hold(record_id, kind, data)
                continue
            if kind == KIND_LAYOUT:
                layout = (record_id, data)
            elif kind in incoming:
                incoming[kind].append((record_id, data))
            else:
                self._hold(record_id, kind, data)
                continue
            handled.append((record_id, (kind, data)))

        self._containers(incoming[KIND_CONTAINER])
        containers_gone, rest = [], []
        for record_id in deleted:
            if container_for_guid(st, self.state, record_id) is not None:
                containers_gone.append(record_id)
            else:
                rest.append(record_id)
        tabs_gone = [i for i in rest if i in st.tabs]
        folders_gone = [i for i in rest if i in st.folders]
        spaces_gone = [i for i in rest if any(s.uuid == i for s in st.spaces)]
        for record_id in rest:
            self.state.held.pop(record_id, None)
        for tab_id in tabs_gone:
            self._try(tab_id, self.host.close_tab, tab_id)
        for record_id, data in incoming[KIND_SPACE]:
            self._try(record_id, self._space, record_id, data)
        for record_id, data in self._parents_first(incoming[KIND_FOLDER]):
            self._try(record_id, self._folder, record_id, data)
        for record_id, data in incoming[KIND_TAB]:
            self._try(record_id, self._tab, record_id, data)
        for folder_id in folders_gone:
            if folder_id in st.folders:
                self._try(folder_id, self.host.delete_folder, folder_id)
        for uuid in spaces_gone:
            if len(st.spaces) > 1 and any(s.uuid == uuid for s in st.spaces):
                # The last space stays: the copy here brings it back there.
                self._try(uuid, self.host.delete_space, uuid)
        # Containers last: their tabs that went with them are gone by now.
        for guid in containers_gone:
            cid = container_for_guid(st, self.state, guid)
            if cid is not None:
                self._try(guid, self.host.delete_container, cid)
                self.state.containers.pop(str(cid), None)
        self._order(incoming[KIND_SPACE] + incoming[KIND_FOLDER], layout)
        for record_id, entry in handled:
            if record_id in self.result.failed:
                continue
            if entry is None:
                self.state.uploaded.pop(record_id, None)
                self.state.remote.pop(record_id, None)
            else:
                kind, data = entry
                self.state.uploaded[record_id] = digest(kind, data)
                self.state.remote[record_id] = {"kind": kind,
                                                "data": _stash(kind, data)}
                self.state.held.pop(record_id, None)
            self.result.applied.add(record_id)
        if handled or self.result.held:
            self.result.changed = True
        return self.result

    # --- helpers -------------------------------------------------------------------------

    def _hold(self, record_id, kind, data):
        self.state.held[record_id] = {"kind": kind, "data": _stash(kind, data)}
        self.result.held.add(record_id)

    @staticmethod
    def _openable(data):
        url = data.get("url")
        return not isinstance(url, str) or not url or url == "about:blank" \
            or model.loadable(url)

    def _try(self, record_id, fn, *args):
        try:
            fn(*args)
        except (model.ModelError, KeyError, ValueError, TypeError) as e:
            self.result.failed[record_id] = f"{type(e).__name__}: {e}"

    def _space_known(self, uuid):
        return any(s.uuid == uuid for s in self.store.spaces)

    def _parents_first(self, folders):
        parents = {fid: data.get("parentFolderId") for fid, data in folders}

        def depth(fid):
            seen, level, parent = {fid}, 0, parents.get(fid)
            while parent and parent in parents and parent not in seen:
                seen.add(parent)
                level += 1
                parent = parents.get(parent)
            return level
        return sorted(folders, key=lambda f: depth(f[0]))

    # --- containers -----------------------------------------------------------------------

    def _containers(self, containers):
        st, state = self.store, self.state
        for guid, data in containers:
            name = data.get("name")
            if not isinstance(name, str) or not name:
                continue
            color = data.get("color")
            color = color if color in model.CONTAINER_COLORS else "gray"
            icon = data.get("icon") or "fingerprint"
            cid = container_for_guid(st, state, guid)
            if cid is None:
                same = [i for i in st.containers
                        if i["name"].lower() == name.lower()
                        and str(i["userContextId"]) not in state.containers]
                if same:
                    cid = same[0]["userContextId"]
                else:
                    try:
                        cid = st.add_container(name, color, icon)["userContextId"]
                    except model.ModelError as e:
                        self.result.failed[guid] = str(e)
                        continue
            state.containers[str(cid)] = guid
            identity = st.container(cid)
            identity.update({"name": name, "color": color, "icon": icon})

    def _resolve(self, guid):
        """A record's container guid as a container here (0: none)."""
        if not guid:
            return 0
        found = ensure_container(self.store, self.state, guid)
        if found is None:
            raise ValueError(f"unknown container {guid}")
        return found

    # --- spaces and folders -------------------------------------------------------------------

    def _space(self, record_id, data):
        st = self.store
        uuid = data.get("uuid") or record_id
        try:
            container = self._resolve(data.get("containerGuid"))
        except ValueError:
            container = 0      # kept as the server's (Projector.space_container)
        spaces = [s for s in st.spaces if s.uuid == uuid]
        if spaces:
            space = spaces[0]
        else:
            space = st.add_space(data.get("name") or model.DEFAULT_SPACE_NAME,
                                 index=len(st.spaces), uuid=uuid)
        space.name = data.get("name") if isinstance(data.get("name"), str) \
            else space.name
        icon = data.get("icon")
        space.icon = icon if isinstance(icon, str) and icon else None
        theme = data.get("theme")
        space.theme = theme if isinstance(theme, dict) else None
        if container != space.container:
            space.container, space.temporary = container, False

    def _folder(self, folder_id, data):
        st = self.store
        space = data.get("workspaceUuid")
        if not self._space_known(space):
            space = st.active
        parent = data.get("parentFolderId")
        parent = parent if parent in st.folders else None
        name = data.get("name") or "Folder"
        icon = data.get("icon") if isinstance(data.get("icon"), str) \
            and data.get("icon") else None
        folder = st.folders.get(folder_id)
        if folder is None:
            if folder_id in st.tabs:
                raise ValueError("a tab has this id")
            folder = st.add_folder(space, name, parent=parent,
                                   collapsed=True, icon=icon,
                                   folder_id=folder_id)
            folder.name = name
            return
        folder.name = name
        folder.icon = icon
        if (folder.parent or None) != parent:
            if parent:
                st.move(folder_id, model.folder_of(parent))
            elif data.get("parentFolderId") is None and folder.parent:
                st.move(folder_id, model.pinned_of(folder.space))
        if not folder.parent and data.get("workspaceUuid") and \
                self._space_known(data["workspaceUuid"]) and \
                folder.space != data["workspaceUuid"]:
            st.move(folder_id, model.pinned_of(data["workspaceUuid"]))

    # --- tabs ---------------------------------------------------------------------------

    def _tab(self, tab_id, data):
        url = data.get("url")
        if not isinstance(url, str) or not url or url == "about:blank":
            return
        tab = self.store.tabs.get(tab_id)
        if tab is None:
            self._new_tab(tab_id, data)
        else:
            self._update_tab(tab, data)

    def _new_tab(self, tab_id, data):
        st = self.store
        if tab_id in st.folders:
            raise ValueError("a folder has this id")
        container = self._resolve(data.get("containerGuid"))
        url, title = data["url"], data.get("title") or ""
        fields = {"entries": [{"url": url, "title": title}], "index": 1,
                  "container": container, "tab_id": tab_id,
                  "static_label": data.get("staticLabel")
                  if isinstance(data.get("staticLabel"), str)
                  and data.get("staticLabel") else None}
        icon = data.get("icon")
        if isinstance(icon, str) and icon.startswith("data:image/"):
            fields["image"] = icon
        if data.get("essential"):
            tab = st.add_tab(st.active, model.ESSENTIALS,
                             pin_initial={"url": url, "title": title}, **fields)
        else:
            space = data.get("workspaceUuid")
            if not self._space_known(space):
                space = st.active
            pinned = data.get("pinned") is not False
            folder = data.get("folderId") if pinned else None
            if folder not in st.folders:
                folder = None
            where = model.folder_of(folder) if folder else (
                model.pinned_of(space) if pinned else model.normal_of(space))
            tab = st.add_tab(space, where, pin_initial={"url": url, "title": title}
                             if pinned else None, **fields)
        if tab.id != tab_id:
            raise ValueError("the id is taken")

    def _update_tab(self, tab, data):
        st = self.store
        url, title = data["url"], data.get("title") or ""
        wanted_pinned = data.get("pinned") is not False
        before = dict(tab.pin_initial) if tab.pin_initial else None
        if wanted_pinned and (not tab.pin_initial
                              or tab.pin_initial.get("url") != url
                              or (tab.pin_initial.get("title") or "") != title):
            tab.pin_initial = {"url": url, "title": title}
        changed = before is None or before.get("url") != url or \
            (before.get("title") or "") != title
        if changed and self.host.tab_state(tab.id) != "loaded":
            current = tab.entry
            moved_away = (before and current.get("url") != url
                          and current.get("url") != before.get("url"))
            if not (current.get("url") == url
                    and (current.get("title") or "") == title) and not moved_away:
                tab.entries, tab.index = [{"url": url, "title": title}], 1
                self.host.retargeted(tab.id)
        label = data.get("staticLabel")
        tab.static_label = label if isinstance(label, str) and label else None
        icon = data.get("icon")
        if isinstance(icon, str) and icon.startswith("data:image/"):
            tab.image = icon

        if data.get("essential") and not tab.essential:
            st.move(tab.id, model.ESSENTIALS)
            return
        if not data.get("essential") and tab.essential:
            space = data.get("workspaceUuid")
            if not self._space_known(space):
                space = st.active
            st.move(tab.id, model.pinned_of(space))
        if data.get("essential"):
            return
        if wanted_pinned != tab.pinned:
            if wanted_pinned:
                st.move(tab.id, model.pinned_of(tab.space))
            else:
                st.move(tab.id, model.normal_of(tab.space), index=0)
                tab.pin_initial = None
        folder = data.get("folderId") or None
        if wanted_pinned and (tab.folder or None) != folder:
            if folder in st.folders:
                st.move(tab.id, model.folder_of(folder))
            elif folder is None and tab.folder:
                st.move(tab.id, model.pinned_of(tab.space))
        space = data.get("workspaceUuid")
        if not folder and self._space_known(space) and tab.space != space:
            st.move_to_space(tab.id, space)

    # --- order --------------------------------------------------------------------------

    @staticmethod
    def _reorder(items, wanted):
        """Put the wanted ids into the order given, in the places they hold
        (Zen's #applyRelativeOrder keeps the others where they are too)."""
        seen = set()
        order = [i for i in wanted if i in items and not (i in seen or seen.add(i))]
        slots = sorted(items.index(i) for i in order)
        for slot, item in zip(slots, order):
            items[slot] = item

    def _order(self, containers_of_children, layout):
        st = self.store
        for record_id, data in containers_of_children:
            children = data.get("children")
            if not isinstance(children, list) or not children:
                continue
            if record_id in st.folders:
                lists = [st.folders[record_id].children]
            else:
                spaces = [s for s in st.spaces
                          if s.uuid == (data.get("uuid") or record_id)]
                if not spaces:
                    continue
                lists = [spaces[0].pinned, spaces[0].normal]
            for items in lists:
                self._reorder(items, children)
        if layout is None:
            return
        _, data = layout
        for ids in (data.get("essentials") or {}).values():
            if isinstance(ids, list):
                self._reorder(st.essentials, ids)
        order = data.get("spaces")
        if isinstance(order, list) and len(order) > 1:
            by_uuid = {s.uuid: s for s in st.spaces}
            ordered = [by_uuid[u] for u in order if u in by_uuid]
            ordered += [s for s in st.spaces if s not in ordered]
            if len(ordered) == len(st.spaces):
                st.spaces[:] = ordered


def apply(store, state, host, records, normal_tabs):
    return Applier(store, state, host, normal_tabs).apply(records)


# --- joining: the first sync of this profile -----------------------------------------------------

JOIN_MODES = ("qutebrowser", "merge", "zen")
# The digest noted for a record the server may not have but another Zen
# profile here does: it is deleted there with the first upload.
ELSEWHERE = "elsewhere"


def map_container(store, state, guid, data):
    """The container here a server container record stands for: by its
    sync id, Firefox's own four, or its name. Nothing is made or changed."""
    found = container_for_guid(store, state, guid)
    if found is not None:
        return found
    name = str(data.get("name") or "").lower()
    same = [i for i in store.containers if name and i["name"].lower() == name
            and str(i["userContextId"]) not in state.containers]
    if not same:
        return None
    state.containers[str(same[0]["userContextId"])] = guid
    return same[0]["userContextId"]


def join(store, state, host, records, normal_tabs, mode, elsewhere=()):
    """The first sync: how what is here and what is on the server meet.

    qutebrowser  these spaces and tabs replace the account's: nothing here
                 changes; the server's records are only noted, so the upload
                 after it sends every record here and deletes the server's
                 other spaces, folders, tabs and split views. Containers
                 are matched by name, never made here; the server's others
                 stay there untouched. elsewhere: the ids another Zen
                 profile on this computer has (its spaces, folders, tabs);
                 the ones not here are deleted too, so that Zen, signed in
                 again, doesn't send them back.
    merge        Zen's way: the server's records go in (they win where both
                 have an item); what only this profile has is uploaded;
                 nothing is deleted anywhere.
    zen          the account's spaces replace these: its records go in, and
                 the spaces, folders and tabs only here are deleted
                 (containers stay).
    Returns the Result of the records that went in (merge, zen) or None.
    """
    if mode not in JOIN_MODES:
        raise model.ModelError("Join with qutebrowser, merge or zen.")
    live = [r for r in records if not r.get("deleted")]
    if mode == "zen" and not any(
            (r.get("cleartext") or {}).get("kind") == KIND_SPACE for r in live):
        raise model.ModelError("The account has no spaces to take.")
    if mode == "qutebrowser":
        for record in live:
            clear = record.get("cleartext") or {}
            kind, data = clear.get("kind"), clear.get("data")
            record_id = record["id"]
            if not isinstance(data, dict):
                continue
            keep = kind not in (KIND_CONTAINER, KIND_SPACE, KIND_FOLDER,
                                KIND_TAB, KIND_LAYOUT, KIND_SPLIT)
            if kind == KIND_CONTAINER and map_container(
                    store, state, record_id, data) is None:
                keep = True   # deleting one would close its tabs everywhere
            if kind == KIND_TAB and data.get("pinned") is False \
                    and not normal_tabs:
                keep = True   # normal tabs aren't synced here
            if keep:
                state.held[record_id] = {"kind": kind,
                                         "data": _stash(kind, data)}
            else:
                state.uploaded[record_id] = digest(kind, data)
                state.remote[record_id] = {"kind": kind,
                                           "data": _stash(kind, data)}
        here = set(store.tabs) | set(store.folders) | {s.uuid for s in store.spaces}
        for record_id in elsewhere:
            if isinstance(record_id, str) and record_id \
                    and record_id not in here and record_id not in state.uploaded \
                    and record_id not in state.held:
                state.uploaded[record_id] = ELSEWHERE
        state.joined = True
        return None
    result = apply(store, state, host, records, normal_tabs)
    if mode == "zen":
        remote_ids = {r["id"] for r in live}
        for tab_id in list(store.tabs):
            tab = store.tabs.get(tab_id)
            if tab is None or tab_id in remote_ids:
                continue
            if tab.pinned or tab.essential or normal_tabs:
                host.close_tab(tab_id)
        for folder_id in list(store.folders):
            if folder_id in store.folders and folder_id not in remote_ids:
                host.delete_folder(folder_id)
        for space in list(store.spaces):
            if space.uuid not in remote_ids and len(store.spaces) > 1:
                host.delete_space(space.uuid, ask=False)
    state.joined = True
    return result
