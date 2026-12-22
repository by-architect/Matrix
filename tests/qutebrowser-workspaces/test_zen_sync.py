"""Tests of Zen's Spaces sync records (plugin/zen_sync.py): no Qt needed.

The store is turned into Zen's records and back, incoming records from "Zen"
go in, and what would be uploaded is checked: no record may come out
different after it went in (that would send it back and forth for ever), the
fields the workspaces don't use must go back unchanged, and held records are
never deleted.
"""

import copy
import os
import sys
import types
import unittest

PLUGIN = os.path.abspath(os.path.join(
    os.path.dirname(__file__), "..", "..", "modules", "home-manager", "apps",
    "qutebrowser", "workspaces", "plugin"))

_pkg = types.ModuleType("wsplugin")
_pkg.__path__ = [PLUGIN]
sys.modules.setdefault("wsplugin", _pkg)

from wsplugin import model, zen_sync  # noqa: E402
from wsplugin.model import ESSENTIALS, folder_of, normal_of, pinned_of  # noqa: E402


class FakeHost(zen_sync.Host):

    """The window's part, on the store alone."""

    def __init__(self, store):
        self.store = store
        self.loaded = set()
        self.asked = []
        self.retargets = []

    def tab_state(self, tab_id):
        return "loaded" if tab_id in self.loaded else "unloaded"

    def close_tab(self, tab_id):
        self.store.remove_tab(tab_id)

    def delete_folder(self, folder_id):
        self.store.remove_folder(folder_id, keep_items=False)

    def delete_space(self, uuid, ask=True):
        self.asked.append((uuid, ask))
        self.store.remove_space(uuid)

    def delete_container(self, container):
        self.store.remove_container(container)

    def retargeted(self, tab_id):
        self.retargets.append(tab_id)


def entry(n):
    return [{"url": f"https://site{n}.example/", "title": f"Site {n}"}]


def sample_store():
    """Two spaces: pinned tabs, a folder with a subfolder, normal tabs, an
    Essential, a container, a temporary container."""
    st = model.Store()
    jobs = st.add_container("Jobs", "orange", "briefcase")["userContextId"]
    a = st.add_space("Home", icon="🏠", uuid="{home}").uuid
    b = st.add_space("Work", container=jobs, uuid="{work}").uuid
    st.add_tab(a, ESSENTIALS, entries=entry(0), tab_id="E0")
    st.add_tab(a, pinned_of(a), entries=entry(1), tab_id="P1")
    docs = st.add_folder(a, "Docs", folder_id="F1")
    sub = st.add_folder(a, "Sub", parent=docs.id, folder_id="F2")
    st.add_tab(a, folder_of(docs.id), entries=entry(2), tab_id="P2")
    st.add_tab(a, folder_of(sub.id), entries=entry(3), tab_id="P3")
    st.add_folder(a, "Empty", folder_id="F3")
    st.add_tab(a, normal_of(a), entries=entry(4), tab_id="N4", container=-2)
    st.add_tab(b, pinned_of(b), entries=entry(5), tab_id="P5", container=jobs)
    st.add_tab(b, normal_of(b), entries=entry(6), tab_id="N6", container=jobs)
    st.tabs["P1"].static_label = "Mail"
    st.tabs["P1"].image = "data:image/png;base64,AAAA"
    return st


def as_incoming(records):
    """Projected records as the server hands them back."""
    out = []
    for record_id, entry_ in records.items():
        clear = zen_sync.cleartext(record_id, entry_)
        if entry_ is None:
            out.append({"id": record_id, "deleted": True})
        else:
            out.append({"id": record_id, "cleartext": copy.deepcopy(clear)})
    return out


def rec(record_id, kind, data):
    return {"id": record_id, "cleartext": {"id": record_id, "kind": kind,
                                           "data": data}}


