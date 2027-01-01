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
write_sample_vault = runpy.run_path(str(ROOT / "tests/sample_vault.py"))["write_sample_vault"]
MODULE = ROOT / "matrix/system/matrix"
TRUNCATED = "cannot read file from tarball: Truncated tar archive detected while reading data"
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
    module = import ./. {
      config.networking.hostName = host;
      config.services.matrix.cleanAbovePercent = 94;
      config.services.matrix.logger.enable = false;
      config.services.matrix.securityUpdates = {
        enable = module.options.services.matrix.securityUpdates.enable.default;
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
SHELL_CLI="${SHELL_CLI:-}"
export MATRIX_SYSTEM_JOB="$HOME/system-job"
export MATRIX_RUNNING_LOCK="$HOME/running.lock"
export MATRIX_BUILD_LOCK="$HOME/run.lock" MATRIX_MIN_BUILD_GIB=15
export MATRIX_SECURITY_CHECK="$FIXTURE/bin/security-check"
help_wanted() { return 1; }
C_ERROR="${RED:-}" C_RESET="${RED:+<}"
fail() { echo "$*" >&2; }
"""
STUB = r"""
set -eu
tool=${0##*/}
if [[ $tool != runuser ]]; then echo "$tool $*" >> "$HOME/calls"; fi
pause() {
  for _ in {1..200}; do
    [[ -e "$HOME/$1" ]] || break
    sleep 0.05
  done
}
case "$tool" in
  adb)
    case "$*" in
      "-d get-serialno") echo "${USB_SERIAL:-example-usb}"; exit "${USB_RC:-0}" ;;
      "-s example-usb get-state") echo "${USB_STATE:-device}" ;;
      *) exit 93 ;;
    esac
    ;;
  ssh)
    if [[ ${!#} == *" clean --openshell" ]]; then [[ $1 == -t ]]; else [[ $1 == -nT ]]; fi
    [[ "$*" == *"BatchMode=yes"* ]]
    [[ "$*" == *"-p 2222 sam@192.0.2.1 matrix --on-host mjolnir "* ]]
    export CURRENT_HOST=mjolnir HOME="$FIXTURE/mjolnir"
    read -ra cmd <<< "${!#}"
    exec "${cmd[@]}"
    ;;
  sudo)
    [[ $# == 3 && $1 == -n && $2 == "$HOME/system-job" && ! -t 0 ]]
    [[ $3 =~ ^(build|switch|prepare|clean(-deep|-preview|-preview-deep|-report)?)$ ]]
    if [[ -n ${DENY_SUDO:-} ]]; then echo "permission denied" >&2; exit 1; fi
    shift
    exec "$@"
    ;;
  systemctl)
    if [[ $1 == list-jobs ]]; then
      echo "12 docker-matrix-server-openshell.service start running"
      echo "13 multi-user.target start waiting"
      exit
    fi
    if [[ $* == "start matrix-project-shell-image.service" ]]; then
      [[ ${IMPORT_RC:-0} == 0 ]]
      exit
    fi
    if [[ $* == "show -p Result --value matrix-project-shell-image.service" ]]; then
      echo "${IMPORT_RESULT:-exit-code}"
      exit
    fi
    if [[ $* == "show -p ExecMainStatus --value matrix-project-shell-image.service" ]]; then
      echo "$IMPORT_RC"
      exit
    fi
    if [[ $* == "show --property=ActiveState --value nixos-rebuild-switch-to-configuration.service" ]]; then
      echo "${SWITCH_STATE:-inactive}"
      exit "${SHOW_RC:-0}"
    fi
    [[ $* == "is-active --quiet docker.service" && ${DOCKER_RUNNING:-1} == 1 ]]
    ;;
  runuser)
    [[ $1 == -u && $3 == -- ]]
    case "$HOME:$2" in
      */mjolnir:server|*/nebuchadnezzar:laptop|*/osiris:public) ;;
      *) exit 90 ;;
    esac
    shift 3
    exec "$@"
    ;;
  docker)
    [[ $DOCKER_HOST == unix:///run/docker.sock && $BUILDX_BUILDER == default ]]
    [[ -z ${DOCKER_CONTEXT:-} && -z ${DOCKER_CONFIG:-} && -z ${BUILDKIT_HOST:-} ]]
    if [[ $1 == "${PRUNE_FAIL:-}" ]]; then exit 1; fi
    case "$1 $2" in
      "image ls")
        if [[ $* == *"dangling=true"* ]]; then echo 'untagged <none>:<none> 8MB'
        else printf '%s\n' "${DOCKER_IMAGES:-}"; fi ;;
      "container ls") [[ $* == 'container ls --all --quiet' ]]; printf 'running\nstopped\n' ;;
      "container inspect")
        [[ $* == 'container inspect --format {{.Image}} running stopped' ]]
        printf 'active\nstale-container\n' ;;
      "image prune"|"builder prune") echo "reclaimed $1 space" ;;
      "system df")
        if [[ $# == 2 ]]; then
          echo "Images 1GB, Build Cache 6GB"
        else
          [[ $3 == --verbose && $4 == --format && $5 == *".LastUsedAt .CreatedAt"* && $TZ == UTC ]]
          old="$(date -u -d '169 hours ago' '+%F %T +0000 UTC')"
          recent="$(date -u -d '167 hours ago' '+%F %T +0000 UTC')"
          printf '%s\n' "old-cache|3GB|false|false|regular|$old" "recent-cache|1GB|false|false|regular|$recent" \
              "busy-cache|5GB|true|false|regular|$old" "shared-cache|6GB|false|true|regular|$old" \
              "internal-cache|1GB|false|false|internal|$old" "frontend-cache|1GB|false|false|frontend|$old"
        fi ;;
      *) exit 93 ;;
    esac
    ;;
  findmnt)
    [[ $* == "--json --list --nofsroot --output SOURCE,TARGET" ]]
    cat "$FIXTURE/mounts"
    ;;
  df)
    if [[ $* == "-h -- /" ]]; then echo "10G /"; exit; fi
    if [[ $* == "-k --output=avail -- /nix/store" || $* == "-k --output=avail -- /tmp" ]]; then
      space="${NIX_FREE:-33554432}"
      if [[ $4 == /tmp ]]; then space="${TMP_FREE:-33554432}"; fi
      if [[ -e $HOME/collected ]]; then space="${AFTER_FREE:-$space}"; fi
      printf 'Avail\n %s\n' "$space"
      exit
    fi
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
        if [[ $3 == fetch ]]; then
          [[ $* == "-c submodule.recurse=false fetch${MATRIX_BUILD_REPO:+ $MATRIX_BUILD_REPO main}" ]]
          exit
        fi
        target='@{upstream}'
        if [[ -n ${MATRIX_BUILD_REPO:-} ]]; then target=FETCH_HEAD; fi
        [[ $* == "-c submodule.recurse=false merge --ff-only $target" ]]
        pause hold-merge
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
      -C) [[ $* == "-C $HOME/Matrix restore --source=HEAD --staged --worktree -- flake.lock" ]]; rm -f changed ;;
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
    if [[ $1 == flake && -s $HOME/flake-errors ]]; then
      read -r code message < "$HOME/flake-errors"
      sed -i '1d' "$HOME/flake-errors"
      echo "       error: $message" >&2
      exit "$code"
    fi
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
          if [[ $4 == --dry-run ]]; then
            [[ $* == "build --impure --no-update-lock-file --dry-run --no-link --log-format internal-json --json $PWD#nixosConfigurations.$CURRENT_HOST.config.system.build.toplevel" ]]
            cat "$FIXTURE/plan" >&2
            echo '[{"outputs":{"out":"/nix/store/system"}}]'
            if [[ -n ${BUSY_AFTER_PLAN:-} ]]; then
              echo "some avg10=60.00" > "$FIXTURE/proc/pressure/cpu"
            fi
            exit "${PLAN_RC:-0}"
          fi
          [[ $* == "build --impure --no-update-lock-file --out-link $5 $PWD#nixosConfigurations.$CURRENT_HOST.config.system.build.toplevel" ]]
          mkdir -p "$HOME/new-system/etc"
          ln -s "$HOME/new-system" "$5"
          printf 'VERSION_ID="%s"\n' "${RELEASE:-26.05}" > "$5/etc/os-release"
          exit "${BUILD_RC:-0}"
          ;;
        *) exit 95 ;;
      esac
      exit 0
    fi
    [[ $PWD == "$HOME/Matrix" ]]
    if [[ $* == 'flake update' && -z ${NO_CHANGES:-} ]]; then touch changed; fi
    pause hold-update
    if [[ $* == run* ]]; then
      pause hold-phone-build
      if [[ -n ${BEFORE_SEND_RC:-} ]]; then exit "$BEFORE_SEND_RC"; fi
      echo "== Sending it to the phone"
      pause hold-phone
      exit "${PHONE_RC:-0}"
    fi
    ;;
  nx-vault)
    [[ $(cat "$NX_VAULT_TOOL") == fixture && $MATRIX_CONFIG_REPO == "$HOME/Matrix" ]]
    echo "sync-config $MATRIX_CONFIG_BUILD_HOST" >> "$HOME/calls"
    exit "${CONFIG_RC:-0}"
    ;;
  nixos-rebuild)
    if [[ $1 == build ]]; then
      [[ $* == "build --flake $HOME/Matrix#$CURRENT_HOST --impure" && $PWD == "$HOME/run" ]]
      echo "building $CURRENT_HOST"
      pause hold-build
      if [[ -n ${SYSTEM_BUILD_RC:-} ]]; then exit "$SYSTEM_BUILD_RC"; fi
      mkdir -p "$HOME/new-system"
      ln -s "$HOME/new-system" result
      exit
    fi
    [[ $* == "switch --store-path $HOME/new-system" && ${NIXOS_REBUILD_NO_SYSTEMD_RUN:-} == 1 ]]
    switch-to-configuration switch
    ;;
  switch-to-configuration)
    # NixOS takes this lock in a child process, after changing the profile.
    exec 5>>"$HOME/switch-to-configuration.lock"
    flock -n 5
    echo "activation running"
    pause hold
    if [[ -n ${ACTIVATE_TRIAL:-} ]]; then
      mv "$HOME/current-system" "$HOME/previous-system"
      ln -s "$HOME/new-system" "$HOME/current-system"
    fi
    echo "switch complete"
    exit "${REBUILD_RC:-0}"
    ;;
  nix-collect-garbage)
    if [[ ${1:-} == --dry-run ]]; then echo "2 store paths would be freed"; fi
    pause hold-clean
    if [[ $# == 0 ]]; then touch "$HOME/collected"; fi
    ;;
  nix-store) [[ $* == --optimise ]] ;;
  systemd-tmpfiles)
    if [[ $* == "--dry-run --clean" ]]; then echo "Would remove /tmp/expired"
    else [[ $* == --clean ]]; fi ;;
  journalctl)
    if [[ ${!#} == matrix-project-shell-image.service ]]; then
      echo "failed commit on ref: commit failed: lease does not exist: not found"
    elif [[ $* == --disk-usage ]]; then echo "Journals occupy 2G."
    else [[ $* == --vacuum-time=14d || $* == --vacuum-size=1G ]]; fi ;;
  du) echo "4G ${*:3}" ;;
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
            write_sample_vault(vault, {
                f"host-{host}": {"user": user, "public": host == "osiris"}
                for host, user in cls.users.items()
            })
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
            script = script.replace("/run/matrix-build", str(home / "run"))
            script = script.replace("/run/matrix-docker.lock", str(home / "docker.lock"))
            (home / "run.lock").touch()
            (home / "docker.lock").touch()
            script = script.replace("/run/nixos/switch-to-configuration.lock", str(home / "switch-to-configuration.lock"))
            script = script.replace("sleep 30 & timer=", "sleep 0.25 & timer=")
            helper = home / "system-job"
            helper.write_text("#!/usr/bin/env bash\n" + script)
            helper.chmod(0o700)
        (self.root / "targets").write_text(json.dumps({
            "mjolnir": dict(system="nixos", ip="192.0.2.1", port=2222, user="sam"),
            "phone": dict(system="android", ip="192.0.2.2", port=22, user="sam", adbPort=5555),
            "mobile": dict(system="android", ip="192.0.2.3", port=22, user="sam"),
        }))
        # A copied file logger wrapper would find itself first on the test PATH.
        tools = os.pathsep.join(folder for folder in os.get_exec_path()
                                if not (Path(folder) / ".fct-shims").exists())
        for name in ("bash", "date", "flock", "ln", "mkdir", "mv", "readlink", "rm", "sleep", "true", "timeout", "touch", "xargs"):
            (bin_dir / name).symlink_to(shutil.which(name, path=tools))
        for name, script in [("matrix", PREAMBLE + self.matrix), ("stub", STUB),
                             ("worker", (MODULE / "build-worker.sh").read_text())]:
            path = bin_dir / name
            path.write_text("#!/usr/bin/env bash\n" + script)
            path.chmod(0o700)
        for name in ("adb ssh sudo git pmc nix nx-vault nixos-rebuild nix-collect-garbage nix-store "
                     "curl vulnix logger systemctl switch-to-configuration runuser findmnt df du journalctl systemd-tmpfiles").split():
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

    def test_config_dispatch_help_and_failed_refresh_stop_before_build(self):
        launcher = self.root / "bin/config-launcher"
        launcher.write_text('#!/usr/bin/env bash\nprintf "%s\\n" "$@"\n')
        launcher.chmod(0o700)
        for args, expected in [(["config", "phone"], ["phone"]),
                               (["config", "mjolnir", "ntfy"], ["mjolnir", "ntfy"]),
                               (["config", "nebuchadnezzar", "--pick"], ["nebuchadnezzar", "--pick"]),
                               (["config", "nebuchadnezzar", "--nvim"], ["nebuchadnezzar", "--nvim"]),
                               (["help", "config"], ["--help"])]:
            self.assertEqual(self.call(*args, CONFIG_CLI=str(launcher)).splitlines(), expected)
        self.call("build", CONFIG_RC="17", code=17)
        calls = (self.local / "calls").read_text()
        self.assertIn("sync-config nebuchadnezzar", calls)
        self.assertNotIn("nixos-rebuild", calls)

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
        source = source.replace('Path("/proc")', 'Path.home().parent / "proc"')
        (self.root / "proc/pressure").mkdir(parents=True)
        (self.root / "proc/meminfo").write_text("MemTotal: 1000 kB\nMemAvailable: 500 kB\n")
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
                self.assertEqual(service["environment"]["MATRIX_AUTO_SECURITY"], "1")
                self.assertIn("75", service["serviceConfig"]["SuccessExitStatus"].split())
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
                self.assertTrue(trash.exists())
                self.assertNotIn("--delete", calls.read_text())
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
        self.assertEqual(calls.read_text().splitlines().count("nix-collect-garbage "), 1)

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

    def test_security_pause_defaults_to_one_hour_and_only_skips_timer_jobs(self):
        self.security_fixture()
        (self.root / "before").write_text("[]")
        directory = self.local / ".local/state/matrix/builds"
        pause = directory / "security-paused-until"
        start = int(time.time())
        output = self.call("security-update", "--pause")
        self.assertIn("paused until", output)
        self.assertTrue(start + 3600 <= int(pause.read_text()) <= int(time.time()) + 3600)
        self.assertEqual(self.call("security-update", "--status"), output)
        self.assertEqual(self.call("security-update", MATRIX_AUTO_SECURITY="1", code=75), output)
        self.assertFalse((directory / "current").exists())
        self.assertFalse((self.local / "calls").exists())
        self.call("security-update", SCAN_RC="0")
        self.assertIn("vulnix", (self.local / "calls").read_text())
        self.assertTrue(pause.exists())
        pause.write_text(f"{int(time.time()) - 1}\n")
        self.call("security-update", MATRIX_AUTO_SECURITY="1", SCAN_RC="0")
        self.assertFalse(pause.exists())
        self.assertIn("not paused", self.call("security-update", "--status"))

    def test_pause_does_not_join_or_stop_an_active_security_update(self):
        self.security_fixture()
        self.write_plan()
        hold = self.hold(self.local, "hold-build")
        job = self.start(self.local, f"building {self.local.name}", "security-update", MATRIX_AUTO_SECURITY="1")
        self.assertIn("paused until", self.call("security-update", "--pause", "2h"))
        self.assertIn("paused until", self.call("security-update", MATRIX_AUTO_SECURITY="1", code=75))
        self.assertIsNone(job.poll())
        hold.unlink()
        self.assertEqual(job.wait(timeout=5), 0)
        self.assertIn("paused until", self.call("security-update", "--status"))

    def test_remote_pause_replaces_deadline_and_resume_only_clears_target(self):
        pause = self.remote / ".local/state/matrix/builds/security-paused-until"
        self.call("security-update", "--pause")
        for args, hours in [(("--pause", "4"), 4), (("--pause=2h",), 2)]:
            start = int(time.time())
            self.assertIn("mjolnir paused until", self.call("security-update", "mjolnir", *args))
            self.assertTrue(start <= int(pause.read_text()) - hours * 3600 <= int(time.time()))
        self.assertIn("paused until", self.call("security-update", "mjolnir", "--status"))
        self.call("security-update", "mjolnir", "--resume")
        self.assertFalse(pause.exists())
        self.assertIn("not paused", self.call("security-update", "mjolnir", "--status"))
        self.assertIn("paused until", self.call("security-update", "--status"))
        self.assertFalse((self.remote / "calls").exists())

    def test_invalid_pause_never_runs_a_job_or_changes_the_deadline(self):
        self.call("security-update", "--pause")
        pause = self.local / ".local/state/matrix/builds/security-paused-until"
        saved = pause.read_text()
        for args in [("build", "--pause"), ("clean", "--resume"), ("update", "--status"),
                     ("security-update", "--pause", "--stop"), ("security-update", "--pause", "--resume"),
                     ("security-update", "--pause", "0"), ("security-update", "--pause", "-2"),
                     ("security-update", "--pause", "1.5"), ("security-update", "mjolnir", "--pause=1;echo"),
                     ("security-update", "--pause=99999999999999999999"), ("security-update", "phone", "--pause"),
                     ("--on-host", self.local.name, "security-update", "--pause=2;echo")]:
            with self.subTest(args=args):
                self.call(*args, code=2)
        self.assertEqual(pause.read_text(), saved)
        self.assertFalse((self.local / "calls").exists())

    def write_plan(self, *names, count=None):
        count = len(names) if count is None else count
        messages = []
        if count:
            messages.append("this derivation will be built:" if count == 1 else
                            f"these {count} derivations will be built:")
            messages.extend(f"  /nix/store/{i:032d}-{name}.drv" for i, name in enumerate(names))
        messages += ["these 2 paths will be fetched (1 MiB download, 2 MiB unpacked):",
                     "  /nix/store/system", "  /nix/store/" + "0" * 32 + "-quickshell-0.3.2"]
        (self.root / "plan").write_text("".join(
            "@nix " + json.dumps(dict(action="msg", level=0, msg=msg)) + "\n" for msg in messages))

    def test_automatic_update_waits_for_resources_and_rechecks_before_build(self):
        self.security_fixture()
        proc = self.root / "proc"
        for resource, threshold in (("cpu", 50), ("io", 20), ("memory", 10)):
            report = proc / "pressure" / resource
            report.write_text(f"some avg10={threshold}.00 avg60=0.0\n")
            self.assertIn(f"{resource} pressure", self.call("security-update", MATRIX_AUTO_SECURITY="1", code=75))
            report.unlink()
        memory = proc / "meminfo"
        memory.write_text("MemTotal: 1000 kB\nMemAvailable: 149 kB\n")
        self.assertIn("RAM", self.call("security-update", MATRIX_AUTO_SECURITY="1", code=75))
        self.assertNotIn("vulnix", (self.local / "calls").read_text())
        memory.write_text("MemTotal: 1000 kB\nMemAvailable: 150 kB\n")
        self.write_plan()
        self.assertIn("cpu pressure", self.call("security-update", MATRIX_AUTO_SECURITY="1",
                                                BUSY_AFTER_PLAN="1", code=75))
        self.assertNotIn("--out-link", (self.local / "calls").read_text())
        # A manual run bypasses scheduling policy and still verifies the candidate.
        self.call("security-update")
        self.assertIn("security-check verify", (self.local / "calls").read_text())

    def test_timer_deferrals_do_not_reject_candidates_or_publish_changes(self):
        self.security_fixture()
        for names, count, result in [
            (["matrix-monitor-1.0.0", "matrix-path-picker-2.0.0"], 2, "matrix-monitor"),
            (["quickshell-0.3.2"], 1, "quickshell"),
            (["linux-6.18.2"], 1, "linux-6.18"),
            (["small"] * 266, 266, "266 local builds"),
            (["small"], 2, "Incomplete"),
        ]:
            self.write_plan(*names, count=count)
            self.assertIn(result, self.call("security-update", MATRIX_AUTO_SECURITY="1", code=75))
        self.assertIn("could not evaluate", self.call("security-update", MATRIX_AUTO_SECURITY="1",
                                                     PLAN_RC="1", code=75))
        for unwanted in ("--out-link", "git commit", "git push", "sudo "):
            self.assertNotIn(unwanted, (self.local / "calls").read_text())
        self.assertEqual(list((self.root / "tmp").iterdir()), [])
        self.write_plan("linux-6.18.2-modules-shrunk", "unit-matrix-monitor.service")
        self.assertIn("2 local builds", self.call("security-update", MATRIX_AUTO_SECURITY="1"))
        self.assertIn("git push", (self.local / "calls").read_text())

    def test_timer_accepts_cached_packages_and_still_verifies_the_candidate(self):
        self.security_fixture()
        self.write_plan()
        output = self.call("security-update", MATRIX_AUTO_SECURITY="1", VERSION="1.0")
        self.assertIn("0 local builds", output)
        self.assertIn("No matching security fixes", output)
        self.assertNotIn("git push", (self.local / "calls").read_text())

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

    def test_problems_without_a_fix_are_kept_for_the_monitor(self):
        self.security_fixture()
        before, after, candidate = (self.root / name for name in ("before", "after", "candidate"))
        report = json.loads(before.read_text())
        report[0].update(cvssv3_basescore={"CVE-2026-10000": 9.8}, description={"CVE-2026-10000": "Bad\x1b[31m\nthing"})
        before.write_text(json.dumps(report))
        kept = self.local / ".local/state/matrix/security-open.json"
        running = str((self.local / "current-system").resolve())
        systems = lambda: json.loads(kept.read_text())["systems"]

        # The newest packages still have the problem.
        after.write_text(before.read_text().replace("1.0", "2.0"))
        self.assertIn("No matching security fixes", self.call("security-update", VERIFY_RC="2"))
        [problem] = systems()[running]["problems"]
        self.assertGreater(problem.pop("since"), 0)
        self.assertEqual(problem, dict(name="sample", version="1.0", cve="CVE-2026-10000", score=9.8,
                                       text="Bad[31m thing", held=False))
        # The day it was first seen stays, and a damaged file starts over.
        saved = systems()
        saved[running]["problems"][0]["since"] = 1000
        kept.write_text(json.dumps(dict(systems=saved)))
        self.call("security-update", VERIFY_RC="2")
        self.assertEqual(systems()[running]["problems"][0]["since"], 1000)

        # A fix is out, in an update that would bring a new problem.
        after.write_text(before.read_text().replace("10000", "33333"))
        candidate.write_text(candidate.read_text().replace('"new"', '"next"'))
        self.assertIn("introduces new", self.call("security-update", VERIFY_RC="2"))
        self.assertTrue(systems()[running]["problems"][0]["held"])
        self.assertIn("Waiting for changes", self.call("security-update", VERIFY_RC="2"))
        self.assertTrue(systems()[running]["problems"][0]["held"], "the hourly check keeps the mark")

        # If the proposed revisions disappear, the earlier fix is no longer available.
        rejected = candidate.read_bytes()
        candidate.write_bytes((self.local / "running.lock").read_bytes())
        self.assertIn("Already running", self.call("security-update"))
        self.assertFalse(systems()[running]["problems"][0]["held"])
        candidate.write_bytes(rejected)
        self.assertIn("introduces new", self.call("security-update", VERIFY_RC="2"))
        self.assertTrue(systems()[running]["problems"][0]["held"])

        # The fixed system has a list of its own before the switch to it.
        after.write_text("[]")
        candidate.write_text(candidate.read_text().replace('"next"', '"last"'))
        kept.write_text("damaged")
        self.call("security-update")
        [fixed] = set(systems()) - {running}
        self.assertEqual(systems()[fixed]["problems"], [])

    def test_each_security_scan_refreshes_the_report_even_without_a_build(self):
        self.security_fixture()
        (self.root / "candidate").write_bytes((self.local / "running.lock").read_bytes())
        report = self.local / ".local/state/matrix/security-open.json"
        running = str((self.local / "current-system").resolve())
        self.call("security-update")
        saved = json.loads(report.read_text())
        saved["systems"][running]["checked"] = 1
        report.write_text(json.dumps(saved))
        self.call("security-update")
        entry = json.loads(report.read_text())["systems"][running]
        self.assertGreater(entry["checked"], 1)
        self.assertEqual(entry["problems"], saved["systems"][running]["problems"])
        # A failed scan keeps the last good list. A clean scan clears it.
        (self.root / "before").write_text("[]")
        self.call("security-update", SCAN_RC="2", code=1)
        self.assertEqual(json.loads(report.read_text())["systems"][running], entry)
        self.call("security-update", SCAN_RC="0")
        self.assertEqual(json.loads(report.read_text())["systems"][running]["problems"], [])
        self.assertNotIn("nix build", (self.local / "calls").read_text())

    def test_security_update_applies_existing_fix_and_does_not_republish(self):
        self.security_fixture()
        before = self.root / "before"
        findings = json.loads(before.read_text())
        findings[0]["affected_by"].append("CVE-2026-22222")
        findings.append(dict(pname="other", version="1.0", affected_by=["CVE-2026-33333"]))
        findings.append(dict(pname="libfoo", version="1.0", affected_by=["CVE-2026-44444"]))
        before.write_text(json.dumps(findings))
        (self.remote / "Matrix/flake.lock").write_bytes((self.root / "candidate").read_bytes())
        self.call("security-update", "mjolnir", OFFLINE="yes", ACTIVATE_TRIAL="yes")
        calls = (self.remote / "calls").read_text()
        self.assertNotIn("git commit", calls)
        self.assertNotIn("git push", calls)
        self.assertIn("nixos-rebuild switch", calls)
        self.assertLess(calls.index("logger --journald"), calls.index("nixos-rebuild switch"))
        event = (self.remote / "announcements").read_text()
        self.assertIn("MATRIX_HOST=mjolnir\n", event)
        self.assertIn("MATRIX_NAME=libfoo, sample\n", event)
        self.assertNotIn("other", event)
        report = self.remote / ".local/state/matrix/security-open.json"
        updates = json.loads(report.read_text())["updated"]
        self.assertEqual([(p["name"], p["previous"], p["version"]) for p in updates],
                         [("libfoo", "1.0", "2.0"), ("sample", "1.0", "2.0")])
        self.assertTrue(all(p["at"] > 0 for p in updates))
        # A later clean check must not erase or redate the last updates.
        self.call("security-update", "mjolnir")
        self.assertEqual(json.loads(report.read_text())["updated"], updates)

    def test_only_a_successful_switch_to_the_candidate_counts_as_installed(self):
        self.security_fixture()
        report = self.local / ".local/state/matrix/security-open.json"
        self.call("security-update")
        self.assertNotIn("updated", json.loads(report.read_text()))
        self.call("security-update", "mjolnir", ACTIVATE_TRIAL="yes", REBUILD_RC="17", code=17)
        report = self.remote / ".local/state/matrix/security-open.json"
        self.assertNotIn("updated", json.loads(report.read_text()))

    def test_recent_security_updates_keep_the_latest_install_per_package(self):
        self.security_fixture()
        report = self.local / ".local/state/matrix/security-open.json"
        report.parent.mkdir(parents=True, exist_ok=True)
        older = [dict(name=name, previous="0.9", version="1.0", at=100 - i)
                 for i, name in enumerate(["sample"] + [f"pkg{i}" for i in range(20)])]
        report.write_text(json.dumps(dict(systems={}, updated=older)))
        self.call("security-update", ACTIVATE_TRIAL="yes")
        latest, *rest = json.loads(report.read_text())["updated"]
        self.assertEqual((latest["name"], latest["version"]), ("sample", "2.0"))
        self.assertEqual(rest, older[1:20])

    def test_security_push_failure_or_changed_main_prevents_switch(self):
        self.security_fixture()
        self.call("security-update", PUSH_RC="34", code=34)
        systems = json.loads((self.local / ".local/state/matrix/security-open.json").read_text())["systems"]
        running = str((self.local / "current-system").resolve())
        self.assertTrue(systems[running]["problems"][0]["held"], "the fix exists even though it could not be installed")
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
                    for action in ("build", "switch", "prepare", "clean", "clean-deep",
                                   "clean-preview", "clean-preview-deep", "clean-report")])
                home = self.root / host
                for args in [[], ["unknown"], ["clean-docker"], ["switch", "--flake", "/tmp/other"], ["clean", "-v"]]:
                    result = sp.run([home / "system-job", *args], env=dict(self.env, HOME=str(home)))
                    self.assertEqual(result.returncode, 2)
                self.assertFalse((home / "calls").exists())
                self.call("build", HOME=str(home), CURRENT_HOST=host, tty=True)
                calls = (home / "calls").read_text()
                self.assertIn(f"pmc limited sudo -n {home}/system-job switch\n", calls)
                self.assertIn(f"nixos-rebuild build --flake {home}/Matrix#{host} --impure\n", calls)
                self.assertIn(f"nixos-rebuild switch --store-path {home}/new-system\n", calls)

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
                         [f"sudo -n {self.remote}/system-job {action}" for action in ("build", "switch", "clean")])
        self.assertEqual([line for line in calls if line.startswith("docker ")],
                         ["docker image prune --force", "docker builder prune --force --filter until=168h"])
        self.assertIn("nix-store --optimise", calls)
        self.assertIn("systemd-tmpfiles --clean", calls)
        self.assertEqual(calls.count("nix-collect-garbage "), 1)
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
        self.assertEqual(calls.read_text().splitlines().count("nix-collect-garbage "), 2)

    def test_routine_preserves_generations_tagged_images_journals_and_trash(self):
        (self.root / "bin/docker").symlink_to("stub")
        trash = self.local / ".local/share/Trash/files/keep"
        trash.parent.mkdir(parents=True)
        trash.touch()
        self.call("clean", DOCKER_IMAGES="old localhost/matrix-t3code:" + "1" * 32)
        self.assertTrue(trash.exists())
        calls = (self.local / "calls").read_text().splitlines()
        self.assertEqual([line for line in calls if line.startswith(("nix-", "docker ", "journalctl ", "systemd-"))], [
            "nix-collect-garbage ", "nix-store --optimise", "systemd-tmpfiles --clean",
            "docker image prune --force", "docker builder prune --force --filter until=168h",
        ])

    def test_deep_on_remote_runs_age_limits_and_keeps_both_trash_folders(self):
        (self.root / "bin/docker").symlink_to("stub")
        for home in (self.local, self.remote):
            trash = home / ".local/share/Trash/files/keep"
            trash.parent.mkdir(parents=True)
            trash.touch()
        self.call("clean", "--deep", "mjolnir")
        calls = (self.remote / "calls").read_text().splitlines()
        self.assertEqual([line for line in calls if line.startswith(("nix-", "docker ", "journalctl ", "systemd-"))], [
            "nix-collect-garbage --delete-older-than 30d", "journalctl --vacuum-time=14d",
            "journalctl --vacuum-size=1G", "nix-store --optimise", "systemd-tmpfiles --clean",
            "docker image prune --all --force", "docker builder prune --force --filter until=168h",
            "nix-collect-garbage --delete-older-than 30d",
        ])
        for home in (self.local, self.remote):
            self.assertTrue((home / ".local/share/Trash/files/keep").exists())

    def test_preview_and_report_never_run_cleanup_or_rotate_logs(self):
        (self.root / "bin/docker").symlink_to("stub")
        images = ["unused unused:latest 2GB", "active running:1 1GB", "stale-container stopped:2 2GB"]
        for home, args in ((self.local, []), (self.remote, ["mjolnir"])):
            with self.subTest(host=home.name):
                trash = home / ".local/share/Trash/files/keep"
                trash.parent.mkdir(parents=True)
                trash.touch()
                normal = self.call("clean", *args, "--dry-run")
                for expected in ("2 store paths", "untagged", "old-cache  3GB", "Would remove /tmp/expired"):
                    self.assertIn(expected, normal)
                for excluded in ("recent-cache", "busy-cache", "shared-cache", "internal-cache", "frontend-cache"):
                    self.assertNotIn(excluded, normal)
                self.assertNotIn("Trash", normal)
                deep = self.call("clean", "--dry-run", *args, "--deep", DOCKER_IMAGES="\n".join(images))
                self.assertIn("unused:latest", deep)
                self.assertNotIn("running:1", deep)
                self.assertNotIn("stopped:2", deep)
                self.assertIn("30 days", deep)
                self.assertIn("14 days", deep)
                self.assertEqual("Would permanently empty" in deep, home == self.local)
                report = self.call("clean", "--report", *args)
                for expected in ("10G /", "/nix/store", "/tmp", "Journals occupy 2G", "Images 1GB"):
                    self.assertIn(expected, report)
                self.assertTrue(trash.exists())
                self.assertFalse((home / ".local/state/matrix/builds").exists())
                calls = (home / "calls").read_text()
                for forbidden in (" prune ", "image rm", "nix-store --optimise", "systemd-tmpfiles --clean",
                                  "--vacuum-", "nix-collect-garbage --delete", "nix-collect-garbage -d",
                                  "nix-collect-garbage \n"):
                    self.assertNotIn(forbidden, calls)
                self.assertEqual(calls.count("nix-collect-garbage --dry-run --delete-older-than 30d"), 2)

    def test_openshell_review_uses_the_local_gateway_launcher_only(self):
        launcher = self.root / "bin/shell-launcher"
        launcher.write_text('#!/usr/bin/env bash\necho "$CURRENT_HOST $*"\n')
        launcher.chmod(0o700)
        for home, args in ((self.local, []), (self.remote, ["mjolnir"])):
            for mode in ([], ["--dry-run"]):
                output = self.call("clean", *args, "--openshell", *mode, SHELL_CLI=str(launcher))
                self.assertEqual(output.strip(), " ".join([home.name, "--clean", *mode]))
        self.assertNotIn("sudo ", (self.local / "calls").read_text())
        self.assertFalse((self.remote / "calls").exists())
        self.assertIn("not enabled", self.call("clean", "--openshell", code=1))

    def test_cleanup_flags_reject_conflicts_and_other_commands(self):
        for args in [("clean", "--report", "--dry-run"), ("clean", "--deep", "--report"),
                     ("clean", "--deep", "--openshell"), ("clean", "--dry-run", "--stop"),
                     ("clean", "--log", "--openshell"), ("build", "--deep"), ("update", "--dry-run"),
                     ("clean", "mjolnir", "--unknown"), ("--on-host", self.local.name, "clean", "mjolnir"),
                     ("--on-host", self.local.name, "clean", "--deep", "--stop")]:
            with self.subTest(args=args):
                self.call(*args, code=2)
        self.assertFalse((self.local / "calls").exists())

    def test_deep_defers_during_an_external_installation(self):
        (self.root / "bin/docker").symlink_to("stub")
        self.assertIn("Deferring cleanup", self.call("clean", "--deep", SWITCH_STATE="active", code=75))
        calls = (self.local / "calls").read_text()
        for forbidden in ("nix-collect-garbage", "docker ", "journalctl", "systemd-tmpfiles"):
            self.assertNotIn(forbidden, calls)

    def test_deep_empties_home_trash_without_following_links_or_visiting_drives(self):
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
        output = self.call("clean", "--deep")
        self.assertIn("Permanently emptying the home Trash", output)
        for folder in ("files", "info"):
            self.assertEqual(list((trash / folder).iterdir()), [])
        self.assertTrue((external / "keep").exists())
        self.assertNotIn("docker.service", (self.local / "calls").read_text())

    def test_deep_skips_redirected_trash_and_mounts_even_on_the_same_disk(self):
        data = self.local / "my data"
        trash = data / "Trash"
        files = trash / "files"
        files.mkdir(parents=True)
        (files / "keep").touch()
        for source, path in [("/dev/other", self.local), ("/dev/other", data),
                             ("/dev/system", files), ("/dev/system", files / "keep")]:
            with self.subTest(path=path):
                self.mounts((source, path))
                self.assertIn("Skipping Trash", self.call("clean", "--deep", XDG_DATA_HOME=str(data)))
                self.assertTrue((files / "keep").exists())
        self.mounts()
        self.assertIn("Skipping Trash", self.call("clean", "--deep", XDG_DATA_HOME=str(self.root)))
        (trash / "info").symlink_to(files)
        self.assertIn("Skipping Trash", self.call("clean", "--deep", XDG_DATA_HOME=str(data)))
        self.assertTrue((files / "keep").exists())

    def test_missing_permission_fails_without_a_password_retry(self):
        output = self.call("build", tty=True, DENY_SUDO="yes", code=1)
        self.assertIn("permission denied", output)
        calls = (self.local / "calls").read_text()
        self.assertEqual(calls.count("\nsudo "), 1)
        self.assertNotIn("nixos-rebuild", calls)

    def test_existing_installation_blocks_a_build_without_stopping_it(self):
        for state in ("activating", "active", "deactivating"):
            with self.subTest(state=state):
                output = self.call("build", "mjolnir", SWITCH_STATE=state, code=1)
                self.assertIn("Another NixOS installation", output)
                self.assertIn("systemctl list-jobs", output)
        self.call("build", "mjolnir", SHOW_RC="1", code=1)
        calls = (self.remote / "calls").read_text()
        self.assertNotIn("nixos-rebuild build", calls)
        self.assertNotIn("nixos-rebuild switch", calls)
        self.assertNotIn("systemctl stop", calls)
        self.assertIn("switch complete", self.call("build", "mjolnir", SWITCH_STATE="failed"))

    def test_other_switch_started_during_build_blocks_profile_change(self):
        hold = self.hold(self.local, "hold-build")
        job = self.start(self.local, f"building {self.local.name}", "build")
        with (self.local / "switch-to-configuration.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            hold.unlink()
            output = job.communicate(timeout=5)[0]
            self.assertEqual(job.returncode, 1, output)
            self.assertIn("Another NixOS installation", output)
            self.assertNotIn("nixos-rebuild switch", (self.local / "calls").read_text())
        self.assertIn("switch complete", self.call("build"))

    def test_update_only_pushes_lock_then_switches_on_target(self):
        self.call("update", "mjolnir")
        calls = (self.remote / "calls").read_text()
        steps = ["merge --ff-only", "nix flake update", "git commit --only", "git push", "nx-vault pull", "sync-config mjolnir",
                 f"nixos-rebuild build --flake {self.remote}/Matrix#mjolnir --impure", "nixos-rebuild switch"]
        positions = [calls.index(step) for step in steps]
        self.assertEqual(positions, sorted(positions))
        self.assertIn("git push\n", calls)
        self.assertNotIn("git ", (self.local / "calls").read_text())

    def test_truncated_archive_retries_only_the_flake_update(self):
        self.security_fixture()
        for home, args, inputs in [(self.local, ["security-update"], " nixpkgs nixpkgs-unstable"),
                                   (self.remote, ["update", "mjolnir"], "")]:
            with self.subTest(action=args[0]):
                (home / "flake-errors").write_text(f"1 {TRUNCATED}\n")
                output = self.call(*args)
                self.assertIn(TRUNCATED, output)
                self.assertIn("Retrying", output)
                calls = (home / "calls").read_text().splitlines()
                self.assertEqual(calls.count("pmc limited nix flake update" + inputs), 2)
                for step in ("git commit", "git push", "nx-vault pull", "nixos-rebuild switch"):
                    self.assertEqual(sum(line.startswith(step) for line in calls), 1, step)
        self.assertEqual(list((self.root / "tmp").iterdir()), [])

    def test_failed_retry_and_other_flake_errors_stop_before_building(self):
        self.security_fixture()
        for errors, code, attempts in [(f"1 {TRUNCATED}\n29 {TRUNCATED}\n", 29, 2),
                                       ("31 hash mismatch\n", 31, 1)]:
            with self.subTest(errors=errors):
                calls = self.local / "calls"
                calls.write_text("")
                (self.local / "flake-errors").write_text(errors)
                self.call("security-update", code=code)
                self.assertEqual(calls.read_text().count("pmc limited nix flake update"), attempts)
                for step in ("nx-vault", "nix build", "git commit", "git push", "sudo "):
                    self.assertNotIn(step, calls.read_text())
                self.assertEqual(list((self.root / "tmp").iterdir()), [])

    def test_stop_cancels_pending_flake_retry(self):
        self.security_fixture()
        (self.local / "flake-errors").write_text(f"1 {TRUNCATED}\n")
        job = self.start(self.local, "Retrying", "security-update")
        self.assertIn("Stopped.", self.call("security-update", "--stop"))
        self.assertEqual(job.wait(timeout=5), 130)
        self.assertEqual((self.local / "calls").read_text().count("pmc limited nix flake update"), 1)
        self.assert_unlocked(self.local)
        self.assertEqual(list((self.root / "tmp").iterdir()), [])

    def test_managed_checkout_uses_the_timer_source_for_clone_pull_and_push(self):
        source = "https://example.invalid/Matrix"
        (self.remote / "Matrix").rename(self.root / "source")
        self.call("build", "mjolnir", MATRIX_BUILD_REPO=source)
        self.call("update", "mjolnir", MATRIX_BUILD_REPO=source)
        calls = (self.remote / "calls").read_text()
        self.assertEqual(calls.count("git clone --branch main"), 1)
        self.assertIn(f"fetch {source} main\n", calls)
        self.assertIn("merge --ff-only FETCH_HEAD\n", calls)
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
        self.assertEqual(calls.read_text().count("merge --ff-only"), 1)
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
        finally:
            hold.unlink()
        for viewer in viewers:
            output = viewer.communicate(timeout=5)[0]
            self.assertIn("switch complete", output)
            self.assertEqual(viewer.returncode, 0, output)
        calls = (self.local / "calls").read_text()
        self.assertEqual(calls.count("merge --ff-only"), 1)

    def test_clean_during_build_or_update_runs_nothing_and_never_follows_the_build(self):
        (self.root / "bin/docker").symlink_to("stub")
        for home, args, action in [(self.local, [], "build"), (self.remote, ["mjolnir"], "update")]:
            with self.subTest(host=home.name):
                keep = home / ".local/share/Trash/files/example"
                keep.parent.mkdir(parents=True)
                keep.touch()
                hold = self.hold(home, "hold-build")
                job = self.start(home, f"building {home.name}", action)
                output = self.call("clean", *args, code=75)
                self.assertIn(f"matrix {action} is running", output)
                self.assertIn("Deferring", self.call("clean", *args, "--deep", code=75))
                self.assertNotIn(f"building {home.name}", output)
                self.assertTrue(keep.exists())
                self.assertIn("Deferring", self.auto_clean(home, 95, code=75))
                # Calling the passwordless helper directly cannot bypass the worker.
                for mode in ("clean", "clean-deep"):
                    result = sp.run([home / "system-job", mode], env=dict(self.env, HOME=str(home)),
                                    capture_output=True, text=True)
                    self.assertEqual(result.returncode, 75, result.stderr)
                for unwanted in ["nix-env", "nix-collect-garbage", "docker "]:
                    self.assertNotIn(unwanted, (home / "calls").read_text())
                hold.unlink()
                self.assertEqual(job.wait(timeout=5), 0)
                self.auto_clean(home, 95)
                self.auto_clean(home, 95)
                self.assertEqual((home / "calls").read_text().count("docker builder prune"), 1)
                self.assertTrue(keep.exists())

    def test_auto_clean_retries_after_failed_activation_and_reports_blocking_unit(self):
        (self.root / "bin/docker").symlink_to("stub")
        hold = self.hold(self.local, "hold")
        job = self.start(self.local, "docker-matrix-server-openshell.service start running", "build", REBUILD_RC="17")
        self.assertIn("Still waiting for NixOS activation", self.call("build", "--log"))
        self.assertIn("Deferring", self.auto_clean(self.local, 95, code=75))
        self.assertNotIn("docker ", (self.local / "calls").read_text())
        hold.unlink()
        output = job.communicate(timeout=5)[0]
        self.assertEqual(job.returncode, 17, output)
        self.assertIn("docker-matrix-server-openshell.service start running", output)
        self.assertIn("reclaimed builder space", self.auto_clean(self.local, 95))

    def test_failed_build_releases_cleanup_without_marking_a_low_disk_as_cleaned(self):
        hold = self.hold(self.local, "hold-build")
        job = self.start(self.local, "building nebuchadnezzar", "build", SYSTEM_BUILD_RC="27")
        self.auto_clean(self.local, 96, code=75)
        hold.unlink()
        self.assertEqual(job.wait(timeout=5), 27)
        self.auto_clean(self.local, 94)
        self.assertNotIn("system-job clean", (self.local / "calls").read_text())
        self.auto_clean(self.local, 96)
        self.assertIn("system-job clean", (self.local / "calls").read_text())

    def test_auto_clean_during_security_update_and_flake_update(self):
        self.security_fixture()
        for action, pause, marker in [("security-update", "hold-build", "building nebuchadnezzar"),
                                      ("update", "hold-update", "nix flake update")]:
            with self.subTest(action=action):
                (self.local / "calls").write_text("")
                hold = self.hold(self.local, pause)
                job = self.start(self.local, marker, action)
                self.assertIn(f"matrix {action}", self.auto_clean(self.local, 95, code=75))
                self.assertNotIn("system-job clean", (self.local / "calls").read_text())
                hold.unlink()
                self.assertEqual(job.wait(timeout=5), 0)

    def test_cleanup_locks_cover_imports_and_external_activation(self):
        (self.root / "bin/docker").symlink_to("stub")
        for path, reason in [("docker.lock", "Docker image import"),
                             ("switch-to-configuration.lock", "NixOS activation")]:
            with self.subTest(path=path), (self.local / path).open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                self.assertIn(reason, self.auto_clean(self.local, 95, code=75))
                self.assertIn(reason, self.call("clean", code=75))
                self.assertIn(reason, self.call("clean", "--deep", code=75))
        self.auto_clean(self.local, 95, SWITCH_STATE="activating", code=75)
        calls = self.local / "calls"
        for command in ("docker ", "nix-env", "nix-collect-garbage"):
            self.assertNotIn(command, calls.read_text())
        self.assertIn("reclaimed image space", self.auto_clean(self.local, 95))

    def test_running_prune_and_real_import_exclude_one_another(self):
        docker = self.root / "bin/docker"
        docker.write_text("""#!/usr/bin/env bash
echo "docker $*" >> "$HOME/calls"
case "$1 $2" in
  "image prune") sleep 10 ;;
  "image inspect") [[ -e $HOME/imported ]] ;;
  "info --format") echo "$HOME" ;;
  "load --input")
    while [[ -e $HOME/hold-import ]]; do sleep 0.05; done
    touch "$HOME/imported" ;;
esac
""")
        docker.chmod(0o700)
        hold = self.hold(self.local, "hold-import")
        archive = self.local / "test.tar"
        archive.touch()
        clean = self.start(self.local, "docker image prune", "clean")
        loader = ROOT / "modules/server/openshell/load_image.py"
        image = self.enterContext(sp.Popen(
            ["python3", "-I", loader, self.local / "docker.lock", "test:local", "--archive", archive],
            cwd=self.root, env=self.env, stdout=sp.PIPE, stderr=sp.STDOUT, text=True))
        try:
            self.assertIn("waiting for another Docker import or cleanup", image.stdout.readline())
            self.assertNotIn("docker load", (self.local / "calls").read_text())
            self.assertIn("still running", self.call("clean", "--log"))
            second = self.enterContext(sp.Popen(["matrix", "clean"], cwd=self.root, env=self.env,
                                                stdout=sp.PIPE, stderr=sp.STDOUT, text=True))
            self.assertIn("already working", second.stdout.readline())
            self.assertIn("Stopped.", self.call("clean", "--stop"))
            for viewer in (clean, second):
                self.assertIn("Stopped by matrix clean --stop.", viewer.communicate(timeout=5)[0])
                self.assertEqual(viewer.returncode, 130)
            self.assertNotIn("docker builder prune", (self.local / "calls").read_text())
            for _ in range(100):
                if "docker load --input" in (self.local / "calls").read_text():
                    break
                time.sleep(.03)
            else:
                self.fail("import did not start after cleanup stopped")
            self.assertIn("Docker image import", self.auto_clean(self.local, 95, code=75))
            self.assertEqual((self.local / "calls").read_text().count("docker image prune"), 1)
        finally:
            hold.unlink()
        output = image.communicate(timeout=5)[0]
        self.assertEqual(image.returncode, 0, output)
        self.assertIn("ready", output)

    def test_build_space_preflight_only_collects_unreferenced_files(self):
        (self.root / "bin/docker").symlink_to("stub")
        calls = self.local / "calls"
        for variable, path in [("NIX_FREE", "/nix/store"), ("TMP_FREE", "/tmp")]:
            output = self.call("update", code=1, **{variable: "123"})
            self.assertIn(path, output)
            self.assertIn("Free at least", output)
        self.assertIn("nix-collect-garbage ", calls.read_text())
        for command in ("git push", "nix flake update", "nixos-rebuild build", "docker ", "nix-env", "garbage -d"):
            self.assertNotIn(command, calls.read_text())
        (self.local / "collected").unlink()
        self.call("build", NIX_FREE="123", AFTER_FREE="33554432")
        self.assertLess(calls.read_text().index("system-job prepare"), calls.read_text().index("nixos-rebuild build"))

    def test_optional_image_failure_is_reported_after_activation(self):
        unit = "matrix-project-shell-image.service"
        installed = self.local / "new-system/etc/systemd/system" / unit
        installed.parent.mkdir(parents=True)
        installed.touch()
        output = self.call("build", IMPORT_RC="23", code=23)
        self.assertLess(output.index("switch complete"), output.index(unit))
        self.assertIn("lease does not exist", output)
        self.assertIn("finished (exit 23)", output)
        self.assertIn("timed out", self.call("build", IMPORT_RC="1", IMPORT_RESULT="timeout", code=124))
        self.assertIn("finished (exit 0)", self.call("build"))
        self.assertNotIn("Preparing project", self.call("build", REBUILD_RC="17", code=17))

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
        log = Path((directory / "current").read_text().splitlines()[0])
        for _ in range(100):
            if "finished (exit 0)" in log.read_text():
                break
            time.sleep(0.03)
        self.assertIn("switch complete", log.read_text())
        self.assertIn("finished (exit 0)", log.read_text())

    def start(self, home, marker, *args, **env):
        """Start a job that pauses, and wait until its log or calls show the marker."""
        env = {**self.env, "HOME": str(home), "CURRENT_HOST": home.name, **env}
        job = self.enterContext(sp.Popen(["matrix", *args], cwd=self.root, env=env, stdin=sp.DEVNULL,
                                         stdout=sp.PIPE, stderr=sp.STDOUT, text=True))
        state = home / ".local/state/matrix/builds"
        for _ in range(150):
            seen = "".join(f.read_text() for f in [home / "calls", *state.glob("*.log")] if f.exists())
            if marker in seen:
                return job
            time.sleep(0.03)
        self.fail(f"{marker} never appeared in {seen}")

    def hold(self, home, name):
        path = home / name
        path.touch()
        self.addCleanup(path.unlink, missing_ok=True)
        return path

    def assert_unlocked(self, home):
        for path in (home / "Matrix/.git", home / ".local/state/matrix/builds/stop.lock"):
            fd = os.open(path, os.O_RDONLY)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            finally:
                os.close(fd)
        self.assertEqual(list((home / ".local/state/matrix/builds").glob("*.stop")), [])
        self.assertEqual(list((self.root / "tmp").glob("*.py")), [])

    def test_stop_ends_a_build_and_the_next_one_can_start(self):
        for home, args in [(self.local, ["build", "--stop"]), (self.remote, ["clean", "mjolnir", "--stop"])]:
            with self.subTest(host=home.name):
                hold = self.hold(home, "hold-build")
                job = self.start(home, f"building {home.name}", "build")
                self.assertIn("Stopped.", self.call(*args))
                output = job.communicate(timeout=5)[0]
                self.assertEqual(job.returncode, 130, output)
                self.assertIn(f"Stopped by matrix {args[0]} --stop.", output)
                self.assertIn("finished (exit 130)", output)
                self.assertNotIn("nixos-rebuild switch", (home / "calls").read_text())
                self.assert_unlocked(home)
                hold.unlink()
                self.assertIn("switch complete", self.call("build", home.name))

    def test_stopped_update_restores_the_lock_file(self):
        hold = self.hold(self.local, "hold-update")
        job = self.start(self.local, "nix flake update", "update")
        changed = self.local / "Matrix/changed"
        for _ in range(100):
            if changed.exists():
                break
            time.sleep(0.03)
        self.assertTrue(changed.exists())
        result = self.call("build", "--stop")
        self.assertIn("Stopping matrix update nebuchadnezzar", result)
        self.assertNotIn("run matrix update", result)
        output = job.communicate(timeout=5)[0]
        self.assertEqual(job.returncode, 130, output)
        self.assertIn("Stopped by matrix build --stop.", output)
        self.assertFalse(changed.exists())
        self.assertNotIn("git commit", (self.local / "calls").read_text())
        self.assert_unlocked(self.local)
        hold.unlink()
        self.call("update")

    def test_stop_never_interrupts_an_installation(self):
        hold = self.hold(self.local, "hold")
        job = self.start(self.local, "nixos-rebuild switch", "build")
        refusal = self.call("clean", "--stop", code=1)
        self.assertIn("already installing", refusal)
        self.assertIn("matrix build nebuchadnezzar --stop-force", refusal)
        self.assertIsNone(job.poll())
        hold.unlink()
        output = job.communicate(timeout=5)[0]
        self.assertEqual(job.returncode, 0, output)
        self.assertIn("switch complete", output)
        self.assert_unlocked(self.local)

    def test_force_stop_interrupts_local_and_remote_installations(self):
        for home, args in [(self.local, ["update"]), (self.remote, ["build", "mjolnir"])]:
            with self.subTest(host=home.name):
                hold = self.hold(home, "hold")
                job = self.start(home, "activation running", args[0])
                lock = self.enterContext((home / "switch-to-configuration.lock").open())
                with self.assertRaises(BlockingIOError):
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                result = self.call(*args, "--stop-force")
                self.assertIn("Warning", result)
                self.assertIn("Stopped.", result)
                self.assertNotIn(f"building {home.name}", result)
                output = job.communicate(timeout=5)[0]
                self.assertEqual(job.returncode, 130, output)
                self.assertIn(f"Stopped by matrix {args[0]} --stop-force.", output)
                self.assertNotIn("switch complete", output)
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                lock.close()
                self.assert_unlocked(home)
                hold.unlink()
                self.assertIn("switch complete", self.call("build", home.name))

    def test_force_stop_checks_the_target_and_phone_installation(self):
        self.hold(self.remote, "hold-phone")
        job = self.start(self.remote, "== Sending it to the phone", "build", "phone")
        self.assertIn("matrix build phone", self.call("build", "mjolnir", "--stop-force", code=1))
        self.assertIsNone(job.poll())
        result = self.call("build", "phone", "--stop-force", HOME=str(self.remote), CURRENT_HOST=self.remote.name)
        self.assertIn("Stopped.", result)
        self.assertEqual(job.wait(timeout=5), 130)

    def test_force_stop_rejects_conflicts_and_wrong_jobs(self):
        for option in ("--log", "--stop"):
            self.call("build", "mjolnir", "--stop-force", option, code=2)
        self.assertIn("Nothing to stop", self.call("build", "--stop-force"))
        self.assertFalse((self.local / "calls").exists())
        hold = self.hold(self.local, "hold")
        job = self.start(self.local, "nixos-rebuild switch", "build")
        for action in ("update", "clean", "security-update"):
            self.assertIn("matrix build nebuchadnezzar", self.call(action, "--stop-force", code=1))
        self.assertIsNone(job.poll())
        hold.unlink()
        self.assertEqual(job.wait(timeout=5), 0)

    def test_force_stop_leaves_a_checkout_change_alone(self):
        hold = self.hold(self.local, "hold-merge")
        job = self.start(self.local, "merge --ff-only", "build")
        self.assertIn("Git is changing", self.call("build", "--stop-force", code=1))
        self.assertIsNone(job.poll())
        hold.unlink()
        self.assertEqual(job.wait(timeout=5), 0)

    def test_stop_leaves_a_phone_alone_once_files_are_sent(self):
        hold = self.hold(self.local, "hold-phone-build")
        job = self.start(self.local, "nix run", "build", "phone")
        self.assertIn("Stopped.", self.call("update", "phone", "--stop"))
        self.assertEqual(job.wait(timeout=5), 130)
        hold.unlink()
        hold = self.hold(self.local, "hold-phone")
        # The first job's log has the marker too if it slipped through.
        job = self.start(self.local, "== Sending it to the phone", "build", "phone")
        self.assertIn("already installing", self.call("build", "--stop", code=1))
        hold.unlink()
        self.assertEqual(job.wait(timeout=5), 0)

    def test_stopped_clean_skips_the_remaining_steps_and_the_trash(self):
        (self.root / "bin/docker").symlink_to("stub")
        trash = self.local / ".local/share/Trash/files/keep"
        trash.parent.mkdir(parents=True)
        trash.touch()
        self.hold(self.local, "hold-clean")
        job = self.start(self.local, "nix-collect-garbage --delete-older-than", "clean", "--deep")
        self.assertIn("Stopped.", self.call("security-update", "--stop"))
        self.assertEqual(job.wait(timeout=5), 130)
        self.assertTrue(trash.exists())
        calls = (self.local / "calls").read_text()
        self.assertNotIn("docker ", calls)
        self.assertNotIn("nix-store --optimise", calls)
        self.assertNotIn("journalctl", calls)

    def test_stopped_security_update_publishes_nothing(self):
        self.security_fixture()
        self.hold(self.local, "hold-build")
        # The root build repeats the candidate after it was published.
        (self.local / "Matrix/flake.lock").write_bytes((self.root / "candidate").read_bytes())
        job = self.start(self.local, "building nebuchadnezzar", "security-update")
        self.call("update", "--stop")
        self.assertEqual(job.wait(timeout=5), 130)
        self.assertFalse((self.local / "announcements").exists())
        self.assertNotIn("nixos-rebuild switch", (self.local / "calls").read_text())
        self.assertEqual(list((self.root / "tmp").iterdir()), [])
        service = self.timers[self.local.name]["services"]["matrix-security-update"]
        self.assertIn("130", service["serviceConfig"]["SuccessExitStatus"].split())

    def test_stop_checks_the_target_and_requires_worker_details(self):
        self.assertIn("Nothing to stop", self.call("build", "--stop"))
        hold = self.hold(self.local, "hold-build")
        job = self.start(self.local, "building nebuchadnezzar", "update")
        self.assertIn("matrix update nebuchadnezzar", self.call("build", "phone", "--stop", code=1))
        # A job from before this option existed only recorded its log.
        current = self.local / ".local/state/matrix/builds/current"
        saved = current.read_text()
        current.write_text(saved.splitlines()[0] + "\n")
        self.assertIn("older matrix command", self.call("update", "--stop", code=1))
        self.assertIsNone(job.poll())
        hold.unlink()
        self.assertEqual(job.wait(timeout=5), 0)

    def test_automatic_clean_stays_stopped_until_the_disk_recovers(self):
        hold = self.hold(self.local, "hold-clean")
        script = self.timers[self.local.name]["services"]["matrix-auto-clean"]["script"]
        script = script.replace("/bin/matrix", '"$FIXTURE/bin/matrix"')
        env = dict(self.env, XDG_RUNTIME_DIR=str(self.local), DISK_PERCENT="99")
        job = self.enterContext(sp.Popen(["bash", "-c", script], cwd=self.root, env=env, stdin=sp.DEVNULL,
                                         stdout=sp.PIPE, stderr=sp.STDOUT, text=True))
        calls = self.local / "calls"
        for _ in range(100):
            if calls.exists() and "nix-collect-garbage" in calls.read_text():
                break
            time.sleep(0.03)
        self.call("clean", "--stop")
        output = job.communicate(timeout=5)[0]
        self.assertEqual(job.returncode, 0, output)
        self.assertIn("Stopped by hand", output)
        hold.unlink()
        self.auto_clean(self.local, 99)
        self.assertEqual(calls.read_text().count("sudo -n "), 1)
        self.auto_clean(self.local, 90)
        self.auto_clean(self.local, 99)
        self.assertEqual(calls.read_text().count("sudo -n "), 2)

    def test_failed_result_is_red_here_and_from_another_host(self):
        for home in (self.local, self.remote):
            with self.subTest(host=home.name):
                line = f"matrix build {home.name} finished (exit 17)"
                output = self.call("build", home.name, RED=">", REBUILD_RC="17", code=17)
                self.assertIn(f">{line}<\n", output)
                self.assertNotIn(f">{line}", self.call("build", home.name, REBUILD_RC="17", code=17))
                self.assertIn("\nmatrix build " + home.name + " finished (exit 0)\n",
                              self.call("build", home.name, RED=">"))
                for log in (home / ".local/state/matrix/builds").glob("*.log"):
                    self.assertNotIn(">matrix", log.read_text())

    def test_log_shows_the_last_job_of_that_kind_without_starting_one(self):
        self.assertIn("No saved matrix build log", self.call("build", "--log", code=1))
        self.assertFalse((self.local / "calls").exists())
        for home in (self.local, self.remote):
            with self.subTest(host=home.name):
                self.call("build", home.name)
                self.call("build", home.name, REBUILD_RC="17", code=17)
                self.call("update", home.name)
                calls = (home / "calls").read_text()
                # The newer update shares the build logs' name. A failed job's log still shows fine.
                output = self.call("build", home.name, "--log", RED=">")
                self.assertIn(f">matrix build {home.name} finished (exit 17)<\n", output)
                self.assertNotIn("matrix update", output)
                self.assertIn(f"matrix update {home.name} finished (exit 0)\n", self.call("update", "--log", home.name))
                self.call("clean", home.name, "--log", code=1)
                self.assertEqual((home / "calls").read_text(), calls)
        self.call("build", "phone")
        self.assertIn("matrix build phone finished", self.call("build", "--log"))
        self.assertIn("matrix build phone finished", self.call("build", "phone", "--log"))
        self.assertIn("finished (exit 17)", self.call("build", "mjolnir", "--log"))
        self.call("build", "--log", "--stop", code=2)

    def test_log_of_a_running_job_shows_progress_and_returns(self):
        hold = self.hold(self.local, "hold-build")
        job = self.start(self.local, "building nebuchadnezzar", "build")
        output = self.call("build", "--log")
        self.assertIn("building nebuchadnezzar", output)
        self.assertIn("still running", output)
        self.assertIsNone(job.poll())
        hold.unlink()
        self.assertEqual(job.wait(timeout=5), 0)
        self.assertNotIn("still running", self.call("build", "--log"))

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
        self.assertIn("nix-collect-garbage \n", (self.local / "calls").read_text())

    def test_interrupted_phone_switch_keeps_exit_status_and_suggests_usb_only_for_ssh(self):
        output = self.call("build", "mobile", PHONE_RC="255", code=255)
        self.assertIn("matrix health check-android", output)
        self.assertIn("matrix build mobile adb", output)
        self.assertIn("finished (exit 255)", output)
        calls = (self.local / "calls").read_text().splitlines()
        self.assertEqual(sum(line.startswith("nix run ") for line in calls), 1)
        for target, variable, code in [("mobile", "BEFORE_SEND_RC", 255),
                                       ("mobile", "PHONE_RC", 1), ("phone", "PHONE_RC", 255)]:
            output = self.call("build", target, code=code, **{variable: str(code)})
            self.assertNotIn("matrix health check-android", output)

    def test_phone_targets_and_bad_arguments(self):
        self.call("build", "phone")
        self.call("build", "phone", "adb")
        self.call("build", "mobile", "adb:chosen", USB_RC="1")
        calls = (self.local / "calls").read_text()
        self.assertIn("--target-host adb:192.0.2.2:5555", calls)
        self.assertIn("--target-host adb:example-usb\n", calls)
        self.assertIn("--target-host adb:chosen\n", calls)
        self.assertEqual(calls.count("sync-config phone\n"), 2)
        self.assertEqual(calls.count("sync-config mobile\n"), 1)
        self.assertEqual(calls.count("adb -d get-serialno"), 1)
        self.assertNotIn("nixos-rebuild", calls)
        self.assertNotIn("sudo ", calls)
        for args in [("clean", "phone"), ("update", "unknown"), ("build", "bad;name"),
                     ("build", "mjolnir", "extra"), ("--on-host", "mjolnir", "build")]:
            self.call(*args, code=2)
        self.assertEqual(calls, (self.local / "calls").read_text())

    def test_usb_build_needs_one_authorized_device_before_starting_nixup(self):
        for env in ({"USB_RC": "1"}, {"USB_SERIAL": "unknown"}, {"USB_STATE": "unauthorized"},
                    {"USB_STATE": "offline"}, {"USB_SERIAL": "two\nphones"}):
            output = self.call("build", "mobile", "adb", code=1, **env)
            self.assertIn("adb devices", output)
            self.assertIn("matrix build mobile adb:<serial>", output)
        self.assertNotIn("nix run ", (self.local / "calls").read_text())

    def test_wrong_branch_or_local_lock_changes_stop_the_update(self):
        self.call("update", BRANCH="other", code=1)
        (self.local / "Matrix/changed").touch()
        self.call("update", code=1)
        calls = (self.local / "calls").read_text()
        self.assertNotIn("git push", calls)
        self.assertNotIn("flake update", calls)


if __name__ == "__main__":
    unittest.main()
