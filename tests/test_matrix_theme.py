"""Exercise the Matrix dispatcher, app templates and profile changes in a private home."""
import json
import os
from pathlib import Path
import re
import select
import shutil
import subprocess as sp
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
THEME = ROOT / "modules/home-manager/theme"


class MatrixTheme(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.settings = json.loads(sp.check_output([
            "nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--json", "tests/theme-test.nix"
        ], cwd=ROOT))

    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.config = self.home / "user config"
        self.root = self.config / "matrix/theme"
        self.active = self.root / "current"
        self.root.mkdir(parents=True)
        self.env = dict(HOME=str(self.home), XDG_CONFIG_HOME=str(self.config), TMUX_TMPDIR=str(self.home),
                        PATH=f"{self.home}:{os.environ['PATH']}", LANG="C.UTF-8", SHELL=shutil.which("bash"))
        self.registry = {}
        for name, text in self.settings["templates"].items():
            path = self.home / name
            path.write_text(text)
            self.registry[name] = str(path)
        self.register()
        cli = self.settings["text"].replace("/test/python/bin/python3", sys.executable)
        cli = re.sub(r"/[^ ]+-theme/theme.py", str(THEME / "theme.py"), cli)
        self.tool("matrix-theme", cli)
        self.tool("matrix", 'THEME_CLI="$HOME/matrix-theme"\n' + self.settings["dispatcher"])
        self.tool("pkill", 'echo "$@" > "$HOME/ghostty-reload"')
        self.tool("rmpc", 'echo "$@" > "$HOME/rmpc-reload"')
        self.tool("fzf", 'cat > "$HOME/choices"\n[ -n "$PICK" ] || exit 130\necho "$PICK"')
        self.tool("editor", 'printf "%s" "$EDIT" > "$1"')
        self.env.update(EDITOR="editor", PICK="")

    def tool(self, name, script):
        path = self.home / name
        path.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + script)
        path.chmod(0o700)

    def register(self):
        (self.root / "templates.json").write_text(json.dumps(self.registry))

    def run_cli(self, *args, error=False, **env):
        result = sp.run(["matrix", "theme", *args], env=self.env | env, cwd=self.home,
                        text=True, capture_output=True, timeout=10)
        if error:
            self.assertNotEqual(result.returncode, 0, result)
            self.assertNotIn("Traceback", result.stderr)
            return result.stderr
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def current(self):
        result = json.loads(self.run_cli("current", "--json"))
        self.assertEqual(json.loads((self.active / "theme.json").read_text()), result)
        return result

    def test_packaged_help_and_dispatch(self):
        if shutil.which("shellcheck"):
            sp.run(["shellcheck", "-e", ",".join(self.settings["excludeShellChecks"]),
                    self.home / "matrix-theme"], check=True)
        self.assertIn("matrix theme apply", self.run_cli("apply", "-h"))
        help_text = sp.check_output(["matrix", "help", "theme", "--json"], env=self.env, text=True)
        self.assertEqual(json.loads(help_text)["name"], "matrix theme")
        self.assertEqual(self.run_cli(), "dark")
        self.assertEqual(json.loads(self.run_cli("list", "--json")),
                         {"current": "dark", "themes": ["dark", "presentation", "salt"]})
        self.run_cli("apply", "bad/name", error=True)
        self.run_cli("add", "..", error=True)
        self.run_cli("remove", error=True)
        self.run_cli("apply", "missing", error=True)
        self.assertFalse(self.active.exists())

    def test_all_files_and_reactivation(self):
        self.run_cli("activate")
        self.assertEqual(self.current()["prompt"], "strug")
        self.assertFalse((self.home / "ghostty-reload").exists())
        self.assertIn("matrix/theme/current/ghostty.conf", self.settings["ghostty"]["config-file"])
        self.assertIn("ctrl+alt+0=reload_config", self.settings["ghostty"]["keybind"])
        self.assertIn("/current/wezterm.json", self.settings["wezterm"])
        for name in ("presentation", "salt", "dark"):
            self.run_cli("apply", name)
            profile = self.current()
            self.assertEqual(name, profile["name"])
            files = {f.name: f.read_text() for f in self.active.iterdir()}
            self.assertEqual(set(files), self.registry.keys() | {"monitor.json", "theme.json"})
            ui = profile["ui"]
            self.assertIn(f"case '{profile['prompt']}'", files["zsh.zsh"])
            self.assertIn(f"fg='{ui['accent']}'", files["tmux.conf"])
            self.assertIn(ui["accent"], files["gtk.css"])
            self.assertIn(ui["warning"], files["rmpc.ron"])
            self.assertIn(ui["selectionBg"], files["qutebrowser.darkreader.user.js"])
            self.assertIn(ui["accent"], files["qutebrowser.passkey.user.js"])
            self.assertIn("background=" + ui["bg"][1:] + "ff", files["picker.ini"])
            for app in ("path-picker", "qutebrowser"):
                self.assertEqual(json.loads(files[app + ".json"]), ui)
            for app in ("monitor", "nvim"):
                overrides = profile["modules"].get(app, {}).get("ui", {})
                self.assertEqual(json.loads(files[app + ".json"])["ui"], ui | overrides)
            wezterm = json.loads(files["wezterm.json"])
            self.assertEqual(int(wezterm["fontSize"]), profile["fontSize"])
            self.assertIn(f"font-size = {profile['fontSize']}", files["ghostty.conf"])
            colors = wezterm["colors"]["ansi"] + wezterm["colors"]["brights"]
            self.assertEqual(len(colors), 16)
            for index, value in enumerate(colors):
                self.assertIn(f"palette = {index}={value}", files["ghostty.conf"])
            self.assertNotRegex("".join(files.values()), r"@(?:ui\.|ansi\.|prompt@|fontSize@|palette@)")
        self.assertIn("--require-handler", (self.home / "ghostty-reload").read_text())
        self.assertIn("remote set-theme", (self.home / "rmpc-reload").read_text())
        self.run_cli("apply", "salt")
        self.registry.pop("picker.ini")
        self.registry["example.conf"] = str(self.home / "example")
        (self.home / "example").write_text("color=@ui.accent@")
        self.register()
        self.run_cli("activate")
        self.assertEqual(self.current()["name"], "salt")
        self.assertFalse((self.active / "picker.ini").exists())
        self.assertIn(self.current()["ui"]["accent"], (self.active / "example.conf").read_text())
        self.assertEqual(len(list(self.root.glob(".generation-*"))), 1)

    def test_picker_personal_copy_and_module_overrides(self):
        self.run_cli("--pick", PICK="salt")
        self.assertEqual(self.run_cli("list", "--pick", PICK="dark"), "dark")
        self.assertEqual(self.run_cli(), "salt")
        self.run_cli("apply", "--pick")
        self.assertEqual(self.run_cli(), "salt")
        self.run_cli("add", "talk", "--pick", PICK="presentation")
        self.run_cli("add", "talk", error=True)
        self.run_cli("add", "dark", error=True)
        self.run_cli("apply", PICK="talk")
        data = self.current()
        self.assertEqual(data.pop("name"), "talk")
        self.assertEqual(data["fontSize"], 18)
        data["modules"] = {"tmux": {"ui": {"accent": "#abcdef"}}, "ghostty": {"fontSize": 22}}
        self.run_cli("edit", "--pick", PICK="talk", EDIT=json.dumps(data))
        self.assertIn("#abcdef", (self.active / "tmux.conf").read_text())
        self.assertNotIn("#abcdef", (self.active / "gtk.css").read_text())
        self.assertIn("font-size = 22", (self.active / "ghostty.conf").read_text())
        self.assertEqual(self.current()["fontSize"], 18)
        self.run_cli("remove", "talk", error=True)
        self.run_cli("apply", "dark")
        self.run_cli("remove", "--pick", PICK="talk")
        self.assertEqual((self.home / "choices").read_text(), "talk\n")
        self.run_cli("apply", "talk", error=True)
        self.run_cli("remove", "presentation", error=True)
        self.run_cli("edit", VISUAL="true")
        self.assertFalse((self.root / "profiles/dark.json").exists())
        self.run_cli("edit", EDIT='{"fontSize": 15}')
        self.assertEqual(self.current()["fontSize"], 15)
        self.run_cli("apply", "salt")
        self.run_cli("remove", "dark")
        self.run_cli("apply", "dark")
        self.assertEqual(self.current()["fontSize"], 12)

    def test_invalid_edits_and_failed_apply_keep_last_generation(self):
        self.run_cli("add", "personal", "--from", "salt")
        self.run_cli("apply", "personal")
        old = self.active.readlink()
        custom = self.root / "profiles/personal.json"
        initial = custom.read_text()
        for data in ["oops", "[]", '{"prompt": "shell"}', '{"fontSize": true}', '{"ansi":{"x":"#000000"}}',
                     '{"modules":{"tmux":{"ui":{"accent":"; run-shell dangerous"}}}}']:
            self.run_cli("edit", "personal", EDIT=data, error=True)
            self.assertEqual(custom.read_text(), initial)
        self.run_cli("edit", VISUAL="false", error=True)
        self.registry["../unsafe.conf"] = self.registry["tmux.conf"]
        self.register()
        self.run_cli("apply", "presentation", error=True)
        self.assertFalse((self.root / "unsafe.conf").exists())
        self.registry = {"test.conf": str(self.home / "missing")}
        self.register()
        self.run_cli("apply", "salt", error=True)
        self.run_cli("edit", EDIT='{"fontSize": 19}', error=True)
        self.assertEqual(custom.read_text(), initial)
        self.assertEqual(self.active.readlink(), old)
        self.assertEqual(self.current()["name"], "personal")

    def test_custom_profile_survives_activation_and_broken_manual_edit(self):
        self.run_cli("apply", "salt")
        self.run_cli("add", "work")
        self.run_cli("apply", "work")
        before = self.current()
        self.run_cli("activate")
        self.assertEqual(self.current(), before)
        custom = self.root / "profiles/work.json"
        custom.write_text("unfinished edit")
        self.run_cli("apply", "work", error=True)
        self.run_cli("activate")
        self.assertEqual(self.current(), before)
        self.assertEqual(custom.read_text(), "unfinished edit")

    def test_prompt_templates_switch_back_to_strug(self):
        # The template itself uses portable assignments. Exercise them even
        # in minimal test shells where zsh is unavailable.
        shell = shutil.which("zsh") or "bash"
        sp.run([shell, "-c", """
            set -eu
            _matrix_strug_prompt=original
            _matrix_strug_rprompt=right
            prompt_file="$XDG_CONFIG_HOME/matrix/theme/current/zsh.zsh"
            matrix theme apply salt >/dev/null
            source "$prompt_file"
            [[ $PROMPT == *git_prompt_info* && -z $RPROMPT ]]
            matrix theme apply presentation >/dev/null
            source "$prompt_file"
            [[ $PROMPT == *'#ffdf69'* && $PROMPT != *git_prompt_info* ]]
            matrix theme apply dark >/dev/null
            source "$prompt_file"
            [[ $PROMPT == original && $RPROMPT == right ]]
        """], env=self.env, cwd=self.home, check=True, timeout=10)

    @unittest.skipUnless(shutil.which("tmux"), "requires tmux")
    def test_live_tmux_source_and_idle_prompt_notification(self):
        def tmux(*args):
            return sp.check_output(["tmux", "-S", socket, *args], text=True, env=self.env).strip()

        socket = str(self.home / "socket")
        tmux("-f", "/dev/null", "new-session", "-d", "-s", "test", "sleep 60")
        self.addCleanup(tmux, "kill-server")
        shared = self.home / "shared.conf"
        shared.write_text(self.settings["tmux"])
        tmux("source-file", str(shared))
        pid = tmux("display-message", "-p", "#{pid}")
        self.env["TMUX"] = f"{socket},{pid},0"
        fifo = f"{socket},{pid}.zsh-1234"
        os.mkfifo(fifo)
        fd = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
        self.addCleanup(os.close, fd)
        tmux("set-option", "-g", "@custom", "kept")
        self.run_cli("apply", "salt")
        self.assertIn(self.current()["ui"]["accent"], tmux("show-options", "-gwv", "pane-active-border-style"))
        self.assertEqual(select.select([fd], [], [], 2)[0], [fd])
        self.assertEqual(os.read(fd, 100), b"theme\n")
        self.run_cli("apply", "presentation")
        self.assertIn(self.current()["ui"]["accent"], tmux("show-options", "-gv", "status-right"))
        self.assertEqual(tmux("show-options", "-gv", "@custom"), "kept")
        self.assertEqual(tmux("show-options", "-gwv", "window-active-style"), "bg=terminal")
        self.assertEqual(tmux("display-message", "-p", "#{pid}"), pid)

    @unittest.skipUnless(shutil.which("nvim"), "requires Neovim")
    def test_running_neovim_follows_switch(self):
        self.run_cli("apply", "salt")
        script = self.home / "watch.lua"
        script.write_text("""
            vim.opt.rtp:prepend("modules/home-manager/apps/nvim/config")
            local theme = require("theme")
            theme.setup()
            assert(theme.name == "salt")
            local statusline
            package.loaded["lazy.status"] = {}
            package.loaded["lualine"] = { setup = function(opts) statusline = opts.options.theme end }
            require("plugins.lualine").config()
            assert(statusline.normal.a.bg == theme.ui.accent)
            local result = vim.system({"matrix", "theme", "apply", "presentation"}):wait()
            assert(result.code == 0, result.stderr)
            assert(vim.wait(3000, function() return theme.name == "presentation" end))
            local normal = vim.api.nvim_get_hl(0, { name = "Normal" })
            assert(normal.bg == tonumber(theme.ui.bg:sub(2), 16))
            assert(normal.fg == 0xffffff)
            assert(statusline.normal.a.bg == "#ffdf69")
        """)
        sp.run(["nvim", "--headless", "-u", "NONE", "-i", "NONE", "-l", script],
               cwd=ROOT, env=self.env, check=True, timeout=10)


if __name__ == "__main__":
    unittest.main()
