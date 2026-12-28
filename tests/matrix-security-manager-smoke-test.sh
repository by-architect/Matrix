#!/usr/bin/env bash
# Smoke test for the `matrix` and `security-manager` CLIs
# (modules/system/apps/{matrix,security-manager}/default.nix).
#
# Builds both packages standalone against a minimal NixOS eval harness
# (forcing pkgs.writeShellApplication's embedded shellcheck to run, the
# same check `nix build`/`nixos-rebuild` would do on a real host) and then
# exercises the parts of each CLI that don't require real SSH connectivity
# to mjolnir/nebuchadnezzar/osiris: usage/argument-error paths, and the
# read/write commands that only touch local files (`matrix config sync`,
# `security-manager config network-device rename` + `security-manager list network-device`)
# against seeded fake data in an isolated HOME.
#
# Run directly: ./tests/matrix-security-manager-smoke-test.sh
# (needs `nix` on PATH; everything else is fetched/built by Nix itself)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAILURES=0
PASS_COUNT=0

# The host these evals pretend to be, and its user. Both modules under test
# read this host's data themselves (its vault note matrix-host-<host>, through
# matrix/helpers/host-data.nix), so the harness has to agree with it about who
# owns the machine — hence the user name is read from there rather than
# written out a second time here.
TEST_HOST="nebuchadnezzar"
TEST_USER="$(nix eval --impure --raw --expr \
  "(import $REPO_ROOT/matrix/helpers/host-data.nix { }).$TEST_HOST.user.name")"

# Where the sync CLI built for this suite writes its log — never the real one:
# the module's default is this host's live sync log.
SMOKE_SYNC_LOG="${TMPDIR:-/tmp}/matrix-smoke-sync-log.json"

pass() { PASS_COUNT=$((PASS_COUNT + 1)); echo "  ok: $1"; }
fail() { FAILURES=$((FAILURES + 1)); echo "  FAIL: $1" >&2; }

assert_contains() {
  local desc="$1" haystack="$2" needle="$3"
  if echo "$haystack" | grep -qF "$needle"; then
    pass "$desc"
  else
    fail "$desc (expected to find: $needle)"
  fi
}

assert_exit_code() {
  local desc="$1" expected="$2" actual="$3"
  if [ "$actual" = "$expected" ]; then
    pass "$desc"
  else
    fail "$desc (expected exit $expected, got $actual)"
  fi
}

echo "== Building matrix and security-manager (forces embedded shellcheck) =="

