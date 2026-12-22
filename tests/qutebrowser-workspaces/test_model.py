"""Tests for the workspaces data model (plugin/model.py): no Qt needed.

Run: python3 -m unittest discover -s tests/qutebrowser-workspaces -p 'test_*.py'
"""

import json
import os
import sys
import unittest

PLUGIN = os.path.join(os.path.dirname(__file__), "..", "..", "modules",
                      "home-manager", "apps", "qutebrowser", "workspaces",
                      "plugin")
sys.path.insert(0, os.path.abspath(PLUGIN))

import model  # noqa: E402
from model import (ESSENTIALS, ModelError, Store, folder_of,  # noqa: E402
                   normal_of, pinned_of)


def url(n):
    return f"https://example.org/{n}"


def tab_in(store, space, n, where=None, **kw):
    return store.add_tab(space, where, entries=[{"url": url(n), "title": f"t{n}"}],
                         **kw)


def shape(store, uuid):
    """The pinned tree of a space as nested lists of names/titles."""
    def walk(ids):
        out = []
        for item in ids:
            if item in store.folders:
                folder = store.folders[item]
                out.append({folder.name: walk(folder.children)})
            else:
                out.append(store.tabs[item].title)
        return out
    return walk(store.space(uuid).pinned)


class TreeTests(unittest.TestCase):

    def setUp(self):
        self.st = Store.new()
        self.a = self.st.active
        self.b = self.st.add_space("Work").uuid

    def test_step_goes_through_pinned_and_folders(self):
        st = self.st
        p1 = tab_in(st, self.a, 1)
        st.pin(p1.id)
        folder = st.add_folder(self.a, "F")
        f1 = tab_in(st, self.a, 2)
        st.pin(f1.id, folder.id)
        n1 = tab_in(st, self.a, 3)
        n2 = tab_in(st, self.a, 4)
        # n2 goes up: above n1, then into the pinned tabs at their end
        # (below the folder), into the open folder at its end, above f1, out
        # of the folder above it, above p1, and stops at the top.
        self.assertTrue(st.step(n2.id, up=True))
        self.assertEqual(st.space(self.a).normal, [n2.id, n1.id])
        self.assertTrue(st.step(n2.id, up=True))
        self.assertEqual(shape(st, self.a), ["t1", {"F": ["t2"]}, "t4"])
        self.assertEqual(n2.pin_initial["url"], url(4))
        st.step(n2.id, up=True)
        self.assertEqual(shape(st, self.a), ["t1", {"F": ["t2", "t4"]}])
        st.step(n2.id, up=True)
        self.assertEqual(shape(st, self.a), ["t1", {"F": ["t4", "t2"]}])
        st.step(n2.id, up=True)
        self.assertEqual(shape(st, self.a), ["t1", "t4", {"F": ["t2"]}])
        st.step(n2.id, up=True)
        self.assertEqual(shape(st, self.a), ["t4", "t1", {"F": ["t2"]}])
        self.assertFalse(st.step(n2.id, up=True))
        # A closed folder is stepped over; the last pinned row goes down
        # into the normal tabs, at their top.
        folder.collapsed = True
        st.step(n2.id, up=False)
        st.step(n2.id, up=False)
        self.assertEqual(shape(st, self.a), ["t1", {"F": ["t2"]}, "t4"])
        st.step(n2.id, up=False)
        self.assertFalse(n2.pinned)
        self.assertEqual(st.space(self.a).normal, [n2.id, n1.id])
        st.step(n2.id, up=False)
        self.assertFalse(st.step(n2.id, up=False))
        self.assertEqual(st.space(self.a).normal, [n1.id, n2.id])
        st.check()

    def test_new_store_has_one_space(self):
        st = Store.new()
        self.assertEqual([s.name for s in st.spaces], ["Space"])
        self.assertEqual(st.active, st.spaces[0].uuid)
        st.check()

    def test_add_and_pin(self):
        t1 = tab_in(self.st, self.a, 1)
        t2 = tab_in(self.st, self.a, 2)
        self.assertEqual(self.st.space(self.a).normal, [t1.id, t2.id])
        self.st.pin(t2.id)
        self.assertTrue(t2.pinned)
        self.assertEqual(t2.pin_initial, {"url": url(2), "title": "t2"})
        self.assertEqual(self.st.space(self.a).pinned, [t2.id])
        self.st.unpin(t2.id)
        self.assertFalse(t2.pinned)
        self.assertIsNone(t2.pin_initial)
        self.assertEqual(self.st.space(self.a).normal, [t2.id, t1.id])
        self.st.check()

    def test_folders_nest_and_move(self):
        docs = self.st.ensure_folder_path(self.a, "Projects/Docs")
        projects = self.st.folders[docs.parent]
        t1 = tab_in(self.st, self.a, 1)
        self.st.pin(t1.id, docs.id)
        t2 = tab_in(self.st, self.a, 2, where=pinned_of(self.a))
        self.assertEqual(shape(self.st, self.a),
                         [{"Projects": [{"Docs": ["t1"]}]}, "t2"])
        self.assertEqual(self.st.folder_path(docs.id), "Projects/Docs")
        self.assertIs(self.st.folder_by_path(self.a, "projects/docs"), docs)
        # Move the tab before the folder at the top.
        self.st.move(t2.id, pinned_of(self.a), before=projects.id)
        self.assertEqual(shape(self.st, self.a),
                         ["t2", {"Projects": [{"Docs": ["t1"]}]}])
        # A folder moved to another space takes its tabs along.
        self.st.move_to_space(projects.id, self.b)
        self.assertEqual(t1.space, self.b)
        self.assertEqual(docs.space, self.b)
        self.assertEqual(shape(self.st, self.b), [{"Projects": [{"Docs": ["t1"]}]}])
        self.st.check()

    def test_folder_rules(self):
        f = self.st.add_folder(self.a, "F")
        with self.assertRaises(ModelError):
            self.st.move(f.id, normal_of(self.a))
        with self.assertRaises(ModelError):
            self.st.move(f.id, ESSENTIALS)
        sub = self.st.add_folder(self.a, "S", parent=f.id)
        with self.assertRaises(ModelError):
            self.st.move(f.id, folder_of(sub.id))
        # 5 levels below the top one at most.
        parent = sub
        for n in range(model.MAX_SUBFOLDERS - 1):
            parent = self.st.add_folder(self.a, f"L{n}", parent=parent.id)
        self.assertEqual(self.st.level(parent.id), model.MAX_SUBFOLDERS)
        with self.assertRaises(ModelError):
            self.st.add_folder(self.a, "too deep", parent=parent.id)
        other = self.st.add_folder(self.a, "Other")
        self.st.add_folder(self.a, "Child", parent=other.id)
        with self.assertRaises(ModelError):  # Other has a level under it
            self.st.move(other.id, folder_of(parent.id))
        self.st.check()

    def test_essentials(self):
        tabs = [tab_in(self.st, self.a, n) for n in range(model.MAX_ESSENTIALS + 1)]
        for tab in tabs[:-1]:
            self.st.set_essential(tab.id, True)
        with self.assertRaises(ModelError):
            self.st.set_essential(tabs[-1].id, True)
        self.assertEqual(self.st.visible_rows(self.b)[:3],
                         [t.id for t in tabs[:3]])
        self.st.set_active(self.b)
        self.st.set_essential(tabs[0].id, False)
        self.assertEqual(tabs[0].space, self.b)   # to the space shown
        self.assertEqual(self.st.space(self.b).normal, [tabs[0].id])
        self.st.check()

    def test_visible_rows_hide_closed_folders(self):
        f = self.st.add_folder(self.a, "F", collapsed=True)
        inside = tab_in(self.st, self.a, 1, where=folder_of(f.id))
        loose = tab_in(self.st, self.a, 2, where=pinned_of(self.a))
        normal = tab_in(self.st, self.a, 3)
        self.assertEqual(self.st.visible_rows(self.a), [loose.id, normal.id])
        self.assertEqual(self.st.visible_rows(self.a, keep=inside.id),
                         [inside.id, loose.id, normal.id])
        self.st.space(self.a).collapsed_pins = True
        self.assertEqual(self.st.visible_rows(self.a), [normal.id])

    def test_remove_folder(self):
        f = self.st.add_folder(self.a, "F")
        sub = self.st.add_folder(self.a, "S", parent=f.id)
        t1 = tab_in(self.st, self.a, 1, where=folder_of(f.id))
        t2 = tab_in(self.st, self.a, 2, where=folder_of(sub.id))
        before = tab_in(self.st, self.a, 0, where=pinned_of(self.a), index=0)
        self.assertEqual(self.st.remove_folder(f.id, keep_items=True), [])
        self.assertEqual(shape(self.st, self.a), ["t0", {"S": ["t2"]}, "t1"])
        self.assertEqual(self.st.remove_folder(sub.id, keep_items=False), [t2.id])
        self.assertNotIn(t2.id, self.st.tabs)
        self.assertEqual(shape(self.st, self.a), ["t0", "t1"])
        self.assertTrue(before.pinned and t1.pinned and t1.folder is None)
        self.st.check()

    def test_remove_space(self):
        t = tab_in(self.st, self.b, 1)
        e = tab_in(self.st, self.b, 2)
        self.st.set_essential(e.id, True)
        self.st.set_active(self.b)
        self.assertEqual(self.st.remove_space(self.b), [t.id])
        self.assertEqual(self.st.active, self.a)
        self.assertEqual(e.space, self.a)
        with self.assertRaises(ModelError):
            self.st.remove_space(self.a)
        self.st.check()

    def test_find_space(self):
        self.assertEqual(self.st.find_space("work").uuid, self.b)
        self.assertEqual(self.st.find_space("2").uuid, self.b)
        self.assertEqual(self.st.find_space("W").uuid, self.b)
        self.assertIsNone(self.st.find_space("nope"))

    def test_containers(self):
        work = self.st.add_container("Work", "orange", "briefcase")
        self.assertEqual(work["userContextId"], 1)
        with self.assertRaises(ModelError):
            self.st.add_container("work")
        self.assertIs(self.st.find_container("WORK"), work)
        self.assertIsNone(self.st.find_container("none"))
        self.st.space(self.b).container = 1
        t = tab_in(self.st, self.b, 1, container=1)
        self.assertEqual(self.st.remove_container(1), [t.id])
        self.assertEqual((t.container, self.st.space(self.b).container), (0, 0))
        self.assertEqual(self.st.add_container("Again")["userContextId"], 2)


