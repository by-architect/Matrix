"""`matrix health` checks that need no real machine: the real script, with made-up answers."""
import grp
import json
import os
from pathlib import Path
import pwd
import subprocess as sp
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]


def evaluate(expression):
    return sp.run(["nix", "eval", "--impure", "--raw", "--store", "dummy://",
                   "--extra-experimental-features", "nix-command", "--expr", expression],
                  cwd=ROOT, check=True, capture_output=True, text=True).stdout


SCRIPT = "\n".join([
    "set -euo pipefail",
    "C_RESET= C_BOLD= C_DIM= C_ACCENT= C_SUCCESS= C_ERROR= C_WARNING= C_MUTED= C_INFO= C_HEADING=",
    "MATRIX_HELP_SPEC='{}' CURRENT_HOST=example",
    evaluate("import ./matrix/helpers/printer-helper-lib.nix {}"),
    evaluate("import ./matrix/system/matrix/health-script.nix {}"),
    "HEALTH_JSON=1",
])


class MatrixHealth(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.folder = Path(directory.name)

    def rows(self, call, before="", **env):
        """The rows a check fills, as (outcome, check, detail)."""
        end = "\nprintf '%s\\n' \"${HEALTH_ROWS[@]}\""
        out = sp.run(["bash", "-c", SCRIPT + "\n" + before + "\n" + call + end], cwd=self.folder, text=True,
                     capture_output=True, check=True, env=os.environ | {"HOME": str(self.folder), "XDG_CACHE_HOME": str(self.folder / "cache")} | env)
        rows = [json.loads(line) for line in out.stdout.splitlines() if line]
        return [(r["outcome"], r["check"], r["detail"]) for r in rows]

    def test_a_rule_that_leaves_an_existing_folder_alone_is_no_fault(self):
        me, group = pwd.getpwuid(os.getuid()).pw_name, grp.getgrgid(os.getgid()).gr_name
        folders = {}
        for name, rule in {"left": (":someone", ":others", ":0700"), "same": (me, group, "0755"), "mode": (me, group, "0700"), "owner": ("someone", group, "0755")}.items():
            folders[name] = self.folder / name
            folders[name].mkdir(mode=0o755)
            folders[name] = {"path": str(folders[name]), "acl": "", **dict(zip(("owner", "group", "mode"), rule))}
        (self.folder / "paths").write_text(json.dumps({"declared": list(folders.values()), "mounts": []}))
        rows = self.rows("health_path_permissions", "HEALTH_PATHS_JSON=paths")
        self.assertEqual([r[0] for r in rows], ["pass", "pass", "warn", "fail"], rows)
        self.assertEqual(rows[2][2], "permissions 755, the config says 0700")
        self.assertEqual(rows[3][2], f"belongs to {me}, the config says someone")

    def release(self, version, statuses):
        """What check-version says of a NixOS release. None: NixOS gives no answer."""
        (self.folder / "version").write_text(f"{version}.20261223.a70507a\n")
        answer = {"data": {"result": [{"metric": {"channel": f"nixos-{v}", "status": s, "variant": "primary"}} for v, s in (statuses or {}).items()]
                                     + [{"metric": {"channel": "nixos-99.11-small", "status": "stable", "variant": "small"}}]}}
        (self.folder / "answer").write_text(json.dumps(answer))
        curl = "curl() { return 7; }" if statuses is None else "curl() { cat answer; }"
        [(outcome, _, detail)] = self.rows("health_nixos_release", curl, MATRIX_NIXOS_VERSION_OVERRIDE="version")
        return outcome, detail

    def test_a_deprecated_release_fails_and_a_newer_one_warns(self):
        now = {"25.11": "unmaintained", "26.05": "deprecated", "26.11": "stable", "unstable": "rolling"}
        cached = self.folder / "cache/matrix/nixos-releases.json"
        self.assertEqual(self.release("26.05", None), ("skip", "26.05: NixOS did not say where its releases stand"))
        self.assertEqual(self.release("26.05", now), ("fail", "26.05 is deprecated, 26.11 is out"))
        self.assertEqual(json.loads(cached.read_text()), now)
        # Offline, the last answer counts, however old it is.
        os.utime(cached, (time.time() - 90000,) * 2)
        self.assertEqual(self.release("26.11", None), ("pass", "26.11, nothing newer is out"))
        cached.unlink()
        self.assertEqual(self.release("26.05", {"26.05": "stable", "26.11": "stable"}), ("warn", "26.11 is out, this is 26.05"))
        self.assertEqual(self.release("27.05", None)[0], "pass", "unstable is ahead")

    def test_the_last_build_is_this_machines_own(self):
        builds = self.folder / ".local/state/matrix/builds"
        builds.mkdir(parents=True)

        def build(name, first, status=None, age=60):
            log = builds / f"build-{name}.log"
            log.write_text(first + " started at 2026-12-28T10:00:00+00:00\nbuilding\n")
            os.utime(log, (time.time() - age,) * 2)
            if status is not None:
                (builds / f"build-{name}.log.status").write_text(f"{status}\n")

        def last():
            [(outcome, _, detail)] = self.rows("health_system_last_build")
            return outcome, detail

        self.assertEqual(last()[0], "skip")
        build("1", "matrix build example", 0)
        self.assertEqual(last()[0], "pass")
        build("2", "matrix update example", 1)
        self.assertEqual(last()[0], "fail")
        self.assertIn("see matrix update --log", last()[1])
        # A phone built from here is not this machine.
        build("3", "matrix build phone", 0)
        self.assertEqual(last()[0], "fail")
        build("4", "matrix build example")
        self.assertEqual(last(), ("skip", "running now"))
        build("4", "matrix build example", age=9000)
        self.assertEqual(last()[0], "warn")


if __name__ == "__main__":
    unittest.main()