build_cli() {
  local module="$1" pname="$2"
  nix build --impure --no-link --print-out-paths --expr "
    let
      pkgs = import <nixpkgs> {};
      eval = import (pkgs.path + \"/nixos/lib/eval-config.nix\") {
        system = \"x86_64-linux\";
        modules = [
          # Importing a module is what turns it on.
          ${REPO_ROOT}/modules/system/services/${module}/default.nix
          # A real hostName, because these modules read this host's data from
          # its vault note matrix-host-<hostName> (the main user too) — the NixOS
          # default of \"nixos\" has no such note and the module fails to
          # evaluate.
          { networking.hostName = \"${TEST_HOST}\"; }
        ];
      };
    # The CLI comes from the module's read-only \`package\` option, not from
    # environment.systemPackages: these commands are reached through
    # \`matrix sync\` / \`matrix security\` now and are no longer on PATH, so
    # systemPackages does not contain them. The derivation is the same one
    # matrix exec's, which is exactly what this suite should be testing.
    in eval.config.services.${module}.package
  " 2>&1 | tail -1
}

MATRIX_OUT="$(build_cli matrix matrix)"
SMITH_OUT="$(build_cli security-manager security-manager)"

# Built here, with the other packages, because everything below runs with
# HOME pointed at a scratch directory — and `nix build` needs the real one
# for its cache and config.
# sync-backup-manager is a home-manager service, so it is evaluated through
# home-manager rather than nixos/lib/eval-config.nix. The flake input is where
# home-manager's lib comes from — getFlake rather than a second checkout, so
# the suite tests the same home-manager this repo actually builds with.
SERAPH_OUT="$(nix build --impure --no-link --print-out-paths --expr "
  let
    flake = builtins.getFlake \"${REPO_ROOT}\";
    pkgs = import <nixpkgs> {};
    hm = flake.inputs.home-manager.lib.homeManagerConfiguration {
      inherit pkgs;
      extraSpecialArgs = { hostName = \"${TEST_HOST}\"; };
      modules = [
        ${REPO_ROOT}/matrix/home/sync-backup-manager/default.nix
        { home.username = \"${TEST_USER}\";
          home.homeDirectory = \"/home/${TEST_USER}\";
          home.stateVersion = \"25.05\";
          services.sync-backup-manager = {
            logPath = \"${SMOKE_SYNC_LOG}\";
            pairs = [ {
              name = \"demo-pair\";
              source = { path = \"/var/log/matrix\"; };
              target = { host = \"mjolnir\"; path = \"/srv/logs\"; };
              interval = \"30min\";
              silent = true;
            } ];
            backups = [ {
              name = \"demo-backup\";
              source = \"/home/test/Documents\";
              repository = \"/srv/backup/demo\";
              interval = \"1d\";
            } ];
          };
        }
      ];
    };
  in hm.config.services.sync-backup-manager.package
" 2>&1 | tail -1)"



if [ -x "$MATRIX_OUT/bin/matrix" ]; then
  pass "matrix builds and shellcheck passes"
else
  fail "matrix failed to build"
fi

if [ -x "$SMITH_OUT/bin/security-manager" ]; then
  pass "security-manager builds and shellcheck passes"
else
  fail "security-manager failed to build"
fi

MATRIX="$MATRIX_OUT/bin/matrix"
SMITH="$SMITH_OUT/bin/security-manager"

# Isolated HOME so this test never touches the real
# ~/.local/share/matrix/{log,security-manager} data on the machine running it.
export HOME
# Kept for the nix builds further down, which need the real cache and config.
REAL_HOME="$HOME"
HOME="$(mktemp -d)"
trap 'rm -rf "$HOME"' EXIT

# security-manager is a system service now, so its state lives under /var/lib. The
# _OVERRIDE hooks point it at this sandbox instead of the real thing.
export SMITH_STATE_DIR_OVERRIDE="$HOME/security-manager-state"
# These must use the SAME filename shape the module generates —
# <host>-network_devices.json — not a shape invented for the test. They used to
# say devices-<host>.json, which is what the reader's glob expected long after
# the module had moved on, so the suite passed while `list network-device`
# found nothing at all on a real host.
export SMITH_STATE_PATH_OVERRIDE="$HOME/security-manager-state/$(hostname)-network_devices.json"
export SMITH_NAMES_PATH_OVERRIDE="$HOME/security-manager-state/$(hostname)-network_device_names.json"
mkdir -p "$SMITH_STATE_DIR_OVERRIDE"

# sync-backup-manager's pairs are per-host options now, written out for matrix to render.
# Seed one so `matrix config sync` has something to show.
export SERAPH_PAIRS_OVERRIDE="$HOME/sync-backup-manager-pairs.json"
cat > "$SERAPH_PAIRS_OVERRIDE" <<'PAIRS'
{"pairs":[{"name":"demo-pair","source":{"path":"/tmp/a"},"target":{"host":"mjolnir","path":"/tmp/b"},"interval":"1h","move":false}]}
PAIRS

echo "== matrix: usage/error paths =="

set +e
OUT="$("$MATRIX" 2>&1)"; CODE=$?
set -e
assert_exit_code "matrix (no args) exits 1" 1 "$CODE"
assert_contains "matrix (no args) prints usage" "$OUT" "Usage: matrix"

set +e
OUT="$("$MATRIX" --help 2>&1)"; CODE=$?
set -e
assert_exit_code "matrix --help exits 0" 0 "$CODE"
assert_contains "matrix --help describes the tool" "$OUT" "Fan out over SSH"
assert_contains "matrix --help lists keys" "$OUT" "keys"

OUT="$("$MATRIX" --json 2>&1)"
if echo "$OUT" | jq -e '.name == "matrix" and (.sections | length > 0)' >/dev/null 2>&1; then
  pass "matrix --json emits the help spec"
else
  fail "matrix --json emits the help spec"
fi

echo "== matrix: color gating =="
OUT="$("$MATRIX" --help 2>&1)"
if printf '%s' "$OUT" | grep -q $'\033'; then
  fail "matrix strips color when not a tty"
else
  pass "matrix strips color when not a tty"
fi
OUT="$(MATRIX_COLOR=always "$MATRIX" keys rmpc 2>&1)"
if printf '%s' "$OUT" | grep -q $'\033'; then
  pass "MATRIX_COLOR=always forces color back on"
else
  fail "MATRIX_COLOR=always forces color back on"
fi

echo "== matrix: usage/error paths (continued) =="

# `matrix log` with no argument now means "every kind" and tails forever, so
# there is nothing to assert about it here without hanging the suite.
set +e
OUT="$("$MATRIX" log bogus 2>&1)"; CODE=$?
set -e
assert_exit_code "matrix log bogus exits 1" 1 "$CODE"
assert_contains "matrix log bogus lists the known kinds" "$OUT" "known kinds:"

# security-manager's kinds have to be reachable from matrix, since security-manager no longer shows
# logs at all — a kind that fell through the move would strand those events.
# The kinds live on `matrix log`'s own screen now, not the front page: they
# were the bulk of what `matrix --help` said, while `matrix log` — the obvious
# thing to type to find out what it takes — started a live tail of everything
# instead of answering.
OUT="$("$MATRIX" log 2>&1)"
for kind in sync file build system login boot network-device storage logger; do
  assert_contains "matrix log documents the '$kind' kind" "$OUT" "$kind"
done

# Recursive help: one declaration answers at every depth.
set +e
OUT="$("$MATRIX" log 2>&1)"; CODE=$?
set -e
assert_exit_code "matrix log with no kind exits 0" 0 "$CODE"
assert_contains "matrix log names itself" "$OUT" "matrix log"
assert_contains "matrix log gives a usage line" "$OUT" "Usage: matrix log"

# The front page should point at the topic rather than leaving it to be
# guessed at.
OUT="$("$MATRIX" --help 2>&1)"
assert_contains "matrix --help lists its topics" "$OUT" "matrix log"

# `all` walks the whole tree, so both screens appear.
OUT="$("$MATRIX" help all 2>&1)"
assert_contains "matrix help all includes the top level" "$OUT" "Usage: matrix <command>"
assert_contains "matrix help all includes the log topic" "$OUT" "Usage: matrix log"

# --json follows the same shape, so a topic is machine-readable too.
OUT="$("$MATRIX" log --json 2>&1)"
if printf '%s' "$OUT" | jq -e '.name == "log" and (.sections | length) > 0' >/dev/null 2>&1; then
  pass "matrix log --json returns that topic"
else
  fail "matrix log --json returns that topic"
fi
if "$MATRIX" --json 2>/dev/null | jq -e '.topics | length > 0' >/dev/null 2>&1; then
  pass "matrix --json carries the topic tree"
else
  fail "matrix --json carries the topic tree"
fi

set +e
OUT="$("$MATRIX" help no-such-topic 2>&1)"; CODE=$?
set -e
assert_exit_code "matrix help <unknown topic> exits 1" 1 "$CODE"
assert_contains "matrix help <unknown topic> says so" "$OUT" "no help for"

set +e
OUT="$("$MATRIX" config bogus 2>&1)"; CODE=$?
set -e
assert_exit_code "matrix config bogus exits 1" 1 "$CODE"

echo "== matrix: every command answers -h, groups show their screen =="

# The user's own example: `matrix health` alone is the list of checks, not a
# run of all of them.
set +e
OUT="$("$MATRIX" health 2>&1)"; CODE=$?
set -e
assert_exit_code "matrix health (no check) exits 0" 0 "$CODE"
assert_contains "matrix health names itself" "$OUT" "matrix health"
assert_contains "matrix health lists check-all" "$OUT" "check-all"
assert_contains "matrix health lists check-system" "$OUT" "check-system"
assert_contains "matrix health lists check-android" "$OUT" "check-android"

OUT="$("$MATRIX" health -h 2>&1)"
assert_contains "matrix health -h is the same screen" "$OUT" "Usage: matrix health"

# A word with no topic of its own still gets a screen, made from its line.
OUT="$("$MATRIX" health check-version -h 2>&1)"
assert_contains "matrix health check-version -h names the check" "$OUT" "matrix health check-version"
assert_contains "matrix health check-version -h keeps the options" "$OUT" "--online"

set +e
OUT="$("$MATRIX" health check-bogus 2>&1)"; CODE=$?
set -e
assert_exit_code "matrix health check-bogus exits 1" 1 "$CODE"

OUT="$("$MATRIX" status 2>&1)"
assert_contains "matrix status lists its views" "$OUT" "current"
OUT="$("$MATRIX" status history -h 2>&1)"
assert_contains "matrix status history -h is its own screen" "$OUT" "Usage: matrix status history"
OUT="$("$MATRIX" log sync -h 2>&1)"
assert_contains "matrix log sync -h describes the kind" "$OUT" "matrix log sync"
OUT="$("$MATRIX" services -h 2>&1)"
assert_contains "matrix services -h answers instead of running" "$OUT" "matrix services"

set +e
OUT="$("$MATRIX" status bogus 2>&1)"; CODE=$?
set -e
assert_exit_code "matrix status bogus exits 1" 1 "$CODE"

echo "== sync-backup-manager: pairs and backups (was matrix config sync) =="

if [ -x "$SERAPH_OUT/bin/sync-backup-manager" ]; then
  pass "sync-backup-manager builds and shellcheck passes"
  SERAPH="$SERAPH_OUT/bin/sync-backup-manager"

  set +e
  OUT="$("$SERAPH" pairs 2>&1)"; CODE=$?
  set -e
  assert_exit_code "sync-backup-manager pairs exits 0" 0 "$CODE"
  assert_contains "sync-backup-manager pairs renders a table border" "$OUT" "╭"
  assert_contains "sync-backup-manager pairs shows the name column header" "$OUT" "name"
  assert_contains "sync-backup-manager pairs shows the declared pair" "$OUT" "demo-pair"

  # The column was always null once pairs became per-host: a host declares
  # only the pairs it runs, so "which host runs this" had one answer.
  if echo "$OUT" | grep -q "runOn"; then
    fail "sync-backup-manager pairs still shows the runOn column"
  else
    pass "sync-backup-manager pairs has no runOn column"
  fi

  # Backups are a separate list from pairs on purpose: a pair mirrors, a
  # backup keeps history. A regression that merged them would show here.
  set +e
  OUT="$("$SERAPH" backups 2>&1)"; CODE=$?
  set -e
  assert_exit_code "sync-backup-manager backups exits 0" 0 "$CODE"
  assert_contains "sync-backup-manager backups lists the declared backup" "$OUT" "demo-backup"
  assert_contains "sync-backup-manager backups shows the repository" "$OUT" "/srv/backup/demo"

  if echo "$OUT" | grep -q "demo-pair"; then
    fail "sync-backup-manager backups leaked a sync pair into the backup table"
  else
    pass "sync-backup-manager backups shows backups only"
  fi

  set +e
  OUT="$("$SERAPH" list nosuchbackup 2>&1)"; CODE=$?
  set -e
  assert_exit_code "sync-backup-manager list <unknown> exits 1" 1 "$CODE"
  assert_contains "sync-backup-manager list <unknown> names the known backups" "$OUT" "demo-backup"

  set +e
  OUT="$("$SERAPH" restore demo-backup 2>&1)"; CODE=$?
  set -e
  assert_exit_code "sync-backup-manager restore without an archive exits 1" 1 "$CODE"
  assert_contains "sync-backup-manager restore says how to find one" "$OUT" "matrix sync list"

  # Restore takes no destination: it puts the archive back where it came
  # from. A third argument would suggest otherwise.
  OUT="$("$SERAPH" --help 2>&1)"
  assert_contains "restore documents no destination argument" "$OUT" "restore <backup> <archive>"
  if echo "$OUT" | grep -q "restore <backup> <archive> \[dir\]"; then
    fail "restore still advertises a destination argument"
  else
    pass "restore advertises no destination argument"
  fi

  set +e
  OUT="$("$SERAPH" backup nosuchbackup 2>&1)"; CODE=$?
  set -e
  assert_exit_code "sync-backup-manager backup <unknown> exits 1" 1 "$CODE"

  # With no arguments it says what there is to do, like every command that
  # only groups others; the tables are `config`, `pairs` and `backups`.
  set +e
  OUT="$("$SERAPH" 2>&1)"; CODE=$?
  set -e
  assert_exit_code "sync-backup-manager with no arguments exits 0" 0 "$CODE"
  assert_contains "sync-backup-manager with no arguments shows its help" "$OUT" "Usage: matrix sync"
  assert_contains "sync-backup-manager help lists manual-backup" "$OUT" "manual-backup"
  assert_contains "sync-backup-manager help lists restore-sync" "$OUT" "restore-sync"

  # -h at any depth answers for the deepest command it names, past the
  # arguments after it.
  OUT="$("$SERAPH" restore-backup demo-backup some-archive -h 2>&1)"
  assert_contains "restore-backup -h shows its own screen" "$OUT" "Usage: matrix sync restore-backup"
  OUT="$("$SERAPH" list -h 2>&1)"
  assert_contains "list -h shows its line" "$OUT" "Usage: matrix sync list <backup>"

  # config: every host's pairs and backups, from what was built. This host's
  # come from its options (here SERAPH_PAIRS_OVERRIDE); the others from the
  # lists file, so mjolnir appears even though nothing here runs its pairs.
  set +e
  OUT="$("$SERAPH" config 2>&1)"; CODE=$?
  set -e
  assert_exit_code "sync-backup-manager config exits 0" 0 "$CODE"
  assert_contains "config shows this host's pairs" "$OUT" "nebuchadnezzar · sync pairs"
  assert_contains "config shows this host's pair" "$OUT" "demo-pair"
  assert_contains "config shows this host's backups" "$OUT" "demo-backup"
  if "$SERAPH" config --json 2>/dev/null | jq -e '.hosts.nebuchadnezzar.pairs | map(.name) | index("demo-pair") != null' >/dev/null 2>&1; then
    pass "config --json carries every host's lists"
  else
    fail "config --json carries every host's lists"
  fi

  # The menus need a terminal; without one they say which argument to pass.
  set +e
  OUT="$("$SERAPH" manual-sync </dev/null 2>&1)"; CODE=$?
  set -e
  assert_exit_code "manual-sync with no pair and no terminal exits 1" 1 "$CODE"
  assert_contains "manual-sync says which argument to pass" "$OUT" "matrix sync manual-sync <pair>"

  set +e
  OUT="$("$SERAPH" restore-sync no-such-pair 2>&1)"; CODE=$?
  set -e
  assert_exit_code "restore-sync <unknown> exits 1" 1 "$CODE"
  assert_contains "restore-sync <unknown> names the known pairs" "$OUT" "demo-pair"

  # drives: nothing here requires one, which is the good outcome.
  set +e
  OUT="$("$SERAPH" drives 2>&1)"; CODE=$?
  set -e
  assert_exit_code "drives with no requireMount exits 0" 0 "$CODE"
  assert_contains "drives says nothing needs a drive" "$OUT" "no pair or backup here needs a drive"

  # restore-pair: argument handling, then a real round trip. The round trip is
  # the part worth testing — a restore that reports success while copying
  # nothing is the failure mode that matters, so it asserts on the file
  # contents rather than on the exit code.
  set +e
  OUT="$("$SERAPH" restore-pair 2>&1)"; CODE=$?
  set -e
  assert_exit_code "sync-backup-manager restore-pair without a name exits 1" 1 "$CODE"
  assert_contains "sync-backup-manager restore-pair says how to find one" "$OUT" "matrix sync pairs"

  set +e
  OUT="$("$SERAPH" restore-pair no-such-pair 2>&1)"; CODE=$?
  set -e
  assert_exit_code "sync-backup-manager restore-pair <unknown> exits 1" 1 "$CODE"
  assert_contains "sync-backup-manager restore-pair <unknown> names the known pairs" "$OUT" "demo-pair"

  RP="$HOME/restore-pair"
  mkdir -p "$RP/src" "$RP/dst/.hidden"
  printf 'stale\n' > "$RP/src/keep.txt"
  printf 'survivor\n' > "$RP/dst/keep.txt"
  printf 'h\n' > "$RP/dst/.hidden/h.txt"
  cat > "$RP/pairs.json" <<EOF
{"pairs":[{"name":"probe","source":{"path":"$RP/src"},"target":{"path":"$RP/dst"},"interval":"1h"}]}
EOF
  set +e
  OUT="$(SERAPH_PAIRS_OVERRIDE="$RP/pairs.json" "$SERAPH" restore-pair probe 2>&1)"; CODE=$?
  set -e
  assert_exit_code "sync-backup-manager restore-pair exits 0" 0 "$CODE"
  if [ "$(cat "$RP/src/keep.txt")" = "survivor" ]; then
    pass "sync-backup-manager restore-pair overwrites the source from the target"
  else
    fail "sync-backup-manager restore-pair overwrites the source from the target"
  fi
  if [ -f "$RP/src/.hidden/h.txt" ]; then
    pass "sync-backup-manager restore-pair restores hidden entries too"
  else
    fail "sync-backup-manager restore-pair restores hidden entries too"
  fi
  assert_contains "sync-backup-manager restore-pair logs the restore" "$OUT" "restored probe"

  # restore-sync is restore-pair with a question first. With no terminal to
  # ask on it restores nothing; --yes answers the question.
  printf 'stale-again\n' > "$RP/src/keep.txt"
  set +e
  OUT="$(SERAPH_PAIRS_OVERRIDE="$RP/pairs.json" "$SERAPH" restore-sync probe </dev/null 2>&1)"; CODE=$?
  set -e
  assert_exit_code "restore-sync without a terminal or --yes exits 1" 1 "$CODE"
  if [ "$(cat "$RP/src/keep.txt")" = "stale-again" ]; then
    pass "restore-sync without an answer leaves the source alone"
  else
    fail "restore-sync without an answer leaves the source alone"
  fi
  set +e
  OUT="$(SERAPH_PAIRS_OVERRIDE="$RP/pairs.json" "$SERAPH" restore-sync probe --yes 2>&1)"; CODE=$?
  set -e
  assert_exit_code "restore-sync --yes exits 0" 0 "$CODE"
  if [ "$(cat "$RP/src/keep.txt")" = "survivor" ]; then
    pass "restore-sync --yes copies the target back over the source"
  else
    fail "restore-sync --yes copies the target back over the source"
  fi

  # The bootstrap must not depend on a watcher having run first, and — the
  # case that was silently permanent — must repair a zero-byte state file
  # rather than accept it. jq reading an empty file exits 0 with no output, so
  # a read-modify-write cycle writes the empty file straight back.
  BOOT="$HOME/security-manager-bootstrap"
  rm -rf "$BOOT"; mkdir -p "$BOOT"
  set +e
  OUT="$(SMITH_STATE_DIR_OVERRIDE="$BOOT" \
         SMITH_STATE_PATH_OVERRIDE="$BOOT/testhost-network_devices.json" \
         SMITH_NAMES_PATH_OVERRIDE="$BOOT/testhost-network_device_names.json" \
         "$SMITH_OUT/bin/security-manager" list network-device 2>&1)"; CODE=$?
  set -e
  assert_exit_code "security-manager list copes with an empty state directory" 0 "$CODE"
  if [ -s "$BOOT/testhost-network_device_names.json" ] && jq -e . "$BOOT/testhost-network_device_names.json" >/dev/null 2>&1; then
    pass "security-manager creates a valid names file when none exists"
  else
    fail "security-manager creates a valid names file when none exists"
  fi

  printf '' > "$BOOT/testhost-network_device_names.json"
  set +e
  OUT="$(SMITH_STATE_DIR_OVERRIDE="$BOOT" \
         SMITH_STATE_PATH_OVERRIDE="$BOOT/testhost-network_devices.json" \
         SMITH_NAMES_PATH_OVERRIDE="$BOOT/testhost-network_device_names.json" \
         "$SMITH_OUT/bin/security-manager" config network-device rename ab:cd:ef:00:00:01 zero-byte 2>&1)"; CODE=$?
  set -e
  assert_exit_code "security-manager rename recovers from a zero-byte names file" 0 "$CODE"
  if [ "$(jq -r '."ab:cd:ef:00:00:01".name' "$BOOT/testhost-network_device_names.json")" = "zero-byte" ]; then
    pass "security-manager rename persists after repairing the file"
  else
    fail "security-manager rename persists after repairing the file"
  fi

  # Names are merged across hosts, newest rename winning, so a rename made on
  # one machine is not silently replaced by an older one from another.
  printf '{"ab:cd:ef:00:00:02":{"name":"older","at":"2020-01-01T00:00:00+00:00"}}\n' \
    > "$BOOT/otherhost-network_device_names.json"
  printf '{"ab:cd:ef:00:00:03":"legacy-plain-string"}\n' > "$BOOT/names.json"
  cat > "$BOOT/testhost-network_devices.json" <<'DEVEOF'
{"ab:cd:ef:00:00:02":{"first_seen":"2026-01-01T00:00:00+00:00","last_seen":"2026-01-02T00:00:00+00:00","joins":3,"host":"testhost","last_ssid":"Net","ssids":{"Net":3}},
 "ab:cd:ef:00:00:03":{"first_seen":"2026-01-01T00:00:00+00:00","last_seen":"2026-01-02T00:00:00+00:00","joins":1,"host":"testhost","last_ssid":"Net","ssids":{"Net":1}}}
DEVEOF
  set +e
  OUT="$(SMITH_STATE_DIR_OVERRIDE="$BOOT" \
         SMITH_STATE_PATH_OVERRIDE="$BOOT/testhost-network_devices.json" \
         SMITH_NAMES_PATH_OVERRIDE="$BOOT/testhost-network_device_names.json" \
         "$SMITH_OUT/bin/security-manager" list network-device 2>&1)"; CODE=$?
  set -e
  assert_contains "names from another host are merged in" "$OUT" "older"
  assert_contains "pre-merge plain-string names still resolve" "$OUT" "legacy-plain-string"
else
  fail "sync-backup-manager failed to build: $SERAPH_OUT"
fi


echo "== security-manager: usage/error paths =="

# No command compares every machine: this one is measured here, the others
# are asked over SSH (from this scratch HOME they do not answer, which the
# table says rather than failing), and it points at the help.
set +e
OUT="$("$SMITH" 2>&1)"; CODE=$?
set -e
assert_exit_code "security-manager (no args) exits 0" 0 "$CODE"
assert_contains "security-manager (no args) compares every machine" "$OUT" "shield: every machine"
assert_contains "security-manager (no args) shows this host" "$OUT" "$(hostname)"
assert_contains "security-manager (no args) points at the help" "$OUT" "matrix security -h"

# The usage line names the command you can actually type. The binary is not
# on PATH any more — it is reached as `matrix security` — and displayName on
# mkApp is what keeps the one declared help honest about that.
set +e
OUT="$("$SMITH" -h 2>&1)"; CODE=$?
set -e
assert_exit_code "security-manager -h exits 0" 0 "$CODE"
assert_contains "security-manager -h prints usage" "$OUT" "Usage: matrix security"
assert_contains "security-manager -h lists network" "$OUT" "network"
assert_contains "security-manager -h lists shield" "$OUT" "shield"
assert_contains "security-manager -h lists compare" "$OUT" "compare"

# Every group shows its own screen when given nothing, and -h works at any
# depth, past the arguments of the command it is asked about.
set +e
OUT="$("$SMITH" network 2>&1)"; CODE=$?
set -e
assert_exit_code "security-manager network (no subcommand) exits 0" 0 "$CODE"
assert_contains "security-manager network shows its usage" "$OUT" "Usage: matrix security network"
set +e
OUT="$("$SMITH" shield 2>&1)"; CODE=$?
set -e
assert_exit_code "security-manager shield (no subcommand) exits 0" 0 "$CODE"
assert_contains "security-manager shield shows its usage" "$OUT" "Usage: matrix security shield"
OUT="$("$SMITH" network rename aa:bb:cc:dd:ee:ff -h 2>&1)"
assert_contains "security-manager network rename <mac> -h is rename's screen" "$OUT" "matrix security network rename <mac> <name>"
OUT="$("$SMITH" shield login -h 2>&1)"
assert_contains "security-manager shield login -h is login's screen" "$OUT" "matrix security shield login"
# shield vpn and shield tor are their own commands where they are set up, and
# say plainly where they are not — this harness has neither module.
for what in vpn tor; do
  set +e
  OUT="$("$SMITH" shield "$what" 2>&1)"; CODE=$?
  set -e
  assert_exit_code "security-manager shield $what (not here) exits 0" 0 "$CODE"
  assert_contains "security-manager shield $what says it is not set up" "$OUT" "not set up"
  set +e
  OUT="$("$SMITH" shield "$what" status 2>&1)"; CODE=$?
  set -e
  assert_exit_code "security-manager shield $what status (not here) exits 1" 1 "$CODE"
done

set +e
OUT="$("$SMITH" --help 2>&1)"; CODE=$?
set -e
assert_exit_code "security-manager --help exits 0" 0 "$CODE"
assert_contains "security-manager --help describes the tool" "$OUT" "network-device inventory"
assert_contains "security-manager --help lists list network-device" "$OUT" "list network-device"

# security-manager no longer shows logs; it points at matrix instead of failing silently.
set +e
OUT="$("$SMITH" log login 2>&1)"; CODE=$?
set -e
assert_exit_code "security-manager log exits 1" 1 "$CODE"
assert_contains "security-manager log points at matrix log" "$OUT" "matrix log"

set +e
OUT="$("$SMITH" list bogus 2>&1)"; CODE=$?
set -e
assert_exit_code "security-manager list bogus exits 1" 1 "$CODE"

set +e
OUT="$("$SMITH" config network-device 2>&1)"; CODE=$?
set -e
assert_exit_code "security-manager config network-device (no subcommand) exits 1" 1 "$CODE"

set +e
OUT="$("$SMITH" config network-device rename 2>&1)"; CODE=$?
set -e
assert_exit_code "security-manager config network-device rename (missing args) exits 1" 1 "$CODE"

echo "== security-manager: network-device rename + list round-trip (local file only, no SSH) =="

FAKE_MAC="aa:bb:cc:dd:ee:ff"
FAKE_NAME="Test Device"

set +e
OUT="$("$SMITH" config network-device rename "$FAKE_MAC" "$FAKE_NAME" 2>&1)"; CODE=$?
set -e
assert_exit_code "security-manager config network-device rename exits 0" 0 "$CODE"
assert_contains "security-manager config network-device rename echoes the mapping" "$OUT" "$FAKE_NAME"

NAMES_FILE="$SMITH_NAMES_PATH_OVERRIDE"
if [ -f "$NAMES_FILE" ] && grep -qF "$FAKE_NAME" "$NAMES_FILE"; then
  pass "rename persisted to <host>-network_device_names.json"
else
  fail "rename did not persist to <host>-network_device_names.json"
fi

# Seed the running device inventory for the current host so `security-manager list
# network-device` has local data to render without real network access.
#
# This is STATE, not a log: the watcher maintains a running per-MAC total
# because a total cannot be rebuilt from a window of the journal. `security-manager list`
# reads it directly, plus one SSH read per other declared host.
CURRENT_HOST="$(hostname)"
STATE_FILE="$SMITH_STATE_PATH_OVERRIDE"
mkdir -p "$(dirname "$STATE_FILE")"
cat > "$STATE_FILE" <<EOF
{"$FAKE_MAC":{"first_seen":"2026-01-01T00:00:00Z","last_seen":"2026-01-02T00:00:00Z","joins":7,"host":"$CURRENT_HOST"}}
EOF

set +e
OUT="$(timeout 15 "$SMITH" list network-device 2>&1)"; CODE=$?
set -e
assert_exit_code "security-manager list network-device exits 0" 0 "$CODE"
assert_contains "security-manager list network-device shows the seeded mac" "$OUT" "$FAKE_MAC"
assert_contains "security-manager list network-device shows the renamed device" "$OUT" "$FAKE_NAME"

echo "== security-manager: network list, filters and rename =="

# A second device with an address, as the watcher records them now.
cat > "$STATE_FILE" <<EOF
{"$FAKE_MAC":{"first_seen":"2026-01-01T00:00:00Z","last_seen":"2026-01-02T00:00:00Z","joins":7,"host":"$CURRENT_HOST"},
 "11:22:33:44:55:66":{"first_seen":"2026-01-01T00:00:00Z","last_seen":"2026-01-03T00:00:00Z","joins":2,"host":"$CURRENT_HOST","last_ssid":"HomeNet","ssids":{"HomeNet":2},"last_ip":"192.168.1.42","ips":["192.168.1.42"]}}
EOF

OUT="$("$SMITH" network list 2>&1)"
assert_contains "network list shows the recorded address" "$OUT" "192.168.1.42"
OUT="$("$SMITH" network list 192.168.1.42 2>&1)"
assert_contains "network list <ip> finds that device" "$OUT" "11:22:33:44:55:66"
if printf '%s' "$OUT" | grep -qF "$FAKE_MAC"; then
  fail "network list <ip> leaves the other devices out"
else
  pass "network list <ip> leaves the other devices out"
fi
OUT="$("$SMITH" network list homenet 2>&1)"
assert_contains "network list <wifi> matches the network, ignoring case" "$OUT" "11:22:33:44:55:66"
OUT="$("$SMITH" network list "test dev" 2>&1)"
assert_contains "network list <name> matches the name" "$OUT" "$FAKE_MAC"
if "$SMITH" network list --json 2>/dev/null | jq -e 'length == 2 and (map(.mac) | index("11:22:33:44:55:66")) != null' >/dev/null 2>&1; then
  pass "network list --json is an array of every device"
else
  fail "network list --json is an array of every device"
fi

# Upper case is how a MAC is often copied from a router page; the watcher
# records them lower case, so the name has to land on the lower case form.
OUT="$("$SMITH" network rename 11:22:33:44:55:66 Printer 2>&1)"
assert_contains "network rename <mac> <name> echoes the mapping" "$OUT" "Printer"
"$SMITH" network rename AA:BB:CC:DD:EE:FF "Renamed Device" >/dev/null 2>&1
OUT="$("$SMITH" network list 2>&1)"
assert_contains "network rename lowercases the mac" "$OUT" "Renamed Device"
# A name of - removes it, and the removal wins over the older name.
"$SMITH" network rename 11:22:33:44:55:66 - >/dev/null 2>&1
if "$SMITH" network list --json 2>/dev/null | jq -e '.[] | select(.mac == "11:22:33:44:55:66") | .name == ""' >/dev/null 2>&1; then
  pass "network rename <mac> - removes the name"
else
  fail "network rename <mac> - removes the name"
fi
# Without a terminal there is no menu to pick from: it must fail, not hang.
# setsid, so the suite's own terminal (when it has one) is not there to ask.
set +e
OUT="$(timeout 10 setsid -w "$SMITH" network rename </dev/null 2>&1)"; CODE=$?
set -e
assert_exit_code "network rename with no mac and no terminal exits 1" 1 "$CODE"

echo "== security-manager: trusted Wi-Fi =="
"$SMITH" network trust HomeNet >/dev/null 2>&1
if "$SMITH" network wifi --json 2>/dev/null | jq -e '.[] | select(.wifi == "HomeNet") | .trusted' >/dev/null 2>&1; then
  pass "network trust <wifi> marks it"
else
  fail "network trust <wifi> marks it"
fi
"$SMITH" network untrust HomeNet >/dev/null 2>&1
if "$SMITH" network wifi --json 2>/dev/null | jq -e 'all(.[]; .trusted | not)' >/dev/null 2>&1; then
  pass "network untrust <wifi> takes it back"
else
  fail "network untrust <wifi> takes it back"
fi

echo "== security-manager: shield (this host, read-only) =="

# What the shield reads is this machine's own state, so only the shape is
# asserted: every command runs, and the JSON forms parse.
if timeout 30 "$SMITH" shield port --json 2>/dev/null | jq -e 'type == "array"' >/dev/null 2>&1; then
  pass "shield port --json is an array"
else
  fail "shield port --json is an array"
fi
if timeout 60 "$SMITH" shield general --json 2>/dev/null | jq -e '.firewall and .ports and .ssh' >/dev/null 2>&1; then
  pass "shield general --json reports firewall, ports and ssh"
else
  fail "shield general --json reports firewall, ports and ssh"
fi
set +e
OUT="$(timeout 30 "$SMITH" shield sessions 2>&1)"; CODE=$?
set -e
assert_exit_code "shield sessions exits 0" 0 "$CODE"
set +e
OUT="$("$SMITH" shield login --since nonsense-time 2>&1)"; CODE=$?
set -e
assert_exit_code "shield login with an unreadable --since exits 1" 1 "$CODE"

echo
echo "== sync-backup-manager: a real local pair run (regression: read_counters) =="

# Build the runner of two local pairs, point everything at a scratch folder
# and run them for real. A successful copy must log `success`; a pair whose
# drive is not mounted must skip with `warn` and exit 75 (the code systemd is
# told not to restart), never fail or crash.
PAIR_DIR="${SMOKE_TMP_ROOT:-${TMPDIR:-/tmp}}/matrix-smoke-pair"
rm -rf "$PAIR_DIR"
mkdir -p "$PAIR_DIR/src/sub" "$PAIR_DIR/dst" "$PAIR_DIR/not-a-mount"
echo one > "$PAIR_DIR/src/a.txt"
echo two > "$PAIR_DIR/src/sub/b.txt"

PAIR_OUT="$(HOME="$REAL_HOME" nix build --impure --no-link --print-out-paths --expr "
  let
    flake = builtins.getFlake \"${REPO_ROOT}\";
    pkgs = import <nixpkgs> {};
    hm = flake.inputs.home-manager.lib.homeManagerConfiguration {
      inherit pkgs;
      extraSpecialArgs = { hostName = \"${TEST_HOST}\"; };
      modules = [
        ${REPO_ROOT}/matrix/home/sync-backup-manager/default.nix
        { home.username = \"${TEST_USER}\";
          home.homeDirectory = \"/home/${TEST_USER}\";
          home.stateVersion = \"25.05\";
          services.sync-backup-manager = {
            logPath = \"${PAIR_DIR}/log.json\";
            backups = [ ];
            pairs = [
              { name = \"smoke-local\"; interval = \"1d\";
                source = { path = \"${PAIR_DIR}/src\"; };
                target = { path = \"${PAIR_DIR}/dst\"; }; }
              { name = \"smoke-unmounted\"; interval = \"1d\";
                requireMount = \"${PAIR_DIR}/not-a-mount\";
                source = { path = \"${PAIR_DIR}/src\"; };
                target = { path = \"${PAIR_DIR}/not-a-mount/dst\"; }; }
            ];
          };
        }
      ];
    };
    # home-manager keeps ExecStart as a list; the runner is its only entry.
    unit = name: builtins.head (pkgs.lib.toList
      hm.config.systemd.user.services.\"matrix-sync-backup-manager-sync-\${name}\".Service.ExecStart);
  in pkgs.writeShellScriptBin \"smoke-pairs\" ''
    case \"\$1\" in
      local) exec \${unit \"smoke-local\"} ;;
      unmounted) exec \${unit \"smoke-unmounted\"} ;;
    esac
  ''
" 2>&1 | tail -1)" || true

if [ -x "$PAIR_OUT/bin/smoke-pairs" ]; then
  pass "local pair runners build"
  CODE=0
  "$PAIR_OUT/bin/smoke-pairs" local >/dev/null 2>&1 || CODE=$?
  assert_exit_code "a local pair exits 0" 0 "$CODE"
  if [ -f "$PAIR_DIR/dst/a.txt" ] && [ -f "$PAIR_DIR/dst/sub/b.txt" ]; then
    pass "a local pair copies every file"
  else
    fail "a local pair copies every file (target: $(find "$PAIR_DIR/dst" -type f | tr '\n' ' '))"
  fi
  if jq -e 'select(.name == "smoke-local" and .status == "success")' "$PAIR_DIR/log.json" >/dev/null 2>&1; then
    pass "a local pair logs success"
  else
    fail "a local pair logs success (log: $(tail -c 300 "$PAIR_DIR/log.json" 2>/dev/null))"
  fi

  CODE=0
  "$PAIR_OUT/bin/smoke-pairs" unmounted >/dev/null 2>&1 || CODE=$?
  assert_exit_code "a pair with its drive missing skips with exit 75" 75 "$CODE"
  if jq -e 'select(.name == "smoke-unmounted" and .status == "warn")' "$PAIR_DIR/log.json" >/dev/null 2>&1; then
    pass "a skipped pair logs one warn"
  else
    fail "a skipped pair logs one warn"
  fi
  if [ -e "$PAIR_DIR/not-a-mount/dst" ]; then
    fail "a skipped pair wrote nothing under the missing drive"
  else
    pass "a skipped pair wrote nothing under the missing drive"
  fi
else
  fail "local pair runners build ($PAIR_OUT)"
fi
rm -rf "$PAIR_DIR"

echo "== summary: $PASS_COUNT passed, $FAILURES failed =="
[ "$FAILURES" -eq 0 ]