class TemporaryTests(unittest.TestCase):

    def setUp(self):
        self.st = Store.new()
        self.a = self.st.active

    def test_names_and_lookup(self):
        tab_in(self.st, self.a, 1, container=-1)
        tab_in(self.st, self.a, 2, container=-3)
        self.assertEqual(self.st.temporary_in_use(), {1, 3})
        self.assertEqual(self.st.container_name(-3), "Temporary 3")
        self.assertTrue(self.st.container(-3)["temporary"])
        self.assertEqual(self.st.container(-1)["color"], "white")
        for word in ("temp", "TMP", "temporary", "new temporary"):
            self.assertEqual(self.st.find_container(word)["userContextId"],
                             model.NEW_TEMPORARY)
        self.assertEqual(self.st.find_container("tmp3")["userContextId"], -3)
        self.assertEqual(self.st.find_container("Temporary 1")["userContextId"], -1)
        with self.assertRaises(ModelError):
            self.st.find_container("temp2")      # no tab is in it
        with self.assertRaises(ModelError):
            self.st.remove_container(-1)

    def test_round_trip(self):
        t = tab_in(self.st, self.a, 1, container=-2)
        other = self.st.add_space("Each new tab")
        other.temporary = True
        data = json.loads(json.dumps(self.st.to_json()))
        raw = [x for x in data["tabs"] if x["zenSyncId"] == t.id][0]
        self.assertEqual((raw["userContextId"], raw["qutebrowserTempContainer"]),
                         (0, 2))   # Zen reads it as no container
        spaces = {x["name"]: x for x in data["spaces"]}
        self.assertTrue(spaces["Each new tab"]["qutebrowserTemporaryTabs"])
        self.assertNotIn("qutebrowserTemporaryTabs", spaces["Space"])
        back = Store.from_json(data)
        back.check()
        self.assertEqual(back.tabs[t.id].container, -2)
        self.assertTrue(back.space(other.uuid).temporary)
        self.assertFalse(back.space(self.a).temporary)
        self.assertNotIn("qutebrowserTempContainer", back.tabs[t.id].extra)


