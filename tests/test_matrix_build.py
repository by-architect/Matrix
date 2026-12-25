"""Real Matrix worker, tmux, file locking and tail, with no live hosts or Git writes."""
import fcntl
import json
import os
from pathlib import Path
import pty
import runpy
import select
import shlex
import shutil
import subprocess as sp
import tempfile
import time
import unittest
import zipfile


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
TIMERS = """
let
  timer = host: let
    file = import (../../../hosts + "/${host}/default.nix");
    settings = (file (builtins.mapAttrs (_: _: null) (builtins.functionArgs file))).services.matrix;
    module = import ./. {
      config.networking.hostName = host;
      config.services.matrix.cleanAbovePercent = settings.cleanAbovePercent;
      config.services.matrix.logger.enable = false;
      config.services.matrix.securityUpdates = {
        inherit (settings.securityUpdates) enable;
        calendar = module.options.services.matrix.securityUpdates.calendar.default;
      };
      lib = {
        mkOption = opt: opt;
        mkMerge = sections: let
          units = kind: builtins.foldl' (all: section:
            all // (section.systemd.user.${kind} or {})) {} sections;
        in { systemd.user = { services = units "services"; timers = units "timers"; }; };
        mkIf = enabled: body: if enabled then body else {};
        getExe = app: "/bin/" + app.name;
      };
      pkgs.coreutils = "/coreutils";
      pkgs.writeShellApplication = app: app;
    };
  in module.config.systemd.user;
in builtins.mapAttrs (host: _: timer host) (import ../../helpers/host-data.nix {})
"""
PREAMBLE = r"""
set -euo pipefail
BUILD_TARGETS="$FIXTURE/targets"
BUILD_WORKER="$FIXTURE/bin/worker"
export MATRIX_SYSTEM_JOB="$HOME/system-job"
export MATRIX_RUNNING_LOCK="$HOME/running.lock"
export MATRIX_SECURITY_CHECK="$FIXTURE/bin/security-check"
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
  systemctl)
    [[ $* == "is-active --quiet docker.service" && ${DOCKER_RUNNING:-1} == 1 ]]
    ;;
  docker)
    [[ $DOCKER_HOST == unix:///run/docker.sock && $BUILDX_BUILDER == default ]]
    [[ -z ${DOCKER_CONTEXT:-} && -z ${DOCKER_CONFIG:-} && -z ${BUILDKIT_HOST:-} ]]
    if [[ $1 == "${PRUNE_FAIL:-}" ]]; then exit 1; fi
    echo "reclaimed $1 space"
    ;;
  findmnt)
    [[ $* == "--json --list --nofsroot --output SOURCE,TARGET" ]]
    cat "$FIXTURE/mounts"
    ;;
  df)
    [[ $* == "--output=pcent -- /" ]] || exit 92
    printf 'Use%%\n %s%%\n' "$DISK_PERCENT"
    exit "${DF_RC:-0}"
    ;;
  logger)
    [[ $* == --journald ]]
    cat >> "$HOME/announcements"
    ;;
  pmc)
    [[ $1 == limited ]]
    shift
    exec "$@"
    ;;
  git)
    if [[ $1 == clone && $2 == --quiet ]]; then
      [[ $* == "clone --quiet --shared --branch main -- $HOME/Matrix "* ]]
      cp -R "$HOME/Matrix" "${!#}"
      exit
    fi
    if [[ $1 == clone ]]; then
      [[ $* == "clone --branch main -- $MATRIX_BUILD_REPO $HOME/Matrix" ]]
      cp -R "$FIXTURE/source" "$HOME/Matrix"
      exit
    fi
    [[ $PWD == "$HOME/Matrix" || $PWD == "$TMPDIR/"*/Matrix ]]
    case "$1" in
      branch) echo "${BRANCH:-main}" ;;
      -c)
        [[ $* == "-c submodule.recurse=false pull --ff-only${MATRIX_BUILD_REPO:+ $MATRIX_BUILD_REPO main}" ]]
        if [[ -e $HOME/pushed ]]; then
          cp "$HOME/pushed" flake.lock
          echo "${RACE:-new}" > revision
        fi
        ;;
      status) echo "${DIRTY:-}" ;;
      config) [[ $2 == --get && $3 == branch.main.remote ]]; echo origin ;;
      remote) [[ $* == "remote get-url --push origin" ]]; echo https://example.invalid/Matrix ;;
      rev-parse)
        if [[ $2 == FETCH_HEAD ]]; then echo "${FETCHED:-old}"
        elif [[ -e revision ]]; then cat revision
        else echo old; fi
        ;;
      diff) [[ ! -f changed ]] ;;
      commit)
        if [[ $PWD == "$HOME/Matrix" ]]; then
          [[ $* == 'commit --only -m Update flake inputs -- flake.lock' ]]
        else
          [[ $* == 'commit --only -m Update Nixpkgs for security fixes -- flake.lock' ]]
          echo new > revision
        fi
        ;;
      push)
        if [[ $PWD != "$HOME/Matrix" && ${PUSH_RC:-0} == 0 ]]; then cp flake.lock "$HOME/pushed"; fi
        exit "${PUSH_RC:-0}"
        ;;
      *) exit 92 ;;
    esac
    ;;
  curl)
    if [[ -n ${OFFLINE:-} ]]; then exit 7; fi
    case "${!#}" in
      https://api.github.com/repos/CVEProject/cvelistV5/releases/latest) echo '{"tag_name":"cve_2026-12-01_1200Z"}' ;;
      https://github.com/CVEProject/cvelistV5/releases/download/*) cat "$FIXTURE/feed.zip" ;;
      *) exit 94 ;;
    esac
    ;;
  vulnix)
    [[ $1 == --closure && $2 == --json ]]
    if [[ $3 == "$HOME/current-system" ]]; then
      cat "$FIXTURE/before"
      exit "${SCAN_RC:-2}"
    fi
    cat "$FIXTURE/after"
    exit "${VERIFY_RC:-0}"
    ;;
  nix)
    if [[ $1 == path-info ]]; then
      version=1.0
      if [[ ${!#} != "$HOME/current-system" ]]; then version=${VERSION:-2.0}; fi
      drv="$(printf '%s/%032d-sample-%s.drv' "$FIXTURE" 0 "$version")"
      library="$(printf '%s/%032d-libfoo-%s.drv' "$FIXTURE" 0 "$version")"
      touch "$drv" "$library"
      printf '{"/nix/store/out":{"deriver":"%s"},"/nix/store/lib":{"deriver":"%s"}}\n' "$drv" "$library"
      exit
    fi
    if [[ $PWD == "$TMPDIR/"*/Matrix ]]; then
      case "$1" in
        flake)
          [[ $* == 'flake update nixpkgs nixpkgs-unstable' ]]
          if ! cmp -s flake.lock "$FIXTURE/candidate"; then
            cp "$FIXTURE/candidate" flake.lock
            touch changed
          fi
          ;;
        build)
          [[ $* == "build --impure --no-update-lock-file --out-link $5 $PWD#nixosConfigurations.$CURRENT_HOST.config.system.build.toplevel" ]]
          mkdir -p "$5/etc"
          printf 'VERSION_ID="%s"\n' "${RELEASE:-26.05}" > "$5/etc/os-release"
          exit "${BUILD_RC:-0}"
          ;;
        *) exit 95 ;;
      esac
      exit 0
    fi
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
            cls.timers = json.loads(sp.check_output([*nix, "--json", "-E", TIMERS], cwd=MODULE,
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
        for name in ("ssh sudo git pmc nix nx-vault nixos-rebuild nix-collect-garbage nix-env "
                     "curl vulnix logger systemctl findmnt df").split():
            (bin_dir / name).symlink_to("stub")
        self.mounts()
        (self.root / "tmp").mkdir()
        self.env = dict(PATH=f"{bin_dir}:{os.environ['PATH']}", FIXTURE=str(self.root), TMPDIR=str(self.root / "tmp"),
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

    def mounts(self, *extra):
        mounts = [dict(source="/dev/system", target="/")]
        mounts.extend(dict(source=source, target=str(path)) for source, path in extra)
        (self.root / "mounts").write_text(json.dumps(dict(filesystems=mounts)))

    def auto_clean(self, home, used, code=0, **env):
        service = self.timers[home.name]["services"]["matrix-auto-clean"]
        script = service["script"].replace("/bin/matrix", '"$FIXTURE/bin/matrix"')
        result = sp.run(["bash", "-c", script], cwd=self.root, stdin=sp.DEVNULL,
                        env=dict(self.env, HOME=str(home), CURRENT_HOST=home.name, XDG_RUNTIME_DIR=str(home),
                                 DISK_PERCENT=str(used), **env),
                        stdout=sp.PIPE, stderr=sp.STDOUT, text=True, timeout=6)
        self.assertEqual(result.returncode, code, result.stdout)
        return result.stdout

    def test_mjolnir_shell_commands_use_the_local_launcher(self):
        launcher = self.root / "bin/shell-launcher"
        launcher.write_text('#!/usr/bin/env bash\nprintf "%s\\n" "$CURRENT_HOST" "$@"\n')
        launcher.chmod(0o700)
        env = dict(CURRENT_HOST=self.remote.name, HOME=str(self.remote), SHELL_CLI=str(launcher))
        for group in ("shell", "shells"):
            for args in (["list"], ["planner", "planner", "status"],
                         ["project-manager", "matrix", "tasks", "list", "--text", "Two words"]):
                self.assertEqual(self.call(group, *args, **env).splitlines(), ["mjolnir", *args])
            self.assertEqual(self.call("help", group, **env).splitlines(), ["mjolnir", "--help"])

    def security_fixture(self, early=None):
        check = self.root / "bin/security-check"
        source = (MODULE / "security-check.py").read_text()
        check.write_text("#!/usr/bin/env python3\n" + source.replace(
            'Path("/run/current-system")', 'Path.home() / "current-system"'))
        check.chmod(0o700)
        for home in (self.local, self.remote):
            (home / "current-system/etc").mkdir(parents=True)
            (home / "current-system/etc/os-release").write_text('VERSION_ID="26.05"\n')
            pins = json.loads((ROOT / "flake.lock").read_text())
            pins["nodes"]["nixpkgs"]["original"]["ref"] = "nixos-26.05"
            pins["nodes"]["nixpkgs"]["locked"]["rev"] = "old"
            (home / "running.lock").write_text(json.dumps(pins))
            (home / "Matrix/flake.lock").write_text(json.dumps(pins))
            pins["nodes"]["nixpkgs"]["locked"]["rev"] = "new"
            (self.root / "candidate").write_text(json.dumps(pins))
        (self.root / "before").write_text(json.dumps([dict(
            pname="sample", version="1.0", affected_by=["CVE-2026-10000"])]))
        (self.root / "after").write_text("[]")
        self.write_feed(early)

    def write_feed(self, early):
        with zipfile.ZipFile(self.root / "feed.zip", "w") as feed:
            if early:
                feed.writestr("deltaCves/CVE-2026-22222.json", json.dumps(dict(
                    cveMetadata=dict(cveId="CVE-2026-22222", state="PUBLISHED"),
                    containers=dict(cna=dict(affected=[early])))))

    def test_each_timer_runs_the_same_command_as_the_main_user(self):
        for host, user in self.users.items():
            with self.subTest(host=host):
                units = self.timers[host]
                timer = units["timers"]["matrix-security-update"]
                service = units["services"]["matrix-security-update"]
                for unit in (timer, service):
                    self.assertEqual(unit["unitConfig"]["ConditionUser"], user)
                self.assertTrue(timer["timerConfig"]["Persistent"])
                self.assertEqual(timer["timerConfig"]["OnCalendar"], "*-*-* *:40:00")
                self.assertIn("timers.target", timer["wantedBy"])
                self.assertEqual(service["serviceConfig"]["ExecStart"], "/bin/matrix security-update")
                self.assertIn(f"/etc/profiles/per-user/{user}", service["path"])
                self.assertIn("/run/wrappers", service["path"])
                self.assertFalse(service["restartIfChanged"])

    def test_auto_clean_runs_locally_once_above_94_until_the_disk_recovers(self):
        for host, user in self.users.items():
            with self.subTest(host=host):
                home = self.root / host
                timer = self.timers[host]["timers"]["matrix-auto-clean"]
                service = self.timers[host]["services"]["matrix-auto-clean"]
                for unit in (timer, service):
                    self.assertEqual(unit["unitConfig"]["ConditionUser"], user)
                self.assertIn("timers.target", timer["wantedBy"])
                self.assertEqual(timer["timerConfig"]["OnUnitInactiveSec"], "1min")
                self.assertIn("/run/wrappers", service["path"])
                self.assertIn("/run/current-system/sw", service["path"])
                self.assertEqual(service["serviceConfig"]["SuccessExitStatus"], "75")

                trash = home / ".local/share/Trash/files/example"
                trash.parent.mkdir(parents=True)
                trash.touch()
                calls = home / "calls"
                self.auto_clean(home, 93)
                self.auto_clean(home, 94)
                self.assertNotIn("sudo ", calls.read_text())
                self.assertTrue(trash.exists())
                self.auto_clean(home, 95)
                self.assertFalse(trash.exists())
                self.auto_clean(home, 100)
                self.assertEqual(calls.read_text().count(f"sudo -n {home}/system-job clean"), 1)
                self.auto_clean(home, 94)
                self.auto_clean(home, 95)
                self.assertEqual(calls.read_text().count(f"sudo -n {home}/system-job clean"), 2)
                self.assertNotIn("ssh ", calls.read_text())

    def test_auto_clean_rejects_bad_readings_and_retries_failed_jobs(self):
        self.auto_clean(self.local, "-", code=1)
        self.auto_clean(self.local, 999, code=1)
        self.auto_clean(self.local, 99, DF_RC="1", code=1)
        calls = self.local / "calls"
        self.assertNotIn("sudo ", calls.read_text())
        self.auto_clean(self.local, 99, DENY_SUDO="1", code=1)
        self.auto_clean(self.local, 99)
        self.assertEqual(calls.read_text().count("sudo -n "), 2)
        self.assertEqual(calls.read_text().count("nix-collect-garbage -d"), 2)

    def test_security_check_no_matches_or_bad_report_does_not_touch_checkout(self):
        self.security_fixture()
        self.call("build")
        directory = self.local / ".local/state/matrix/builds"
        build, = directory.glob("build-*.log")
        (self.local / "calls").write_text("")
        for report, rc, code in [("[]", "0", 0), ("", "2", 1), ("[]", "2", 1),
                                 ('[{"affected_by": []}]', "2", 1)]:
            (self.root / "before").write_text(report)
            self.call("security-update", SCAN_RC=rc, code=code)
        calls = (self.local / "calls").read_text()
        for unwanted in ["git ", "nix flake", "nx-vault", "sudo "]:
            self.assertNotIn(unwanted, calls)
        self.assertTrue(build.exists())
        self.assertEqual(len(list(directory.glob("security-*.log"))), 3)
        self.assertEqual(list((self.root / "tmp").iterdir()), [])

    def test_early_report_updates_only_an_affected_version(self):
        product = dict(product="sample", defaultStatus="unaffected", versions=[dict(
            version="1.0", status="affected", versionType="semver", lessThan="1.2")])
        self.security_fixture(product)
        (self.root / "before").write_text("[]")
        output = self.call("security-update", SCAN_RC="0", VERSION="1.10")
        self.assertIn("sample 1.0 -> 1.10  CVE-2026-22222", output)
        calls = (self.local / "calls").read_text()
        self.assertIn("git push https://example.invalid/Matrix main", calls)
        self.assertEqual(calls.count("nixos-rebuild switch"), 1)
        self.assertEqual((self.local / "Matrix/flake.lock").read_bytes(), (self.root / "candidate").read_bytes())
        self.assertIn("MATRIX_NAME=sample\n", (self.local / "announcements").read_text())

    def test_security_update_never_crosses_a_release(self):
        self.security_fixture()
        # A new release on main, even with a consistent, already updated lock.
        lock = self.local / "Matrix/flake.lock"
        pins = json.loads(lock.read_text())
        pins["nodes"]["nixpkgs"]["original"]["ref"] = "nixos-26.11"
        lock.write_text(json.dumps(pins))
        self.assertIn("manual", self.call("security-update", code=1))
        calls = self.local / "calls"
        self.assertNotIn("nix flake update", calls.read_text())
        # A changed system output despite unchanged input names.
        lock.write_bytes((self.local / "running.lock").read_bytes())
        self.assertIn("manual", self.call("security-update", RELEASE="26.11", code=1))
        for unwanted in ["git commit", "git push", "sudo ", "logger "]:
            self.assertNotIn(unwanted, calls.read_text())

    def test_early_report_does_not_approve_a_downgrade(self):
        product = dict(product="sample", defaultStatus="unaffected", versions=[dict(
            version="1.0", status="affected", versionType="semver", lessThan="1.2")])
        self.security_fixture(product)
        (self.root / "before").write_text("[]")
        output = self.call("security-update", SCAN_RC="0", VERSION="0.9")
        self.assertIn("No matching security fixes", output)
        self.assertNotIn("git push", (self.local / "calls").read_text())

    def test_early_reports_skip_ambiguous_ranges_and_honor_withdrawals(self):
        read_delta = runpy.run_path(str(MODULE / "security-check.py"))["read_delta"]
        version = dict(version="1.0", status="affected", versionType="semver", lessThan="1.2")
        product = dict(product="sample", defaultStatus="unaffected", versions=[version])
        self.write_feed(product)
        feed = self.root / "feed.zip"
        records = {}
        read_delta(feed.read_bytes(), records, 10)
        self.assertEqual(records, {"CVE-2026-22222": [10, [["sample", "1.0", "1.2"]]]})
        for other in [dict(product, platforms=["Windows"]), dict(product, defaultStatus="unknown"),
                      dict(product, versions=[dict(version, changes=[dict(at="1.1", status="unaffected")])]),
                      dict(product, versions=[dict(version, lessThan="*")])]:
            self.write_feed(other)
            read_delta(feed.read_bytes(), records, 20)
            self.assertEqual(records, {})
        self.write_feed(product)
        read_delta(feed.read_bytes(), records, 30)
        with zipfile.ZipFile(feed, "w") as archive:
            archive.writestr("deltaCves/CVE-2026-22222.json", json.dumps(dict(
                cveMetadata=dict(cveId="CVE-2026-22222", state="REJECTED"))))
        read_delta(feed.read_bytes(), records, 40)
        self.assertEqual(records, {})

    def test_security_update_skips_unfixed_and_unchanged_candidates(self):
        self.security_fixture()
        after = self.root / "after"
        after.write_text((self.root / "before").read_text().replace("1.0", "2.0"))
        self.assertIn("No matching security fixes", self.call("security-update", VERIFY_RC="2"))
        self.assertIn("Waiting for changes", self.call("security-update", VERIFY_RC="2"))
        (self.root / "candidate").write_bytes((self.local / "running.lock").read_bytes())
        self.assertIn("Already running", self.call("security-update"))
        calls = (self.local / "calls").read_text()
        self.assertEqual(calls.count("pmc limited nix build"), 1)
        self.assertNotIn("git commit", calls)
        self.assertNotIn("git push", calls)
        self.assertNotIn("sudo ", calls)
        self.assertFalse((self.local / "announcements").exists())

    def test_security_update_requires_successful_scan_build_and_clean_main(self):
        self.security_fixture()
        self.call("security-update", code=1, DIRTY=" M flake.lock")
        self.call("security-update", code=1, FETCHED="not-local")
        self.call("security-update", code=18, BUILD_RC="18")
        self.call("security-update", code=1, VERIFY_RC="2")
        (self.root / "candidate").write_text('{"nodes":{ "other":{} }}')
        self.call("security-update", code=1)
        calls = (self.local / "calls").read_text()
        self.assertEqual(calls.count("pmc limited nix build"), 2)
        for unwanted in ["git commit", "git push", "sudo "]:
            self.assertNotIn(unwanted, calls)
        self.assertEqual(list((self.root / "tmp").iterdir()), [])

    def test_security_update_rejects_new_problems_or_missing_evidence(self):
        self.security_fixture()
        (self.root / "after").write_text((self.root / "before").read_text().replace("10000", "33333"))
        self.assertIn("introduces new", self.call("security-update", VERIFY_RC="2"))
        (self.root / "after").write_text("[]")
        (self.root / "candidate").write_text((self.root / "candidate").read_text().replace("new", "next"))
        self.assertIn("No matching security fixes", self.call("security-update", VERSION="1.0"))
        self.assertNotIn("git push", (self.local / "calls").read_text())

    def test_security_update_applies_existing_fix_and_does_not_republish(self):
        self.security_fixture()
        before = self.root / "before"
        findings = json.loads(before.read_text())
        findings[0]["affected_by"].append("CVE-2026-22222")
        findings.append(dict(pname="other", version="1.0", affected_by=["CVE-2026-33333"]))
        findings.append(dict(pname="libfoo", version="1.0", affected_by=["CVE-2026-44444"]))
        before.write_text(json.dumps(findings))
        (self.remote / "Matrix/flake.lock").write_bytes((self.root / "candidate").read_bytes())
        self.call("security-update", "mjolnir", OFFLINE="yes")
        calls = (self.remote / "calls").read_text()
        self.assertNotIn("git commit", calls)
        self.assertNotIn("git push", calls)
        self.assertIn("nixos-rebuild switch", calls)
        self.assertLess(calls.index("logger --journald"), calls.index("nixos-rebuild switch"))
        event = (self.remote / "announcements").read_text()
        self.assertIn("MATRIX_HOST=mjolnir\n", event)
        self.assertIn("MATRIX_NAME=libfoo, sample\n", event)
        self.assertNotIn("other", event)

    def test_security_push_failure_or_changed_main_prevents_switch(self):
        self.security_fixture()
        self.call("security-update", PUSH_RC="34", code=34)
        self.assertEqual((self.local / "Matrix/flake.lock").read_bytes(), (self.local / "running.lock").read_bytes())
        self.assertIn("Main changed", self.call("security-update", RACE="someone-else", code=1))
        self.assertNotIn("sudo ", (self.local / "calls").read_text())
        self.assertFalse((self.local / "announcements").exists())

    def test_manual_build_and_update_follow_automatic_job_and_return_its_status(self):
        self.security_fixture()
        hold = self.local / "hold"
        hold.touch()
        env = dict(self.env, REBUILD_RC="17", MATRIX_BUILD_REPO="https://example.invalid/main")
        def start(action):
            return self.enterContext(sp.Popen(
                ["matrix", action], cwd=self.root, env=env, stdin=sp.DEVNULL,
                stdout=sp.PIPE, stderr=sp.STDOUT, text=True))
        first = start("security-update")
        calls = self.local / "calls"
        try:
            for _ in range(100):
                if calls.exists() and "nixos-rebuild switch" in calls.read_text():
                    break
                time.sleep(0.04)
            else:
                self.fail(first.communicate(timeout=2)[0])
            watchers = [start(action) for action in ("build", "update")]
            for watcher in watchers:
                # Wait for the join before releasing the worker. A readline
                # here can buffer the log and hide it from communicate().
                self.assertTrue(select.select([watcher.stdout], [], [], 5)[0])
        finally:
            hold.unlink()
        for viewer in [first, *watchers]:
            output = viewer.communicate(timeout=5)[0]
            if viewer is not first:
                self.assertIn("already working", output)
            self.assertIn("CVE-2026-10000", output)
            self.assertIn("Starting security update on nebuchadnezzar for sample", output)
            self.assertIn("switch complete", output)
            self.assertEqual(viewer.returncode, 17, output)
        commands = calls.read_text()
        self.assertEqual(commands.count("pmc limited nix flake update"), 1)
        self.assertIn("git push https://example.invalid/main main", commands)
        self.assertEqual(commands.count("nixos-rebuild switch"), 1)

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
        (self.root / "bin/docker").symlink_to("stub")
        for home in (self.local, self.remote):
            (home / ".local/share/Trash/files").mkdir(parents=True)
            (home / ".local/share/Trash/files/keep").touch()
        self.call("update", "mjolnir", tty=True)
        output = self.call("clean", "mjolnir", tty=True, DOCKER_HOST="ssh://example.invalid",
                           DOCKER_CONTEXT="other", DOCKER_CONFIG="/other", BUILDX_BUILDER="other",
                           BUILDKIT_HOST="tcp://example.invalid:1234")
        self.assertIn("reclaimed image space", output)
        self.assertIn("reclaimed builder space", output)
        calls = (self.remote / "calls").read_text().splitlines()
        self.assertEqual([line for line in calls if line.startswith("sudo ")],
                         [f"sudo -n {self.remote}/system-job {action}" for action in ("switch", "clean")])
        self.assertEqual([line for line in calls if line.startswith("docker ")],
                         ["docker image prune --force", "docker builder prune --force"])
        self.assertIn("nix-env --delete-generations +5 --profile /nix/var/nix/profiles/system", calls)
        self.assertEqual(calls.count("nix-collect-garbage -d"), 2)
        self.assertNotIn("sudo ", (self.local / "calls").read_text())
        self.assertNotIn("docker ", (self.local / "calls").read_text())
        for home in (self.local, self.remote):
            self.assertTrue((home / ".local/share/Trash/files/keep").exists())

    def test_clean_skips_stopped_docker_and_continues_after_prune_errors(self):
        (self.root / "bin/docker").symlink_to("stub")
        self.call("clean", DOCKER_RUNNING="0")
        calls = self.local / "calls"
        self.assertNotIn("docker ", calls.read_text())
        output = self.call("clean", PRUNE_FAIL="image")
        self.assertIn("Docker image cleanup failed", output)
        self.assertIn("reclaimed builder space", output)
        self.assertEqual(calls.read_text().count("nix-collect-garbage -d"), 4)

    def test_clean_empties_home_trash_without_following_links_or_visiting_drives(self):
        trash = self.local / ".local/share/Trash"
        drive = self.local / "external drive"
        external = drive / f".Trash-{os.getuid()}/files"
        external.mkdir(parents=True)
        (external / "keep").touch()
        self.mounts(("/dev/system", self.local), ("/dev/other", drive))
        (trash / "files/a folder").mkdir(parents=True)
        (trash / "files/a folder/.hidden").touch()
        (trash / "files/link").symlink_to(external)
        (trash / "info").mkdir()
        (trash / "info/.hidden.trashinfo").touch()
        output = self.call("clean")
        self.assertIn("Permanently emptying the home Trash", output)
        for folder in ("files", "info"):
            self.assertEqual(list((trash / folder).iterdir()), [])
        self.assertTrue((external / "keep").exists())
        self.assertNotIn("systemctl ", (self.local / "calls").read_text())

    def test_clean_skips_redirected_trash_and_mounts_even_on_the_same_disk(self):
        data = self.local / "my data"
        trash = data / "Trash"
        files = trash / "files"
        files.mkdir(parents=True)
        (files / "keep").touch()
        for source, path in [("/dev/other", self.local), ("/dev/other", data),
                             ("/dev/system", files), ("/dev/system", files / "keep")]:
            with self.subTest(path=path):
                self.mounts((source, path))
                self.assertIn("Skipping Trash", self.call("clean", XDG_DATA_HOME=str(data)))
                self.assertTrue((files / "keep").exists())
        self.mounts()
        self.assertIn("Skipping Trash", self.call("clean", XDG_DATA_HOME=str(self.root)))
        (trash / "info").symlink_to(files)
        self.assertIn("Skipping Trash", self.call("clean", XDG_DATA_HOME=str(data)))
        self.assertTrue((files / "keep").exists())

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
        self.assertTrue(select.select([second.stdout], [], [], 5)[0])
        hold.unlink()
        out = second.communicate(timeout=5)[0]
        self.assertIn("already working", out)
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
            # The timer skips this tick so it can recheck usage after the build.
            self.assertIn("Deferring", self.auto_clean(self.local, 95, code=75))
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
        self.auto_clean(self.local, 95)
        self.assertIn("nix-collect-garbage", (self.local / "calls").read_text())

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
