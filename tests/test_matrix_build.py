"""Real Matrix worker, tmux, file locking and tail, with no live hosts or Git writes."""
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import shlex
import shutil
import subprocess as sp
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
MODULE = ROOT / "matrix/system/matrix"
SCRIPT = """
builtins.concatStringsSep "\\n" (map (file: import file {}) [
  ./common-script.nix ./build-script.nix ./matrix-script.nix
])
"""
# Inline the script in place of its store path so the tests can run the
# exact commands that the NixOS module permits, with fake system tools.
RULES = """
let
  rules = host: (import ./. {
    config.networking.hostName = host;
    lib.mkMerge = builtins.head;
    lib.escapeShellArg = value: "'${value}'";
    pkgs.writeShellScript = name: text: text;
  }).config.security.sudo.extraRules;
in builtins.mapAttrs (host: _: rules host) (import ../../helpers/host-data.nix {})
"""
PREAMBLE = r"""
set -euo pipefail
BUILD_TARGETS="$FIXTURE/targets"
BUILD_WORKER="$FIXTURE/bin/worker"
export MATRIX_SYSTEM_JOB="$HOME/system-job"
help_wanted() { return 1; }
fail() { echo "$*" >&2; }
"""
STUB = r"""
set -eu
tool=${0##*/}
echo "$tool $*" >> "$HOME/calls"
case "$tool" in
  ssh)
    [[ $1 == -nT && "$*" == *"BatchMode=yes"* ]]
    [[ "$*" == *"-p 2222 sam@192.0.2.1 matrix --on-host mjolnir "* ]]
    export CURRENT_HOST=mjolnir HOME="$FIXTURE/mjolnir"
    read -ra cmd <<< "${!#}"
    exec "${cmd[@]}"
    ;;
  sudo)
    [[ $# == 3 && $1 == -n && $2 == "$HOME/system-job" && ! -t 0 ]]
    [[ $3 == switch || $3 == clean ]]
    if [[ -n ${DENY_SUDO:-} ]]; then echo "permission denied" >&2; exit 1; fi
    shift
    exec "$@"
    ;;
  pmc)
    [[ $1 == limited ]]
    shift
    exec "$@"
    ;;
  git)
    if [[ $1 == clone ]]; then
      [[ $* == "clone --branch main -- $MATRIX_BUILD_REPO $HOME/Matrix" ]]
      cp -R "$FIXTURE/source" "$HOME/Matrix"
      exit
    fi
    [[ $PWD == "$HOME/Matrix" ]]
    case "$1" in
      branch) echo "${BRANCH:-main}" ;;
      -c) [[ $* == "-c submodule.recurse=false pull --ff-only${MATRIX_BUILD_REPO:+ $MATRIX_BUILD_REPO main}" ]] ;;
      diff) [[ ! -f changed ]] ;;
      commit) [[ $* == 'commit --only -m Update flake inputs -- flake.lock' ]] ;;
      push) exit "${PUSH_RC:-0}" ;;
      *) exit 92 ;;
    esac
    ;;
  nix)
    [[ $PWD == "$HOME/Matrix" ]]
    if [[ $* == 'flake update' && -z ${NO_CHANGES:-} ]]; then touch changed; fi
    ;;
  nx-vault) [[ $(cat "$NX_VAULT_TOOL") == fixture ]] ;;
  nixos-rebuild)
    echo "building $CURRENT_HOST"
    for _ in {1..200}; do
      [[ -e "$HOME/hold" ]] || break
      sleep 0.05
    done
    echo "switch complete"
    exit "${REBUILD_RC:-0}"
    ;;
  nix-env|nix-collect-garbage) ;;
  *) exit 93 ;;
esac
"""


