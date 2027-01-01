"""Run with pmc limited python3 -I -B tests/test_zen_browser.py."""
import json
import os
from pathlib import Path
import re
import runpy
import shlex
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SHORTCUTS = ROOT / "modules/home-manager/apps/zen/shortcuts.py"
START = ROOT / "scripts/zen-cloud-start.py"


class Zen(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.nix = json.loads(subprocess.check_output([
            "nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--json",
            "tests/zen-test.nix",
        ], cwd=ROOT))

    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.env = dict(HOME=str(self.home), PATH=f"{self.home}:{os.environ['PATH']}",
                        XDG_DATA_HOME=str(self.home / "data"), LANG="C.UTF-8")
        self.zen = self.home / ".zen"
        self.qute = self.home / "data/qutebrowser/zen-sync"
        self.cache = self.home / ".cache/zen"
        for path in (self.zen, self.qute, self.cache):
            path.mkdir(parents=True)
            (path / "local").write_text("old")
        self.file = self.zen / "new profile/zen-keyboard-shortcuts.json"
        self.original = json.dumps({"version": 12, "shortcuts": [
            {"id": "key_newNavigatorTab", "key": "t", "modifiers": {"accel": True}},
            {"id": "key_undoCloseTab", "key": "t", "modifiers": {"shift": True}},
            {"id": "zen-workspace-forward", "keycode": "VK_RIGHT"},
            {"id": "zen-workspace-switch-1"},
            {"id": "other", "key": "T", "modifiers": {"alt": True}},
            {"id": "unchanged", "key": "s", "modifiers": {"accel": True}},
        ]})
        (self.home / "keys").write_text(self.original)
        self.tool("pgrep", 'exit "${RUNNING:-1}"')
        self.tool("zen-beta", """
            test "$1" = 'about:preferences#sync'
            test ! -e "$HOME/.zen/local"
            test ! -e "$XDG_DATA_HOME/qutebrowser/zen-sync"
            mkdir -p "$HOME/.zen/new profile"
            printf '[InstallABC]\\nDefault=new profile\\n' > "$HOME/.zen/profiles.ini"
            file="$HOME/.zen/new profile/zen-keyboard-shortcuts.json"
            if [ ! -f "$file" ]; then cp "$HOME/keys" "$file"; fi
        """)
        self.tool("zen-qute-shortcuts", re.sub(r"/\S+-shortcuts.py", shlex.quote(str(SHORTCUTS)),
                                               self.nix["text"]))

    def tool(self, name, text):
        path = self.home / name
        path.write_text("#!/usr/bin/env bash\nset -eu\n" + text)
        path.chmod(0o700)

    def start(self, *args, success=True, **env):
        result = subprocess.run([sys.executable, "-I", "-B", START, *args], env=self.env | env,
                                capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode == 0, success, result)
        self.assertNotIn("Traceback", result.stderr)
        return result.stdout + result.stderr

    def xdg_profile(self, config=".config"):
        root = self.home / config / "zen"
        (root / "Profile Groups").mkdir(parents=True)
        profile = root / "example.Default Profile"
        profile.mkdir()
        file = profile / self.file.name
        file.write_text(self.original)
        return file

    def test_repair_existing_xdg_without_reopening_or_moving(self):
        file = self.xdg_profile()
        state = self.home / ".local/state/zen-cloud-start"
        state.mkdir(parents=True)
        (state / "profile").touch()
        self.tool("zen-beta", "exit 42")
        self.tool("zen-qute-shortcuts", "exit 2")
        self.assertIn("--shortcuts-only", self.start(success=False))
        self.assertEqual(file.read_text(), self.original)
        self.assertIn("Alt-t", self.start("--shortcuts-only"))
        self.assertNotEqual(file.read_text(), self.original)
        self.assertTrue((self.qute / "local").exists() and (self.cache / "local").exists())
        self.assertFalse((state / "xdg-profile").exists())

    def test_fresh_custom_keys(self):
        profile = self.home / ".config/zen/example.Default Profile"
        profile.mkdir(parents=True)
        (profile / "prefs.js").touch()
        self.tool("zen-beta", "exit 42")
        self.assertIn("Alt-t", self.start("--shortcuts-only"))
        path = profile / "customKeys.json"
        keys = json.loads(path.read_text())
        self.assertEqual(keys["key_newNavigatorTab"], {"key": "T", "modifiers": "alt"})
        self.assertEqual(keys["key_undoCloseTab"], {"key": "T", "modifiers": "alt,shift"})
        self.assertEqual(keys["zen-workspace-backward"], {"key": "H", "modifiers": "accel,alt"})
        self.assertEqual(keys["zen-workspace-switch-1"], {"key": "1", "modifiers": "accel"})
        self.assertEqual(keys["focusURLBar2"], {"key": "O", "modifiers": "alt"})
        self.assertNotIn("focusURLBar", keys)
        self.assertEqual(keys["zen-split-view-horizontal"], {})
        self.assertEqual(keys["zen-new-little-window"], {})
        self.assertFalse((profile / self.file.name).exists())
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        timestamp = path.stat().st_mtime_ns
        self.start("--shortcuts-only")
        self.assertEqual(path.stat().st_mtime_ns, timestamp)
        self.assertFalse((profile / "customKeys.json.before-qute").exists())

    def test_custom_keys_overrides(self):
        legacy = self.xdg_profile()
        path = legacy.with_name("customKeys.json")
        previous = {
            "key_reload": {"keycode": "VK_F5", "zen-website-conflict": "website"},
            "other": {"key": "h", "modifiers": "alt,control"},
            "zen-new-little-window": {"key": "B", "modifiers": "alt"},
            "unrelated": {"keycode": "VK_HOME", "modifiers": "accel"},
        }
        path.write_text(json.dumps(previous))
        self.start("--shortcuts-only")
        keys = json.loads(path.read_text())
        self.assertEqual(keys["key_reload"], {"key": "R", "modifiers": "alt",
                                             "zen-website-conflict": "website"})
        self.assertEqual(keys["other"], {})
        for action in ("unrelated", "zen-new-little-window"):
            self.assertEqual(keys[action], previous[action])
        self.assertEqual(legacy.read_text(), self.original)
        self.assertEqual(json.loads(legacy.with_name("customKeys.json.before-qute").read_text()),
                         previous)

    def test_invalid_custom_keys_preserved(self):
        path = self.xdg_profile().with_name("customKeys.json")
        path.write_text('{"shortcuts":[]}')
        self.assertIn("Unknown customKeys", self.start("--shortcuts-only", success=False))
        self.assertEqual(path.read_text(), '{"shortcuts":[]}')

    def test_old_run_explicit_fresh_xdg(self):
        file = self.xdg_profile()
        state = self.home / ".local/state/zen-cloud-start"
        state.mkdir(parents=True)
        (state / "profile").touch()
        self.zen.rename(self.home / ".zen.before-cloud")
        self.start("--fresh-xdg")
        self.assertFalse(file.exists())
        backup = self.home / ".config/zen.before-cloud" / file.parent.name / file.name
        self.assertEqual(backup.read_text(), self.original)
        self.assertTrue(self.file.exists())

    def test_xdg_override_and_packaged_command(self):
        file = self.xdg_profile("my config")
        root = file.parent.parent
        (root / "profiles.ini").write_text(
            "[InstallOLD]\nDefault=gone\n[Profile0]\nPath=example.Default Profile\n")
        env = self.env | {"XDG_CONFIG_HOME": str(root.parent)}
        result = subprocess.run(["zen-qute-shortcuts"], env=env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result)
        self.assertNotEqual(file.read_text(), self.original)
        self.start(**env)
        self.assertTrue((root.parent / "zen.before-cloud").is_dir())

    def test_ambiguous_profile_is_untouched(self):
        file = self.xdg_profile()
        other = file.parent.parent / "other"
        other.mkdir()
        (other / "prefs.js").touch()
        output = self.start("--shortcuts-only", success=False)
        self.assertIn("Multiple Zen profiles", output)
        self.assertEqual(file.read_text(), self.original)

    def test_zen_failure(self):
        self.tool("zen-beta", "exit 3")
        self.assertIn("status 3", self.start(success=False))

    def test_qute_keys(self):
        module = runpy.run_path(str(SHORTCUTS))
        for key in module["KEYS"]:
            self.assertIn(f"<{key}>", self.nix["keys"])

    def test_preserve_address_bar_and_use_alternate(self):
        module = runpy.run_path(str(SHORTCUTS))
        entries = [{"id": "key_openLocation", "key": "l", "modifiers": {"accel": True}},
                   {"id": "key_openLocation2", "key": "d", "modifiers": {"alt": True}}]
        module["remap"](entries)
        self.assertEqual([module["chord"](entry) for entry in entries], ["Ctrl-l", "Alt-o"])

    def test_clean_start_and_repeat(self):
        workspace = self.qute.parent / "workspaces.json"
        workspace.write_text("untouched")
        self.assertIn("Unavailable", self.start())
        for path in (self.zen, self.qute, self.cache):
            self.assertEqual((path.with_name(path.name + ".before-cloud") / "local").read_text(), "old")
        self.assertEqual(workspace.read_text(), "untouched")
        data = json.loads(self.file.read_text())
        self.assertEqual(data["version"], 12)
        tab, undo, space, first, conflict, other = data["shortcuts"]
        self.assertTrue(tab["modifiers"]["alt"])
        self.assertFalse(tab["modifiers"]["accel"])
        self.assertTrue(undo["modifiers"]["shift"])
        self.assertTrue(space["modifiers"]["control"] and space["modifiers"]["alt"])
        self.assertEqual((space["keycode"], space["key"]), ("", "l"))
        self.assertEqual(first["key"], "1")
        self.assertTrue(conflict["disabled"])
        self.assertEqual(other, json.loads(self.original)["shortcuts"][-1])
        marker = self.zen / "cloud"
        marker.touch()
        timestamp = self.file.stat().st_mtime_ns
        self.start()
        self.assertTrue(marker.exists())
        self.assertEqual(timestamp, self.file.stat().st_mtime_ns)
        self.assertEqual(self.file.with_suffix(".json.before-qute").read_text(), self.original)

    def test_interrupted_after_rename(self):
        self.qute.rename(self.qute.with_name("zen-sync.before-cloud"))
        self.start()
        self.assertTrue(self.file.exists())

    def test_conflict_before_any_moves(self):
        (self.home / ".zen.before-cloud").mkdir()
        self.assertIn("Cannot safely", self.start(success=False))
        self.assertTrue(self.qute.exists() and self.zen.exists() and self.cache.exists())

    def test_running_browser(self):
        self.assertIn("Close Zen", self.start(success=False, RUNNING="0"))
        self.assertTrue(self.qute.exists() and self.zen.exists())

    def test_unknown_format_preserved(self):
        (self.home / "keys").write_text('{"shortcuts":[{"id":"future"}]}')
        self.assertIn("No matching", self.start(success=False))
        self.assertEqual(self.file.read_bytes(), (self.home / "keys").read_bytes())


if __name__ == "__main__":
    unittest.main()