class FileTests(unittest.TestCase):

    def build(self):
        st = Store.new("Home")
        a = st.active
        b = st.add_space("Work", icon="💼").uuid
        st.add_container("Job", "red")
        st.space(b).container = 1
        f = st.add_folder(a, "Reading")
        sub = st.add_folder(a, "Later", parent=f.id, collapsed=True)
        tab_in(st, a, 1, where=folder_of(f.id))
        t2 = tab_in(st, a, 2, where=folder_of(f.id), index=0)
        tab_in(st, a, 3, where=folder_of(sub.id))
        st.move(sub.id, folder_of(f.id), after=t2.id)   # between t2 and t1
        tab_in(st, a, 4, where=pinned_of(a), index=0)
        tab_in(st, a, 5)
        e = tab_in(st, b, 6, container=1)
        st.set_essential(e.id, True)
        w = tab_in(st, b, 7, container=1)
        w.static_label = "Mail"
        w.entries.append({"url": url(8), "title": "t8", "zoom": 1.25,
                          "scroll": "0,300"})
        w.index = 2
        st.space(b).selected = w.id
        st.ui = {"sidebarWidth": 300}
        st.extra = {"somethingNew": [1, 2]}
        return st

    def test_round_trip(self):
        st = self.build()
        st.check()
        data = json.loads(json.dumps(st.to_json()))
        back = Store.from_json(data)
        back.check()
        a, b = st.spaces[0].uuid, st.spaces[1].uuid
        self.assertEqual([s.name for s in back.spaces], ["Home", "Work"])
        self.assertEqual(back.space(b).icon, "💼")
        self.assertEqual(back.space(b).container, 1)
        self.assertEqual(shape(back, a), shape(st, a))
        self.assertEqual(shape(back, a),
                         ["t4", {"Reading": ["t2", {"Later": ["t3"]}, "t1"]}])
        self.assertTrue(back.folders[st.folder_by_path(a, "Reading/Later").id]
                        .collapsed)
        self.assertEqual(back.essentials, st.essentials)
        self.assertEqual(back.space(a).normal, st.space(a).normal)
        mail = back.tabs[st.space(b).selected]
        self.assertEqual((mail.title, mail.index, mail.url), ("Mail", 2, url(8)))
        self.assertEqual(mail.entries[1]["zoom"], 1.25)
        self.assertEqual(back.space(b).selected, mail.id)
        self.assertEqual(back.container(1)["name"], "Job")
        self.assertEqual(back.ui, {"sidebarWidth": 300})
        self.assertEqual(back.extra, {"somethingNew": [1, 2]})
        # Zen's keys are there.
        self.assertEqual(set(data) >= {"spaces", "tabs", "folders", "groups",
                                       "splitViewData", "lastCollected"}, True)
        first = data["tabs"][0]
        for key in ("zenSyncId", "zenWorkspace", "zenEssential", "entries",
                    "index", "pinned", "groupId", "userContextId"):
            self.assertIn(key, first)
        self.assertEqual(len(data["groups"]), len(data["folders"]))

    def test_from_garbage(self):
        for junk in (None, [], "x", {"spaces": "x", "tabs": [1, None, {}]}):
            st = Store.from_json(junk)
            st.check()
            self.assertEqual(len(st.spaces), 1)

    def test_zen_layout(self):
        """Data shaped like a real Zen session file."""
        s1, s2 = "{11111111-1111-1111-1111-111111111111}", "{2222}"
        data = {
            "spaces": [{"uuid": s1, "name": "Main", "icon": "🏠",
                        "containerTabId": 0, "theme": {"type": "gradient"}},
                       {"uuid": s2, "name": "Side", "containerTabId": 3}],
            "folders": [
                {"id": "F1", "name": "Top", "parentId": None,
                 "prevSiblingInfo": {"type": "tab", "id": "P1"},
                 "emptyTabIds": ["E1"], "collapsed": False, "workspaceId": s1},
                {"id": "F2", "name": "Sub", "parentId": "F1",
                 "prevSiblingInfo": {"type": "tab", "id": "E1"},
                 "emptyTabIds": ["E2"], "workspaceId": None},
                {"id": "SV", "splitViewGroup": True, "parentId": "F1"},
                {"id": "F3", "name": "Loop", "parentId": "F3",
                 "workspaceId": s2},
            ],
            "tabs": [
                {"zenSyncId": "ES", "zenEssential": True, "pinned": True,
                 "zenWorkspace": s1, "entries": [{"url": url("e")}],
                 "index": 1, "userContextId": 3},
                {"zenSyncId": "P1", "pinned": True, "zenWorkspace": s1,
                 "entries": [{"url": url("p1"), "title": "Pin"}], "index": 1,
                 "_zenPinnedInitialState": {"entry": {"url": url("p0"),
                                                      "title": "Was"}}},
                {"zenSyncId": "E1", "zenIsEmpty": True, "groupId": "F1",
                 "zenWorkspace": s1, "entries": [{"url": "about:blank"}]},
                {"zenSyncId": "IN", "pinned": True, "groupId": "F1",
                 "zenWorkspace": s1,
                 "entries": [{"url": "about:newtab"}, {"url": url("in")},
                             {"url": "about:home"}], "index": 3},
                {"zenSyncId": "E2", "zenIsEmpty": True, "groupId": "F2"},
                {"zenSyncId": "SUB", "pinned": True, "groupId": "F2",
                 "entries": [{"url": url("sub")}], "index": 1,
                 "zenStaticLabel": "Renamed"},
                {"zenSyncId": "SPL", "pinned": True, "groupId": "SV",
                 "zenWorkspace": s1, "entries": [{"url": url("split")}]},
                {"zenSyncId": "N1", "zenWorkspace": s2,
                 "entries": [{"url": url("n1")}], "_zenIsActiveTab": True,
                 "userContextId": 99},
                {"zenSyncId": "BLANK", "zenWorkspace": s2,
                 "entries": [{"url": "about:newtab"}]},
                {"zenSyncId": "LOST", "zenWorkspace": "{gone}",
                 "entries": [{"url": url("lost")}]},
            ],
            "containers": {"identities": [
                {"userContextId": 3, "l10nId": "user-context-work",
                 "color": "orange", "public": True},
                {"userContextId": 4, "name": "hidden", "public": False}]},
        }
        st = Store.from_json(data)
        st.check()
        self.assertEqual(st.essentials, ["ES"])
        self.assertEqual(st.container(3)["name"], "Work")
        self.assertIsNone(st.container(4))
        self.assertEqual(st.space(s2).container, 3)
        # P1, then F1 (after P1); in F1 the subfolder is first (after the
        # empty tab), then IN, then the split view's tab.
        self.assertEqual(shape(st, s1),
                         ["Pin", {"Top": [{"Sub": ["Renamed"]}, url("in"), url("split")]}])
        self.assertEqual(st.tabs["IN"].index, 1)   # about:home dropped
        self.assertEqual(st.tabs["P1"].pin_initial,
                         {"url": url("p0"), "title": "Was"})
        self.assertTrue(st.tabs["P1"].changed_from_pin())
        self.assertNotIn("BLANK", st.tabs)
        self.assertEqual(st.tabs["LOST"].space, st.active)
        self.assertEqual(st.tabs["N1"].container, 0)   # unknown container
        self.assertEqual(st.space(s2).selected, "N1")
        loop = [f for f in st.folders.values() if f.name == "Loop"][0]
        self.assertIsNone(loop.parent)
        self.assertEqual(loop.space, s2)