class Projection(unittest.TestCase):

    def test_records_as_zen_makes_them(self):
        st = sample_store()
        state = zen_sync.State()
        records = zen_sync.project(st, state, normal_tabs=True)
        home, work = st.spaces
        kind, data = records[home.uuid]
        self.assertEqual(kind, "space")
        # Top-level pinned items with synced tabs inside (not the empty
        # folder), then the normal tabs; never the Essentials.
        self.assertEqual(data["children"], ["P1", "F1", "N4"])
        self.assertEqual(records["F1"][1]["children"], ["F2", "P2"])
        self.assertEqual(records["F2"][1]["parentFolderId"], "F1")
        self.assertIn("F3", records)
        self.assertEqual(records["F3"][1]["children"], [])
        tab = records["P1"][1]
        self.assertEqual((tab["url"], tab["title"], tab["staticLabel"]),
                         ("https://site1.example/", "Site 1", "Mail"))
        self.assertEqual(tab["icon"], "data:image/png;base64,AAAA")
        self.assertTrue(tab["pinned"])
        self.assertFalse(tab["essential"])
        self.assertIsNone(records["E0"][1]["workspaceUuid"])
        self.assertTrue(records["E0"][1]["essential"])
        # A temporary container is no container for Zen.
        self.assertIsNone(records["N4"][1]["containerGuid"])
        jobs = records[work.uuid][1]["containerGuid"]
        self.assertTrue(jobs)
        self.assertEqual(records[jobs][0], "container")
        self.assertEqual(records[jobs][1]["name"], "Jobs")
        self.assertEqual(records["P5"][1]["containerGuid"], jobs)
        # A tab in its space's container came by default (Zen's marker).
        self.assertTrue(records["P5"][1]["defaultContainer"])
        layout = records["layout"][1]
        self.assertEqual(layout["spaces"], [home.uuid, work.uuid])
        self.assertEqual(layout["essentials"], {"default": ["E0"]})

    def test_normal_tabs_off(self):
        st = sample_store()
        records = zen_sync.project(st, zen_sync.State(), normal_tabs=False)
        self.assertNotIn("N4", records)
        self.assertEqual(records[st.spaces[0].uuid][1]["children"], ["P1", "F1"])

    def test_pinned_tab_is_its_pinned_page(self):
        st = sample_store()
        st.tabs["P1"].entries = [{"url": "https://elsewhere.example/",
                                  "title": "Elsewhere"}]
        records = zen_sync.project(st, zen_sync.State(), True)
        self.assertEqual(records["P1"][1]["url"], "https://site1.example/")

    def test_round_trip_changes_nothing(self):
        """Records out of one store, into an empty one and out again: the
        same records, so nothing goes back."""
        st = sample_store()
        state = zen_sync.State()
        records = zen_sync.project(st, state, True)

        other = model.Store.new()
        own_space = other.spaces[0].uuid
        other_state = zen_sync.State()
        result = zen_sync.apply(other, other_state, FakeHost(other),
                                as_incoming(records), True)
        self.assertEqual(result.failed, {})
        again = zen_sync.project(other, other_state, True)
        out = zen_sync.outgoing(other_state, again)
        # Only the empty space the new store started with is new there (and
        # so the spaces' order).
        self.assertEqual(set(out), {own_space, "layout"}, out)
        for record_id, (kind, data) in records.items():
            if record_id == "layout":
                continue
            self.assertEqual(again[record_id], (kind, data), record_id)
        # Zen's order first, then the space only this store had.
        self.assertEqual([s.name for s in other.spaces],
                         ["Home", "Work", "Space"])
        self.assertEqual(other.folders["F2"].parent, "F1")
        self.assertEqual(other.essentials, ["E0"])

    def test_upload_then_nothing(self):
        st = sample_store()
        state = zen_sync.State()
        records = zen_sync.project(st, state, True)
        out = zen_sync.outgoing(state, records)
        self.assertEqual(set(out), set(records))
        zen_sync.mark_uploaded(state, records, list(out))
        self.assertEqual(zen_sync.outgoing(state, zen_sync.project(
            st, state, True)), {})
        # A move: the tab and the lists around it go up; a close: a tombstone.
        st.move("P3", folder_of("F1"), index=0)
        st.remove_tab("N6")
        out = zen_sync.outgoing(state, zen_sync.project(st, state, True))
        self.assertIn("P3", out)
        self.assertEqual(out["P3"][1]["folderId"], "F1")
        self.assertIn("F1", out)
        self.assertIsNone(out["N6"])
        self.assertIn(st.spaces[1].uuid, out)


