"""Run the packaged matrix-copy with local sockets and stand-ins for SSH and clipboard tools."""

import json
import os
import runpy
from pathlib import Path
import re
import shutil
import socket
import subprocess as sp
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
write_sample_vault = runpy.run_path(str(ROOT / "tests/sample_vault.py"))["write_sample_vault"]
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
        writeShellApplication = args: args // { outPath = "$HOME"; };
        runCommand = _: _: build: build;
      };
    };
    packages = module.config.environment.systemPackages;
  in {
    copy = (builtins.head (builtins.filter (app: app.name == "matrix-copy") packages)).text;
    commands = builtins.head module.config.environment.sessionVariables.PATH;
  };
in { desktop = command "nebuchadnezzar"; server = command "mjolnir"; public = command "osiris"; }
"""


class MatrixCopy(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Use the real access rules with fictional vault notes. The test
        # phone is reachable in just one direction and osiris is public.
        with tempfile.TemporaryDirectory() as folder:
            vault = Path(folder) / "hosts.json"
            write_sample_vault(vault, {
                f"host-{name}": {"public": name == "osiris"}
                for name in ("nebuchadnezzar", "mjolnir", "logos", "samsung", "osiris")
            })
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
        # Install the module's actual symlinks ahead of the native tools
        # both here and over SSH, as on two updated Matrix machines.
        self.tool("bin/matrix-copy-command", '[[ -z ${TEST_FORWARDING:-} ]] || exit 99\n'
                  'export TEST_FORWARDING=1 PATH="$HOME/bin:$PATH"\n'
                  + (MODULE / "copy-command.sh").read_text())
        sp.run(["bash", "-eu", "-c", self.commands["desktop"]["commands"].removesuffix("/bin")],
               env=os.environ | {"HOME": str(self.home), "out": str(self.home / "commands")}, check=True)
        self.env = dict(HOME=str(self.home), XDG_RUNTIME_DIR=str(self.home / "here"),
                        PATH=f"{self.home}/commands/bin:{self.home}/here:{self.bin}", LC_ALL="C")
        self.tool("bin/ssh", r"""
            host="${@: -2:1}"
            echo "$host" >> "$HOME/connections"
            [[ $1 == -T && $* == *BatchMode=yes* && $* == *StrictHostKeyChecking=yes* ]]
            export XDG_RUNTIME_DIR="$HOME/$host" PATH="$HOME/commands/bin:$HOME/$host:$HOME/bin"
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
            if (( $# )); then printf %s "$*" > "$XDG_RUNTIME_DIR/options"; fi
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
                        lambda m: str(MODULE / m[1]), self.commands[host]["copy"])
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

    def test_headless_programs_find_copy_commands_without_shell_aliases(self):
        self.install("server")
        self.display("nebuchadnezzar")
        for command in ("xsel --clipboard --input", "xsel -ib", "xclip -in -selection clipboard",
                        "xclip -sel clip", "wl-copy", "termux-clipboard-set", "pbcopy"):
            with self.subTest(command=command):
                data = command.encode() + b"\x00\xff\n"
                result = sp.run(command.split(), input=data, env=self.env, capture_output=True, timeout=6)
                self.assertEqual((result.returncode, result.stdout, result.stderr), (0, b"", b""))
                self.assertEqual((self.home / "nebuchadnezzar/input").read_bytes(), data)

    def test_arguments_files_and_wayland_options(self):
        self.display("here")
        self.display("mjolnir")
        (self.home / "file name").write_bytes(b"sample\n\n")
        cases = [
            ("wl-copy -- '-literal $(exit 1)'", b"-literal $(exit 1)"),
            ("termux-clipboard-set 'two words'", b"two words"),
            ("xclip -selection clipboard 'file name'", b"sample\n\n"),
            ("xclip 'file name' -rmlastnl -sel clip", b"sample\n"),
            ("wl-copy -n --type text/uri-list < 'file name'", b"sample\n"),
        ]
        for command, expected in cases:
            result = self.run_copy(command)
            self.assertEqual(result.returncode, 0, result.stderr)
            for host in ("here", "mjolnir"):
                self.assertEqual((self.home / host / "input").read_bytes(), expected)
        for host in ("here", "mjolnir"):
            self.assertEqual((self.home / host / "options").read_text(), "--type text/uri-list")
        self.assertCountEqual((self.home / "connections").read_text().splitlines(),
                              ["mjolnir", "logos"] * len(cases))

    def test_paste_clear_and_special_modes_use_native_tools(self):
        for tool in ("xclip", "xsel", "wl-copy"):
            self.tool("bin/" + tool, 'printf %s "${0##*/} $*"')
        for command in ("xsel --clipboard --output", "xsel -bo", "xclip -sel clip -o",
                        "wl-copy --clear", "wl-copy --sensitive", "wl-copy --help"):
            result = self.run_copy(command)
            self.assertEqual(result.stdout.decode(), command)
        self.assertFalse((self.home / "connections").exists())

    def test_forwarders_alone_are_not_clipboards(self):
        receiver = sp.run(["bash", str(MODULE / "copy-receiver.sh")], env=self.env,
                          input=b"", capture_output=True, timeout=6)
        self.assertEqual(receiver.stdout, b"")  # No readiness signal to the sender.
        result = self.run_copy("xsel --clipboard --input")
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"could not find a clipboard", result.stderr)
        self.assertCountEqual((self.home / "connections").read_text().splitlines(), ["mjolnir", "logos"])


if __name__ == "__main__":
    unittest.main()
