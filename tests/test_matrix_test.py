"""Run the packaged CLI against a temporary checkout and a stand-in SSH client."""

import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
RENDER = """
let
  p = import <nixpkgs> {};
  inherit (p) lib;
  pkgs = p // {
    writeText = _: text: lib.escapeShellArg text;
    writeShellApplication = args: builtins.replaceStrings [ "$(cat " ] [ "$(printf %s " ] args.text;
  };
in import ./matrix/system/matrix-test/client.nix {
  inherit pkgs;
  inherit (p) lib;
  access = builtins.getEnv "ACCESS";
}
"""
SSH = r"""
set -eu
[[ "$*" == *"ProxyCommand=socat STDIO UNIX-CONNECT:$ACCESS/ssh.sock"* ]]
[[ "$*" == *"-i $ACCESS/id"* ]]
[[ "${@: -2:1}" == root@matrix-test ]]
cmd=${!#}
printf '%s\n' "$cmd" >> "$ACCESS/requests"
case "$cmd" in
  *"exec bash -l") [[ "$*" == *"-t root@matrix-test"* ]]; exit ;;
  "systemctl --no-block poweroff"|nixos-version) exit ;;
esac
# Confine all guest paths to the temporary directory.
cmd=${cmd//\/work/$ACCESS/work}
cmd=${cmd//\/var\/log/$ACCESS}
exec bash -c "$cmd"
"""


class MatrixTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        self.checkout = self.base / "checkout"
        self.checkout.mkdir()
        self.sock = socket.socket(socket.AF_UNIX)
        self.addCleanup(self.sock.close)
        self.sock.bind(str(self.base / "ssh.sock"))
        (self.base / "id").touch()
        self.env = dict(os.environ, ACCESS=tmp.name, PATH=f"{tmp.name}:{os.environ['PATH']}")
        self.script = self.base / "matrix-test"
        body = subprocess.check_output(["nix", "eval", "--impure", "--raw", "--expr", RENDER],
                                       env=self.env, cwd=ROOT, text=True)
        self.write("matrix-test", "set -euo pipefail\n" + body)
        self.write("ssh", SSH)
        self.write("git", r'''
case "$1" in
  rev-parse) echo "$ACCESS/checkout" ;;
  ls-files)
    [[ "$*" == *"--cached --others --exclude-standard"* ]]
    printf '%s\0' 'one file' 'sub/new' 'deleted' 'secrets/key' 'sub/secrets/key' 'link/id'
    ;;
  *) exit 3 ;;
esac
''')
        for name in ("nix", "nix-build", "journalctl"):
            self.write(name, 'printf "%s\\n" "$@"\nexit "${BUILD_RESULT:-0}"')
        for path in ["one file", "sub/new", "secrets/key", "sub/secrets/key"]:
            file = self.checkout / path
            file.parent.mkdir(exist_ok=True)
            file.write_text(path)
        (self.checkout / "link").symlink_to(self.base)

    def write(self, program, body):
        file = self.base / program
        file.write_text(f"#!{shutil.which('bash')}\n" + body)
        file.chmod(0o700)

    def cli(self, *args, code=0):
        result = subprocess.run([self.script, *args], cwd=self.checkout / "sub", env=self.env,
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, code, result.stderr)
        return result.stdout

    def test_copy_and_run(self):
        self.cli("sync")
        files = self.base / "work"
        self.assertEqual(sorted(p.relative_to(files).as_posix() for p in files.rglob("*")),
                         ["one file", "sub", "sub/new"])
        self.assertEqual(self.cli("run", "cat", "one file"), "one file")
        arg = "literal $(exit 17) ' ; *\n"
        self.assertEqual(self.cli("run", "printf", "%s", arg), arg)
        self.cli("run", "bash", "-c", "exit 13", code=13)
        self.assertIn("nixos-config=", self.cli("build"))
        self.env["BUILD_RESULT"] = "42"
        out = self.cli("build", ".#example", "--argstr", "name", arg, code=42)
        self.assertIn("--no-link\n--print-out-paths\n.#example\n", out)
        self.assertTrue(out.endswith(arg + "\n"))
        self.assertEqual(out, self.cli("logs", "build"))

    def test_terminal_and_logs(self):
        self.assertEqual(json.loads(self.cli("--help", "--json"))["name"], "matrix-test")
        self.cli("run", code=2)
        self.cli("start")
        self.cli()
        self.assertEqual(self.cli("logs"), "--no-pager\n")
        self.assertEqual(self.cli("logs", "-u", "example"), "--no-pager\n-u\nexample\n")
        self.cli("stop")
        self.assertIn("systemctl --no-block poweroff", (self.base / "requests").read_text())
        (self.base / "id").unlink()
        self.cli("start", code=1)


if __name__ == "__main__":
    unittest.main()