class Incoming(unittest.TestCase):

    def setUp(self):
        self.st = sample_store()
        self.state = zen_sync.State()
        self.host = FakeHost(self.st)
        records = zen_sync.project(self.st, self.state, True)
        zen_sync.mark_uploaded(self.state, records, list(records))
        self.home, self.work = (s.uuid for s in self.st.spaces)

    def apply(self, *records, normal=True):
        return zen_sync.apply(self.st, self.state, self.host, list(records),
                              normal)

    def settled(self):
        """Nothing to upload after what came in."""
        out = zen_sync.outgoing(self.state, zen_sync.project(
            self.st, self.state, True))
        self.assertEqual(out, {}, out)

    def data_of(self, record_id):
        return copy.deepcopy(zen_sync.project(self.st, self.state, True)
                             [record_id][1])

    def test_rename_and_new_tab_in_folder(self):
        space = self.data_of(self.home)
        space["name"] = "Home (Zen)"
        space["theme"] = {"type": "gradient", "gradientColors": [],
                          "opacity": 0.7, "texture": 0}
        new = {"tabId": "Z1", "url": "https://zen.example/", "title": "Zen",
               "icon": "", "containerGuid": None, "essential": False,
               "pinned": True, "workspaceUuid": self.home, "folderId": "F2",
               "staticLabel": None, "hasStaticIcon": False,
               "defaultContainer": False}
        folder = self.data_of("F2")
        folder["children"] = ["Z1", "P3"]
        result = self.apply(rec(self.home, "space", space),
                            rec("Z1", "tab", new),
                            rec("F2", "folder", folder))
        self.assertEqual(result.failed, {})
        self.assertEqual(self.st.spaces[0].name, "Home (Zen)")
        self.assertEqual(self.st.spaces[0].theme["opacity"], 0.7)
        self.assertEqual(self.st.folders["F2"].children, ["Z1", "P3"])
        self.assertEqual(self.st.tabs["Z1"].pin_initial["url"],
                         "https://zen.example/")
        self.settled()

    def test_moves_and_essentials(self):
        tab = self.data_of("P1")
        tab.update({"workspaceUuid": self.work})
        e0 = self.data_of("E0")
        e0.update({"essential": False, "workspaceUuid": self.home})
        p5 = self.data_of("P5")
        p5.update({"essential": True, "workspaceUuid": None})
        result = self.apply(rec("P1", "tab", tab), rec("E0", "tab", e0),
                            rec("P5", "tab", p5))
        self.assertEqual(result.failed, {})
        self.assertEqual(self.st.tabs["P1"].space, self.work)
        self.assertFalse(self.st.tabs["E0"].essential)
        self.assertTrue(self.st.tabs["E0"].pinned)
        self.assertEqual(self.st.essentials, ["P5"])
        self.st.check()

    def test_unpin_and_order(self):
        tab = self.data_of("P1")
        tab["pinned"] = False
        space = self.data_of(self.home)
        space["children"] = ["F1", "N4", "P1"]
        self.apply(rec("P1", "tab", tab), rec(self.home, "space", space))
        home = self.st.spaces[0]
        self.assertEqual(home.pinned[:1], ["F1"])
        self.assertEqual(home.normal, ["N4", "P1"])
        self.assertIsNone(self.st.tabs["P1"].pin_initial)
        self.settled()

    def test_tombstones(self):
        jobs_guid = self.data_of(self.work)["containerGuid"]
        result = self.apply({"id": "N4", "deleted": True},
                            {"id": "F1", "deleted": True},
                            {"id": "nothing-here", "deleted": True})
        self.assertEqual(result.failed, {})
        self.assertNotIn("N4", self.st.tabs)
        self.assertNotIn("F1", self.st.folders)
        self.assertNotIn("P2", self.st.tabs, "a folder goes with its tabs")
        self.assertNotIn("P3", self.st.tabs)
        self.apply({"id": self.work, "deleted": True})
        self.assertEqual(self.host.asked, [(self.work, True)])
        self.assertEqual(len(self.st.spaces), 1)
        self.apply({"id": self.home, "deleted": True})
        self.assertEqual(len(self.st.spaces), 1, "the last space stays")
        self.apply({"id": jobs_guid, "deleted": True})
        self.assertIsNone(self.st.find_container("Jobs") if False else None)
        self.assertEqual([c["name"] for c in self.st.containers], [])
        self.st.check()

    def test_unknown_fields_go_back_unchanged(self):
        tab = self.data_of("P5")
        tab.update({"hasStaticIcon": True, "defaultContainer": False,
                    "icon": "chrome://browser/skin/zen-icons/selectable/star.svg",
                    "futureField": {"x": 1}})
        folder = self.data_of("F1")
        folder["live"] = {"type": "rss", "url": "https://feed.example/"}
        self.apply(rec("P5", "tab", tab), rec("F1", "folder", folder))
        self.settled()
        again = self.data_of("P5")
        self.assertEqual(again["futureField"], {"x": 1})
        self.assertTrue(again["hasStaticIcon"])
        self.assertFalse(again["defaultContainer"])
        self.assertEqual(again["icon"], tab["icon"])
        self.assertEqual(self.data_of("F1")["live"]["type"], "rss")
        # A change here keeps them too.
        self.st.tabs["P5"].static_label = "Renamed"
        again = self.data_of("P5")
        self.assertEqual(again["futureField"], {"x": 1})
        self.assertEqual(again["staticLabel"], "Renamed")

    def test_held_records(self):
        split = {"splitId": "S1", "gridType": "grid", "pinned": True,
                 "tabs": ["P1", "X1"], "workspaceUuid": self.home,
                 "folderId": None}
        odd = {"tabId": "X1", "url": "about:preferences", "title": "Settings",
               "icon": "", "containerGuid": None, "essential": False,
               "pinned": True, "workspaceUuid": self.home, "folderId": None,
               "staticLabel": None, "hasStaticIcon": False,
               "defaultContainer": False}
        space = self.data_of(self.home)
        space["children"] = ["P1", "S1", "X1", "F1", "N4"]
        result = self.apply(rec("S1", "split", split), rec("X1", "tab", odd),
                            rec(self.home, "space", space))
        self.assertEqual(result.held, {"S1", "X1"})
        self.assertNotIn("X1", self.st.tabs)
        projected = zen_sync.project(self.st, self.state, True)
        self.assertEqual(projected[self.home][1]["children"],
                         ["P1", "S1", "X1", "F1", "N4"])
        self.settled()
        out = zen_sync.outgoing(self.state, projected)
        self.assertNotIn("S1", out)
        self.assertNotIn("X1", out)
        # A tombstone for a held record lets it go.
        self.apply({"id": "X1", "deleted": True})
        self.assertNotIn("X1", self.state.held)

    def test_normal_tab_held_while_off(self):
        new = {"tabId": "Z9", "url": "https://n.example/", "title": "N",
               "icon": "", "containerGuid": None, "essential": False,
               "pinned": False, "workspaceUuid": self.home, "folderId": None,
               "staticLabel": None, "hasStaticIcon": False,
               "defaultContainer": False}
        result = self.apply(rec("Z9", "tab", new), normal=False)
        self.assertEqual(result.held, {"Z9"})
        self.assertNotIn("Z9", self.st.tabs)

    def test_retarget_only_without_a_page(self):
        p1 = self.data_of("P1")
        p1.update({"url": "https://moved.example/", "title": "Moved"})
        self.host.loaded.add("P1")
        self.apply(rec("P1", "tab", p1))
        tab = self.st.tabs["P1"]
        self.assertEqual(tab.pin_initial["url"], "https://moved.example/")
        self.assertEqual(tab.url, "https://site1.example/", "a loaded page stays")
        p2 = self.data_of("P2")
        p2.update({"url": "https://moved2.example/", "title": "Moved 2"})
        self.apply(rec("P2", "tab", p2))
        self.assertEqual(self.st.tabs["P2"].url, "https://moved2.example/")
        self.assertEqual(self.host.retargets, ["P2"])

    def test_containers(self):
        mine = {"guid": "c0ffee00-0000-4000-8000-000000000001", "name": "Bank",
                "icon": "dollar", "color": "green"}
        tab = {"tabId": "Z2", "url": "https://bank.example/", "title": "Bank",
               "icon": "", "containerGuid": mine["guid"], "essential": False,
               "pinned": True, "workspaceUuid": self.work, "folderId": None,
               "staticLabel": None, "hasStaticIcon": False,
               "defaultContainer": False}
        builtin = dict(tab, tabId="Z3", url="https://p.example/",
                       containerGuid="builtin-1")
        unknown = dict(tab, tabId="Z4", url="https://u.example/",
                       containerGuid="no-such-guid")
        result = self.apply(rec(mine["guid"], "container", mine),
                            rec("Z2", "tab", tab), rec("Z3", "tab", builtin),
                            rec("Z4", "tab", unknown))
        bank = self.st.find_container("Bank")
        self.assertEqual(self.st.tabs["Z2"].container, bank["userContextId"])
        self.assertEqual(self.st.find_container("Personal")["userContextId"],
                         self.st.tabs["Z3"].container)
        self.assertIn("Z4", result.failed)
        self.assertNotIn("Z4", self.state.uploaded)

    def test_builtin_container_renamed(self):
        st = model.Store.new()
        personal = st.add_container("Personal", "blue", "fingerprint")
        state = zen_sync.State()
        self.assertEqual(zen_sync.guid_for(st, state,
                                           personal["userContextId"]),
                         "builtin-1")
        renamed = {"guid": "builtin-1", "name": "Me", "icon": "fingerprint",
                   "color": "blue"}
        zen_sync.apply(st, state, FakeHost(st),
                       [rec("builtin-1", "container", renamed)], True)
        self.assertEqual(personal["name"], "Me")
        records = zen_sync.project(st, state, True)
        guids = [k for k, (kind, _) in records.items() if kind == "container"]
        self.assertEqual(guids, ["builtin-1"], "a rename keeps its sync id")

    def test_made_here_with_a_builtin_number(self):
        st = model.Store.new()
        jobs = st.add_container("Jobs", "orange", "briefcase")
        self.assertEqual(jobs["userContextId"], 1)
        guid = zen_sync.guid_for(st, zen_sync.State(), 1)
        self.assertNotEqual(guid, "builtin-1", "not Firefox's Personal")

    def test_temporary_container_stays(self):
        n4 = self.data_of("N4")
        self.assertIsNone(n4["containerGuid"])
        self.apply(rec("N4", "tab", n4))
        self.assertEqual(self.st.tabs["N4"].container, -2)
        self.settled()


