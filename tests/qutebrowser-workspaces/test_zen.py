"""Tests for bringing data over from Zen (plugin/zen.py): no Qt needed."""

import json
import os
import sys
import tempfile
import types
import unittest

PLUGIN = os.path.abspath(os.path.join(
    os.path.dirname(__file__), "..", "..", "modules", "home-manager", "apps",
    "qutebrowser", "workspaces", "plugin"))

# The package's __init__ needs qutebrowser; model and zen don't.
_pkg = types.ModuleType("wsplugin")
_pkg.__path__ = [PLUGIN]
sys.modules.setdefault("wsplugin", _pkg)

from wsplugin import model, zen  # noqa: E402


def mozlz4(data):
    """A mozLz4 file holding data as one literal-only lz4 sequence."""
    out = bytearray(zen.MAGIC + len(data).to_bytes(4, "little"))
    if len(data) < 15:
        out.append(len(data) << 4)
    else:
        out.append(0xF0)
        rest = len(data) - 15
        while rest >= 255:
            out.append(255)
            rest -= 255
        out.append(rest)
    return bytes(out + data)


def zen_data(space_uuid="{z1}", name="Zen Space"):
    return {
        "spaces": [{"uuid": space_uuid, "name": name, "icon": "🧪",
                    "containerTabId": 7}],
        "folders": [{"id": "ZF", "name": "Docs", "parentId": None,
                     "prevSiblingInfo": {"type": "start"},
                     "workspaceId": space_uuid}],
        "tabs": [
            {"zenSyncId": "ZE", "zenEssential": True, "pinned": True,
             "zenWorkspace": space_uuid,
             "entries": [{"url": "https://e.example/"}], "index": 1},
            {"zenSyncId": "ZP", "pinned": True, "groupId": "ZF",
             "zenWorkspace": space_uuid, "userContextId": 7,
             "entries": [{"url": "https://p.example/"}], "index": 1},
            {"zenSyncId": "ZN", "zenWorkspace": space_uuid,
             "entries": [{"url": "https://n.example/"}], "index": 1},
        ],
    }


CONTAINERS = {"identities": [
    {"userContextId": 1, "icon": "fingerprint", "color": "blue",
     "public": True},
    {"userContextId": 7, "name": "Jobs", "icon": "briefcase",
     "color": "cyan", "public": True},
    {"userContextId": 5, "name": "internal", "public": False}]}