class MatrixBuild(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        nix = ["nix-instantiate", "--store", "dummy://", "--eval", "--strict"]
        cls.matrix = sp.check_output([*nix, "--raw", "-E", SCRIPT], cwd=MODULE, text=True)
        cls.users = {"nebuchadnezzar": "laptop", "mjolnir": "server", "osiris": "public"}
        with tempfile.TemporaryDirectory() as tmp:
            vault = Path(tmp) / "fixture.json"
            vault.write_text(json.dumps({"version": 3, "items": {
                f"matrix-host-{host}": {"user": user, "public": host == "osiris"}
                for host, user in cls.users.items()
            }}))
            cls.rules = json.loads(sp.check_output([*nix, "--json", "-E", RULES], cwd=MODULE,
                                                   env=dict(os.environ, MATRIX_VAULT_FILE=str(vault))))

    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.local = self.root / "nebuchadnezzar"
        self.remote = self.root / "mjolnir"
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        for host, user in self.users.items():
            home = self.root / host
            repo = home / "Matrix"
            (repo / ".git").mkdir(parents=True)
            (repo / "flake.nix").touch()
            tool = repo / "matrix/system/nx-vault/vault-script.nix"
            tool.parent.mkdir(parents=True)
            tool.write_text('{ }: "fixture"')

            command = self.rules[host][0]["commands"][0]["command"]
            script, _ = command.rsplit(" ", 1)
            script = script.replace("/run/current-system/sw/bin", str(bin_dir))
            script = script.replace(f"/home/{user}/Matrix", str(home / "Matrix"))
            helper = home / "system-job"
            helper.write_text("#!/usr/bin/env bash\n" + script)
            helper.chmod(0o700)
        (self.root / "targets").write_text(json.dumps({
            "mjolnir": dict(system="nixos", ip="192.0.2.1", port=2222, user="sam"),
            "phone": dict(system="android", ip="192.0.2.2", port=22, user="sam", adbPort=5555),
        }))
        for name in ("bash", "sleep"):
            (bin_dir / name).symlink_to(shutil.which(name))
        for name, script in [("matrix", PREAMBLE + self.matrix), ("stub", STUB),
                             ("worker", (MODULE / "build-worker.sh").read_text())]:
            path = bin_dir / name
            path.write_text("#!/usr/bin/env bash\n" + script)
            path.chmod(0o700)
        for name in "ssh sudo git pmc nix nx-vault nixos-rebuild nix-collect-garbage nix-env".split():
            (bin_dir / name).symlink_to("stub")
        self.env = dict(PATH=f"{bin_dir}:{os.environ['PATH']}", FIXTURE=str(self.root),
                        HOME=str(self.local), CURRENT_HOST=self.local.name,
                        SHELL=shutil.which("bash"), TERM="xterm", LANG="C.UTF-8")

    def call(self, *args, code=0, tty=False, **env):
        cmd = ["matrix", *args]
        if tty:
            cmd = ["script", "-qec", shlex.join(cmd), "/dev/null"]
        result = sp.run(cmd, cwd=self.root, env={**self.env, **env}, stdin=sp.DEVNULL,
                        stdout=sp.PIPE, stderr=sp.STDOUT, text=True, timeout=8)
        self.assertEqual(result.returncode, code, result.stdout)
        return result.stdout

    def test_only_fixed_system_actions_are_passwordless_on_each_host(self):
        for host, user in self.users.items():
            with self.subTest(host=host):
                rule, = self.rules[host]
                self.assertEqual(rule["users"], [user])
                self.assertEqual(rule["runAs"], "root")
                script, _ = rule["commands"][0]["command"].rsplit(" ", 1)
                self.assertEqual(rule["commands"], [
                    dict(command=f"{script} {action}", options=["NOSETENV", "NOPASSWD"])
                    for action in ("switch", "clean")])
                home = self.root / host
                for args in [[], ["unknown"], ["switch", "--flake", "/tmp/other"], ["clean", "-v"]]:
                    result = sp.run([home / "system-job", *args], env=dict(self.env, HOME=str(home)))
                    self.assertEqual(result.returncode, 2)
                self.assertFalse((home / "calls").exists())
                self.call("build", HOME=str(home), CURRENT_HOST=host, tty=True)
                calls = (home / "calls").read_text()
                self.assertIn(f"pmc limited sudo -n {home}/system-job switch\n", calls)
                self.assertIn(f"nixos-rebuild switch --flake {home}/Matrix#{host} --impure\n", calls)

    def test_remote_update_and_clean_never_prompt(self):
        self.call("update", "mjolnir", tty=True)
        self.call("clean", "mjolnir", tty=True)
        calls = (self.remote / "calls").read_text().splitlines()
        self.assertEqual([line for line in calls if line.startswith("sudo ")],
                         [f"sudo -n {self.remote}/system-job {action}" for action in ("switch", "clean")])
        self.assertIn("nix-env --delete-generations +5 --profile /nix/var/nix/profiles/system", calls)
        self.assertEqual(calls.count("nix-collect-garbage -d"), 2)
        self.assertNotIn("sudo ", (self.local / "calls").read_text())

    def test_missing_permission_fails_without_a_password_retry(self):
        output = self.call("build", tty=True, DENY_SUDO="yes", code=1)
        self.assertIn("permission denied", output)
        calls = (self.local / "calls").read_text()
        self.assertEqual(calls.count("\nsudo "), 1)
        self.assertNotIn("nixos-rebuild", calls)

    def test_update_only_pushes_lock_then_switches_on_target(self):
        self.call("update", "mjolnir")
        calls = (self.remote / "calls").read_text()
        steps = ["pull --ff-only", "nix flake update", "git commit --only", "git push",
                 "nx-vault pull", f"nixos-rebuild switch --flake {self.remote}/Matrix#mjolnir --impure"]
        positions = [calls.index(step) for step in steps]
        self.assertEqual(positions, sorted(positions))
        self.assertIn("git push\n", calls)
        self.assertNotIn("git ", (self.local / "calls").read_text())

    def test_managed_checkout_uses_the_timer_source_for_clone_pull_and_push(self):
        source = "https://example.invalid/Matrix"
        (self.remote / "Matrix").rename(self.root / "source")
        self.call("build", "mjolnir", MATRIX_BUILD_REPO=source)
        self.call("update", "mjolnir", MATRIX_BUILD_REPO=source)
        calls = (self.remote / "calls").read_text()
        self.assertEqual(calls.count("git clone --branch main"), 1)
        self.assertIn(f"pull --ff-only {source} main\n", calls)
        self.assertIn(f"git push {source} main\n", calls)

    def test_failed_push_stops_and_unchanged_lock_still_builds(self):
        self.call("update", PUSH_RC="32", code=32)
        calls = self.local / "calls"
        self.assertNotIn("nixos-rebuild", calls.read_text())
        (self.local / "Matrix/changed").unlink()
        self.call("update", NO_CHANGES="yes")
        self.assertEqual(calls.read_text().count("git commit"), 1)
        self.assertEqual(calls.read_text().count("\nnixos-rebuild switch"), 1)
        self.assertIn("switch complete", self.call("build", "nebuchadnezzar"))

    def test_remote_disconnect_and_join(self):
        hold = self.remote / "hold"
        hold.touch()
        self.addCleanup(hold.unlink, missing_ok=True)
        cmd = ["script", "-qec", "matrix build mjolnir", "/dev/null"]
        first = self.enterContext(sp.Popen(cmd, env=self.env, cwd=self.root, stdin=sp.PIPE,
                                          stdout=sp.PIPE, stderr=sp.STDOUT, text=True))
        calls = self.remote / "calls"
        for _ in range(100):
            if calls.exists() and "nixos-rebuild switch" in calls.read_text():
                break
            time.sleep(0.03)
        else:
            self.fail(first.communicate(timeout=2)[0])
        # Send Ctrl+C through a terminal while tail is running.
        output = first.communicate("\x03", timeout=3)[0]
        self.assertIn("Following", output)
        self.assertNotEqual(first.returncode, 0)
        # The worker still holds the lock shared with the git-sync timer.
        fd = os.open(self.remote / "Matrix/.git", os.O_RDONLY)
        try:
            with self.assertRaises(BlockingIOError):
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        finally:
            os.close(fd)
        second = self.enterContext(sp.Popen(["matrix", "update", "mjolnir"], env=self.env, cwd=self.root,
                                           stdout=sp.PIPE, stderr=sp.STDOUT, text=True))
        self.assertIn("already working", second.stdout.readline())
        hold.unlink()
        out = second.communicate(timeout=5)[0]
        self.assertIn("building mjolnir", out)
        self.assertIn("switch complete", out)
        self.assertEqual(second.returncode, 0, out)
        self.assertEqual(calls.read_text().count("pull --ff-only"), 1)
        self.assertNotIn("flake update", calls.read_text())

    def test_simultaneous_callers_follow_one_local_build(self):
        hold = self.local / "hold"
        hold.touch()
        viewers = [self.enterContext(sp.Popen(
            ["matrix", "build"], cwd=self.root, env=self.env, stdin=sp.DEVNULL,
            stdout=sp.PIPE, stderr=sp.STDOUT, text=True)) for _ in range(4)]
        try:
            starts = [p.stdout.readline() for p in viewers]
            self.assertEqual(sum("already working" in line for line in starts), 3, starts)
            # A clean request also joins instead of deleting a build's inputs.
            clean = self.enterContext(sp.Popen(["matrix", "clean"], cwd=self.root, env=self.env,
                                               stdout=sp.PIPE, stderr=sp.STDOUT, text=True))
            self.assertIn("already working", clean.stdout.readline())
        finally:
            hold.unlink()
        for viewer in [*viewers, clean]:
            output = viewer.communicate(timeout=5)[0]
            self.assertIn("switch complete", output)
            self.assertEqual(viewer.returncode, 0, output)
        calls = (self.local / "calls").read_text()
        self.assertEqual(calls.count("pull --ff-only"), 1)
        self.assertNotIn("nix-collect-garbage", calls)

    def test_closing_terminal_does_not_stop_unwatched_build(self):
        hold = self.local / "hold"
        hold.touch()
        pid, terminal = pty.fork()
        if pid == 0:
            os.chdir(self.root)
            os.execvpe("matrix", ["matrix", "build"], self.env)
        output = b""
        try:
            while b"building nebuchadnezzar" not in output:
                self.assertTrue(select.select([terminal], [], [], 5)[0], output)
                output += os.read(terminal, 4096)
        finally:
            os.close(terminal)
            hold.unlink()
            os.waitpid(pid, 0)
        directory = self.local / ".local/state/matrix/builds"
        log = Path((directory / "current").read_text().strip())
        for _ in range(100):
            if "finished (exit 0)" in log.read_text():
                break
            time.sleep(0.03)
        self.assertIn("switch complete", log.read_text())
        self.assertIn("finished (exit 0)", log.read_text())

    def test_last_three_build_logs_including_failure_and_separate_clean(self):
        directory = self.local / ".local/state/matrix/builds"
        self.call("build", tty=True)
        first, = directory.glob("build-*.log")
        self.call("build")
        self.call("build")
        self.call("build", REBUILD_RC="17", code=17)
        self.call("clean")
        self.assertFalse(first.exists())
        self.assertEqual(len(list(directory.glob("build-*.log"))), 3)
        self.assertEqual(len(list(directory.glob("build-*.log.status"))), 3)
        self.assertEqual(len(list(directory.glob("clean-*.log"))), 1)
        self.assertIn("nix-collect-garbage -d", (self.local / "calls").read_text())

    def test_phone_targets_and_bad_arguments(self):
        self.call("build", "phone")
        self.call("build", "phone", "adb")
        calls = (self.local / "calls").read_text()
        self.assertIn("--target-host adb:192.0.2.2:5555", calls)
        self.assertIn("--target-host adb\n", calls)
        self.assertNotIn("nixos-rebuild", calls)
        self.assertNotIn("sudo ", calls)
        for args in [("clean", "phone"), ("update", "unknown"), ("build", "bad;name"),
                     ("build", "mjolnir", "extra"), ("--on-host", "mjolnir", "build")]:
            self.call(*args, code=2)
        self.assertEqual(calls, (self.local / "calls").read_text())

    def test_wrong_branch_or_local_lock_changes_stop_the_update(self):
        self.call("update", BRANCH="other", code=1)
        (self.local / "Matrix/changed").touch()
        self.call("update", code=1)
        calls = (self.local / "calls").read_text()
        self.assertNotIn("git push", calls)
        self.assertNotIn("flake update", calls)


if __name__ == "__main__":
    unittest.main()