class HistoryTests(unittest.TestCase):

    def test_qb_round_trip(self):
        qb = {"history": [
            {"url": url(1), "title": "one", "last_visited": "2026-01-01T00:00:00",
             "pinned": False},
            {"url": url(2), "title": "two", "active": True, "zoom": 1.5,
             "scroll-pos": {"x": 0, "y": 420}, "original-url": url("2o")},
        ]}
        entries, index = model.entries_from_qb(qb)
        self.assertEqual(index, 2)
        self.assertEqual(entries[1]["scroll"], "0,420")
        back = model.qb_from_entries(entries, index, pinned=True)
        self.assertEqual(back["history"][1]["scroll-pos"], {"x": 0, "y": 420})
        self.assertEqual(back["history"][1]["original-url"], url("2o"))
        self.assertTrue(back["history"][1]["active"])
        self.assertTrue(back["history"][0]["pinned"])
        self.assertNotIn("active", back["history"][0])

    def test_ascii_url(self):
        self.assertEqual(model.ascii_url("https://a.org/x"), "https://a.org/x")
        self.assertEqual(model.ascii_url("https://ü.org/ç?q=ş"),
                         "https://xn--tda.org/%C3%A7?q=%C5%9F")

    def test_clean_entry(self):
        self.assertIsNone(model.clean_entry({"url": "about:newtab"}))
        self.assertEqual(
            model.clean_entry({"url": "about:reader?url=https%3A%2F%2Fx.org%2Fa"})["url"],
            "https://x.org/a")
        self.assertEqual(model.clean_entry({"url": url(1)})["title"], url(1))



class RekeyTests(unittest.TestCase):

    def test_rekey_keeps_the_place(self):
        st = Store.new()
        space = st.active
        a = tab_in(st, space, 1, pinned_of(space))
        b = tab_in(st, space, 2, pinned_of(space))
        st.space(space).selected = a.id
        st.rekey_tab(a.id, "new-id")
        self.assertEqual(st.space(space).pinned, ["new-id", b.id])
        self.assertEqual(st.tabs["new-id"].id, "new-id")
        self.assertEqual(st.space(space).selected, "new-id")
        with self.assertRaises(ModelError):
            st.rekey_tab(b.id, "new-id")
        st.check()

if __name__ == "__main__":
    unittest.main()