class Lz4Tests(unittest.TestCase):

    def test_literals(self):
        for size in (0, 3, 14, 15, 16, 269, 270, 271, 5000):
            data = bytes(range(256)) * (size // 256 + 1)
            data = data[:size]
            raw = mozlz4(data)
            self.assertEqual(zen.lz4_block_decompress(raw[12:], size), data)

    def test_overlapping_match(self):
        # "abc", then copy 9 bytes from 3 back (overlapping), then "!".
        block = bytes([0x35]) + b"abc" + bytes([3, 0]) + bytes([0x10]) + b"!"
        self.assertEqual(zen.lz4_block_decompress(block, 13), b"abcabcabcabc!")

    def test_long_match(self):
        # One literal, then a 4+15+255+10 byte run of it.
        block = bytes([0x1F]) + b"x" + bytes([1, 0, 255, 10]) + bytes([0x10]) + b"y"
        out = zen.lz4_block_decompress(block)
        self.assertEqual(out, b"x" * (1 + 4 + 15 + 255 + 10) + b"y")

    def test_broken(self):
        with self.assertRaises(zen.ZenError):
            zen.lz4_block_decompress(bytes([0x10]) + b"a" + bytes([5, 0]), None)
        with tempfile.NamedTemporaryFile(suffix=".jsonlz4") as f:
            f.write(b"notmozlz4")
            f.flush()
            with self.assertRaises(zen.ZenError):
                zen.read_mozlz4(f.name)


class MergeTests(unittest.TestCase):

    def test_into_fresh_store(self):
        st = model.Store.new()
        counts = zen.merge(st, zen_data(), CONTAINERS)
        st.check()
        self.assertEqual([s.name for s in st.spaces], ["Zen Space"])  # lone one gone
        self.assertEqual(st.active, "{z1}")
        self.assertEqual(counts["containers"], 2)   # Personal (by number) and Jobs
        jobs = st.find_container("Jobs")
        self.assertEqual(st.space("{z1}").container, jobs["userContextId"])
        self.assertEqual(st.tabs["ZP"].container, jobs["userContextId"])
        self.assertEqual(st.essentials, ["ZE"])
        self.assertEqual(st.folder_path(st.tabs["ZP"].folder), "Docs")

    def test_merge_keeps_existing_and_replaces_on_import_again(self):
        st = model.Store.new("Mine")
        mine = st.add_tab(st.active, entries=[{"url": "https://mine/"}])
        st.add_container("jobs", "red")          # matched by name
        zen.merge(st, zen_data(), CONTAINERS)
        st.check()
        self.assertEqual([s.name for s in st.spaces], ["Mine", "Zen Space"])
        self.assertIn(mine.id, st.tabs)
        self.assertEqual(st.space("{z1}").container, 1)   # the existing "jobs"
        # Again, with the Zen space renamed and one tab less: replaced.
        again = zen_data(name="Renamed")
        again["tabs"] = again["tabs"][:2]
        counts = zen.merge(st, again, CONTAINERS)
        st.check()
        self.assertEqual(counts["replaced"], 1)
        self.assertEqual([s.name for s in st.spaces], ["Mine", "Renamed"])
        self.assertNotIn("ZN", st.tabs)
        self.assertEqual(st.essentials, ["ZE"])

    def test_same_ids_in_another_space_get_new_ones(self):
        st = model.Store.new()
        zen.merge(st, zen_data("{a}", "A"), CONTAINERS)
        zen.merge(st, zen_data("{b}", "B"), CONTAINERS)
        st.check()
        self.assertEqual(len(st.space_tabs("{a}")), 2)
        self.assertEqual(len(st.space_tabs("{b}")), 2)
        self.assertEqual(st.essentials, ["ZE"])   # the same tab, once

    def test_too_many_essentials_become_pinned(self):
        st = model.Store.new()
        for n in range(model.MAX_ESSENTIALS):
            tab = st.add_tab(st.active, entries=[{"url": f"https://{n}/"}])
            st.set_essential(tab.id, True)
        zen.merge(st, zen_data(), CONTAINERS)
        st.check()
        self.assertFalse(st.tabs["ZE"].essential)
        self.assertIn("ZE", st.space("{z1}").pinned)


class ProfileTests(unittest.TestCase):

    def test_find_and_read(self):
        with tempfile.TemporaryDirectory() as home:
            base = os.path.join(home, ".zen")
            prof = os.path.join(base, "abc.Default")
            os.makedirs(prof)
            with open(os.path.join(base, "profiles.ini"), "w") as f:
                f.write("[Profile0]\nName=Main\nIsRelative=1\nPath=abc.Default\n")
            with open(os.path.join(prof, "zen-sessions.jsonlz4"), "wb") as f:
                f.write(mozlz4(json.dumps(zen_data()).encode()))
            with open(os.path.join(prof, "containers.json"), "w") as f:
                json.dump(CONTAINERS, f)
            old = zen.ZEN_FOLDERS
            zen.ZEN_FOLDERS = (base,)
            try:
                found = zen.find_profile()
                self.assertEqual(found["name"], "Main")
                self.assertEqual(zen.find_profile("main")["path"], prof)
                self.assertEqual(zen.find_profile(prof)["path"], prof)
                with self.assertRaises(zen.ZenError):
                    zen.find_profile("nope")
                sidebar, containers = zen.read_profile(found)
                self.assertEqual(sidebar["spaces"][0]["name"], "Zen Space")
                self.assertEqual(containers, CONTAINERS)
            finally:
                zen.ZEN_FOLDERS = old


if __name__ == "__main__":
    unittest.main()