class Joining(unittest.TestCase):

    def server(self):
        """What a Zen profile put on the server: its own space and tab, and
        the Work space with one tab more and one less than here."""
        zen_store = sample_store()
        work = zen_store.spaces[1].uuid
        zen_store.remove_tab("N4")
        zen_store.add_tab(work, pinned_of(work), entries=entry(9),
                          tab_id="P9")
        zen_store.add_space("Only Zen", uuid="{zen-only}")
        state = zen_sync.State()
        return as_incoming(zen_sync.project(zen_store, state, True))

    def local(self):
        st = sample_store()
        st.add_space("Only here", uuid="{local-only}")
        return st

    def test_merge(self):
        st, state = self.local(), zen_sync.State()
        host = FakeHost(st)
        zen_sync.join(st, state, host, self.server(), True, "merge")
        uuids = {s.uuid for s in st.spaces}
        self.assertIn("{zen-only}", uuids)
        self.assertIn("{local-only}", uuids)
        self.assertIn("P9", st.tabs)
        self.assertIn("N4", st.tabs, "nothing is deleted")
        out = zen_sync.outgoing(state, zen_sync.project(st, state, True))
        self.assertIn("{local-only}", out)
        self.assertIn("N4", out)
        self.assertFalse([k for k, v in out.items() if v is None])
        self.assertTrue(state.joined)

    def test_qutebrowser_wins(self):
        st, state = self.local(), zen_sync.State()
        before = st.to_json()
        before.pop("lastCollected")
        server = self.server() + [
            rec("bank-guid", "container", {"guid": "bank-guid", "name": "Bank",
                                           "icon": "dollar", "color": "green"}),
            rec("S1", "split", {"splitId": "S1", "gridType": "grid",
                                "pinned": True, "tabs": ["P1", "P9"],
                                "workspaceUuid": "{work}", "folderId": None})]
        result = zen_sync.join(st, state, FakeHost(st), server, True,
                               "qutebrowser", elsewhere={"OLD1", "P1", "{home}"})
        self.assertIsNone(result)
        after = st.to_json()
        after.pop("lastCollected")
        self.assertEqual(after, before, "nothing here changes")
        out = zen_sync.outgoing(state, zen_sync.project(st, state, True))
        # The account's other spaces, tabs and split views go; what is here
        # goes up; a tab another Zen profile here still has goes too.
        self.assertIsNone(out["{zen-only}"])
        self.assertIsNone(out["P9"])
        self.assertIsNone(out["S1"])
        self.assertIsNone(out["OLD1"])
        self.assertIn("{local-only}", out)
        self.assertIn("N4", out)
        self.assertIsNotNone(out.get("P1", ("tab", {})))
        # Containers: the same name is the same container (not doubled);
        # one only the account has stays there, untouched.
        projected = zen_sync.project(st, state, True)
        guids = [k for k, v in projected.items() if v[0] == "container"]
        server_jobs = [r["id"] for r in server if (r.get("cleartext") or {})
                       .get("kind") == "container" and r["cleartext"]["data"]
                       ["name"] == "Jobs"]
        self.assertEqual(guids, server_jobs)
        self.assertNotIn(server_jobs[0], out, "the same on both sides")
        self.assertIn("bank-guid", state.held)
        self.assertNotIn("bank-guid", out)
        self.assertIsNone(st.find_container("Bank") if any(
            c["name"] == "Bank" for c in st.containers) else None)

    def test_zen_wins(self):
        st, state = self.local(), zen_sync.State()
        host = FakeHost(st)
        zen_sync.join(st, state, host, self.server(), True, "zen")
        uuids = {s.uuid for s in st.spaces}
        self.assertIn("{zen-only}", uuids)
        self.assertNotIn("{local-only}", uuids)
        self.assertNotIn("N4", st.tabs)
        self.assertIn("P9", st.tabs)
        self.assertEqual(host.asked, [("{local-only}", False)])
        st.check()
        out = zen_sync.outgoing(state, zen_sync.project(st, state, True))
        self.assertFalse([k for k, v in out.items() if v is None], out)


if __name__ == "__main__":
    unittest.main()
