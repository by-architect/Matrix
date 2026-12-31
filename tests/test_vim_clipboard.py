"""Exercise the host plugin and shell vimrc without a desktop or a live clipboard."""

import base64
import json
import os
from pathlib import Path
import shutil
import subprocess as sp
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
RENDER = r"""
let
  pkgs = {
    wl-clipboard = builtins.getEnv "TEST_PREFIX";
    xclip = builtins.getEnv "TEST_PREFIX";
    writeText = _: text: text;
  };
  desktop = import ./modules/home-manager/apps/vim { inherit pkgs; };
  shell = import ./modules/server/openshell/tool-config.nix { inherit pkgs; lib = {}; home = {}; };
in {
  desktop = desktop.home.file.".vim/plugin/clipboard.vim".text;
  shell = shell.vimConfig;
}
"""


class VimClipboard(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.configs = json.loads(sp.check_output(
            ["nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--json", "-E", RENDER],
            cwd=ROOT, env=os.environ | {"TEST_PREFIX": str(self.home)}))
        (self.home / "bin").mkdir()
        for command in ("wl-copy", "xclip"):
            tool = self.home / "bin" / command
            tool.write_text('#!/bin/sh\necho "${0##*/} $*" > "$HOME/tool"\ncat > "$HOME/copied"\n')
            tool.chmod(0o755)

    def copy(self, keys, config="desktop", **env):
        # Capture OSC 52 before it reaches a terminal. Neovim can run the
        # same mappings in minimal test shells without Vim's echoraw().
        script = self.configs[config].replace("call echoraw(seq)", "call writefile([seq], $HOME . '/copied', 'b')")
        vimrc = self.home / "vimrc"
        vimrc.write_text(script)
        output = self.home / "copied"
        output.unlink(missing_ok=True)
        editor = shutil.which("vim") or "nvim"
        result = sp.run([editor, "-Nu", str(vimrc), "-n", "-i", "NONE", "-es",
                         "+call setline(1, ['café $(exit 1)', 'second'])", "+normal " + keys, "+qa!"],
                        cwd=self.home, capture_output=True, timeout=5,
                        env=dict(PATH=os.environ["PATH"], HOME=str(self.home), LANG="C.UTF-8", **env))
        self.assertEqual(result.returncode, 0, result.stderr)
        return output.read_bytes() if output.exists() else None

    def test_wayland_selection_and_ordinary_edits(self):
        display = dict(WAYLAND_DISPLAY="wayland-1", DISPLAY=":0")
        self.assertEqual(self.copy('viw"+y', **display), "café".encode())
        self.assertEqual((self.home / "tool").read_text().strip(), "wl-copy")
        self.assertEqual(self.copy('Vj"+y', **display), "café $(exit 1)\nsecond\n".encode())
        self.assertIsNone(self.copy("yydd", **display))

    def test_x11_line(self):
        self.assertEqual(self.copy('"+yy', DISPLAY=":0"), "café $(exit 1)\n".encode())
        self.assertEqual((self.home / "tool").read_text().strip(), "xclip -selection clipboard -in")

    def test_terminal_and_tmux(self):
        seq = b"\x1b]52;c;" + base64.b64encode("café".encode()) + b"\x07"
        self.assertEqual(self.copy('viw"+y', SSH_CONNECTION="remote", DISPLAY=":0"), seq)
        self.assertEqual(self.copy('viw"+y', "shell"), seq)
        self.assertEqual(self.copy('viw"+y', "shell", TMUX="socket"), b"\x1bPtmux;\x1b" + seq + b"\x1b\\")


if __name__ == "__main__":
    unittest.main()
