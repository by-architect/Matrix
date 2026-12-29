"""Run the packaged matrix-copy with local sockets and stand-ins for SSH and clipboard tools."""

import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess as sp
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
MODULE = ROOT / "matrix/system/matrix"
RENDER = r"""
let
  command = hostName: let
    module = import ./matrix/system/matrix {
      config.networking = { inherit hostName; };
      lib = {
        mkMerge = builtins.head;
        concatStrings = builtins.concatStringsSep "";
        escapeShellArgs = builtins.concatStringsSep " ";
      };
      pkgs = {
        writeText = _: text: "<<'HELP'\n${text}\nHELP\n";
        writeShellApplication = args: args;
      };
    };
    packages = module.config.environment.systemPackages;
  in (builtins.head (builtins.filter (app: app.name == "matrix-copy") packages)).text;
in { desktop = command "nebuchadnezzar"; server = command "mjolnir"; public = command "osiris"; }
"""


class MatrixCopy(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Use the real access rules with fictional vault notes. The test
        # phone is reachable in just one direction and osiris is public.
        with tempfile.TemporaryDirectory() as folder:
            vault = Path(folder) / "hosts.json"
            vault.write_text(json.dumps({"version": 3, "items": {
                f"host-{name}": {"public": name == "osiris"}
                for name in ("nebuchadnezzar", "mjolnir", "logos", "samsung", "osiris")
            }}))
            cls.commands = json.loads(sp.check_output(
                ["nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--json", "-E", RENDER],
                cwd=ROOT, env=os.environ | {"MATRIX_VAULT_FILE": str(vault)}))

    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.bin = self.home / "bin"
        self.bin.mkdir()
        for tool in ("bash", "cat", "jq", "ls", "python3", "sleep", "timeout"):
            (self.bin / tool).symlink_to(shutil.which(tool))
        for host in ("here", "nebuchadnezzar", "mjolnir", "logos"):
            (self.home / host).mkdir()
        self.env = dict(HOME=str(self.home), XDG_RUNTIME_DIR=str(self.home / "here"),
                        PATH=f"{self.home}/here:{self.bin}", LC_ALL="C")
        self.tool("bin/ssh", r"""
            host="${@: -2:1}"
            echo "$host" >> "$HOME/connections"
            [[ $1 == -T && $* == *BatchMode=yes* && $* == *StrictHostKeyChecking=yes* ]]
            export XDG_RUNTIME_DIR="$HOME/$host" PATH="$HOME/$host:$HOME/bin"
            unset DISPLAY WAYLAND_DISPLAY
            if [[ -e $HOME/$host/offline ]]; then exit 255; fi
            if [[ -e $HOME/$host/stuck ]]; then exec sleep 30; fi
            exec bash -c "${!#}"
        """)
        self.tool("bin/systemctl", r"""
            [[ $* == "--user show-environment" ]]
            cat "$XDG_RUNTIME_DIR/session"
        """)
        self.tool("bin/wl-copy", r"""
            [[ $# == 0 ]]
            printf %s "$WAYLAND_DISPLAY" > "$XDG_RUNTIME_DIR/display"
            cat > "$XDG_RUNTIME_DIR/input"
            [[ ! -e $XDG_RUNTIME_DIR/fail ]]
        """)
        self.install("desktop")

    def tool(self, name, script):
        path = self.home / name
        path.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + script)
        path.chmod(0o700)

    def install(self, host):
        script = re.sub(r"/nix/store/[^ /]+-(matrix-copy.py|copy-receiver.sh)",
                        lambda m: str(MODULE / m[1]), self.commands[host])
        self.tool("bin/matrix-copy", script)

    def display(self, host, name="wayland-1"):
        sock = self.enterContext(socket.socket(socket.AF_UNIX))
        sock.bind(str(self.home / host / name))

    def run_copy(self, command="matrix-copy", data=b"sample", **env):
        return sp.run(["bash", "-o", "pipefail", "-c", command], cwd=self.home,
                      input=data, env=self.env | env, capture_output=True, timeout=6)

    def test_pipe_reaches_local_and_both_peers_only(self):
        self.display("here")
        self.display("mjolnir", "custom")
        (self.home / "mjolnir/session").write_text("WAYLAND_DISPLAY=custom\n")
        self.tool("logos/termux-clipboard-set", 'cat > "$XDG_RUNTIME_DIR/input"')
        result = self.run_copy("ls -1 bin | matrix-copy", WAYLAND_DISPLAY="wayland-1")
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, b"", b""))
        self.assertCountEqual((self.home / "connections").read_text().splitlines(), ["mjolnir", "logos"])
        expected = sp.check_output(["ls", "-1", "bin"], cwd=self.home, env=self.env)
        for host in ("here", "mjolnir", "logos"):
            self.assertEqual((self.home / host / "input").read_bytes(), expected)

    def test_file_from_headless_server_preserves_bytes_on_remote_desktop(self):
        self.install("server")
        self.display("nebuchadnezzar", "wayland-3")
        (self.home / "logos/offline").touch()
        data = "αβ\n$(exit 7) ' --help\n".encode() + b"\x00\xff" * 100000 + b"  \n\n"
        (self.home / "file.md").write_bytes(data)
        result = self.run_copy("matrix-copy < file.md")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.home / "nebuchadnezzar/input").read_bytes(), data)
        self.assertFalse((self.home / "here/input").exists())

    def test_stale_display_and_unresponsive_peer_do_not_block_local_copy(self):
        self.display("here", "wayland-2")
        self.display("here", "wayland-1.lock")
        (self.home / "logos/stuck").touch()
        result = self.run_copy(WAYLAND_DISPLAY="wayland-0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.home / "here/display").read_text(), "wayland-2")
        self.assertEqual((self.home / "here/input").read_bytes(), b"sample")

    def test_x11_and_no_peers(self):
        self.install("public")
        self.tool("here/xclip", r"""
            [[ $* == "-selection clipboard -in" ]]
            cat > "$XDG_RUNTIME_DIR/input"
        """)
        result = self.run_copy(DISPLAY=":0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.home / "here/input").read_bytes(), b"sample")
        self.assertFalse((self.home / "connections").exists())

    def test_missing_and_failed_clipboards_report_failure_without_printing_input(self):
        self.display("mjolnir")
        (self.home / "mjolnir/fail").touch()
        result = self.run_copy()
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"clipboard", result.stderr)
        self.assertNotIn(b"sample", result.stderr)
        self.assertEqual(result.stdout, b"")

    def test_ssh_login_alone_does_not_receive_the_input(self):
        self.tool("bin/ssh", r"""
            [[ $* != *"private input"* ]] || : > "$HOME/in-arguments"
            if read -r -t 1 line; then echo "$line" >> "$HOME/sent"; fi
        """)
        result = self.run_copy(data=b"private input\n")
        self.assertEqual(result.returncode, 1)
        self.assertFalse((self.home / "in-arguments").exists())
        self.assertFalse((self.home / "sent").exists())

    def test_help_and_bad_arguments_never_copy(self):
        result = self.run_copy("matrix-copy -h")
        self.assertIn(b"ls | matrix-copy", result.stdout)
        self.assertIn(b"matrix-copy < file.md", result.stdout)
        self.assertEqual(self.run_copy("matrix-copy file.md").returncode, 2)
        self.assertFalse((self.home / "connections").exists())


if __name__ == "__main__":
    unittest.main()
