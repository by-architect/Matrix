#!/usr/bin/env bash
# Smoke test for fct, the file change tracker
# (matrix/home/fct).
#
# Builds every fct-* wrapper standalone against nixpkgs, which forces
# pkgs.writeShellApplication's embedded shellcheck to run over lib.sh plus
# each wrapper's own script — the same check nixos-rebuild would do — and then
# exercises them in three layers:
#
#   1. option translation, via FCT_DRY_RUN=1, which prints the command each
#      wrapper resolved to and touches nothing. This is where the fallback
#      gates are checked: a curl piped into jq must NOT become an aria2c call.
#   2. real behaviour in an isolated HOME: cp output is diffed against what
#      GNU cp produces for the same arguments, rm is checked against the
#      FreeDesktop trash spec, and a restore round-trip is verified.
#   3. the journal and the live state directory: every run must leave a
#      well-formed event behind and no orphaned progress file.
#
# Run directly: ./tests/matrix-fct-smoke-test.sh
# (needs `nix` on PATH; everything else is fetched/built by Nix itself)
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FCT_DIR="$REPO_ROOT/matrix/home/fct"
FAILURES=0
PASS_COUNT=0

# The real state folder, read before HOME is swapped for the sandbox below:
# the shim tests need one place the shims do not skip (see SHIM_WORK).
REAL_STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}"

pass() { PASS_COUNT=$((PASS_COUNT + 1)); echo "  ok: $1"; }
fail() { FAILURES=$((FAILURES + 1)); echo "  FAIL: $1" >&2; }

# -e is not optional here: almost every needle in this file starts with "--",
# which grep would otherwise read as one of its own options.
assert_contains() {
  local desc="$1" haystack="$2" needle="$3"
  if echo "$haystack" | grep -qF -e "$needle"; then
    pass "$desc"
  else
    fail "$desc (expected to find: $needle, got: $haystack)"
  fi
}

assert_not_contains() {
  local desc="$1" haystack="$2" needle="$3"
  if echo "$haystack" | grep -qF -e "$needle"; then
    fail "$desc (did NOT expect: $needle, got: $haystack)"
  else
    pass "$desc"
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

echo "== Building every fct wrapper (forces embedded shellcheck) =="

build_app() {
  local name="$1"
  shift
  nix build --impure --no-link --print-out-paths --expr "
    let
      pkgs = import <nixpkgs> {};
      fct = import $FCT_DIR/lib.nix {
        inherit pkgs;
        lib = pkgs.lib;
        hostName = \"testhost\";
        # Only the compiled-in default; every wrapper this suite runs has
        # FCT_LOG_FILE_OVERRIDE set, so nothing is ever written here.
        logPath = \"/nonexistent/fct.json\";
      };
    in fct.mkApp {
      name = \"$name\";
      text = import $FCT_DIR/${name#fct-}-script.nix { };
      runtimeInputs = with pkgs; [ $* ];
    }
  " 2>&1 | tail -1
}

declare -A BIN=()
build_one() {
  local name="$1"
  shift
  local out
  out="$(build_app "$name" "$@")"
  if [ -x "$out/bin/$name" ]; then
    BIN["$name"]="$out/bin/$name"
    pass "$name builds and shellcheck passes"
  else
    fail "$name failed to build: $out"
    BIN["$name"]="/nonexistent/$name"
  fi
}

build_one fct-cp rsync
build_one fct-mv rsync findutils
build_one fct-rm rsync findutils
build_one fct-trash findutils gnugrep
build_one fct-curl aria2 curl
build_one fct-wget aria2 wget
build_one fct-aria2c aria2
build_one fct-torrent aria2
build_one fct-scp rsync openssh
build_one fct-rsync rsync openssh
build_one fct-git-clone git

CP="${BIN[fct-cp]}"
MV="${BIN[fct-mv]}"
RM="${BIN[fct-rm]}"
TRASH="${BIN[fct-trash]}"
CURL="${BIN[fct-curl]}"
WGET="${BIN[fct-wget]}"
SCP="${BIN[fct-scp]}"
GITCLONE="${BIN[fct-git-clone]}"

echo "== Building the PATH shims and fct-note (everywhere.nix) =="

# The same pieces everywhere.nix puts together, built standalone: fct-note,
# and the shim linked under every command name, with the folder's marker.
SHIMS_OUT="$(nix build --impure --no-link --print-out-paths --expr "
  let
    pkgs = import <nixpkgs> {};
    lib = pkgs.lib;
    fct = import $FCT_DIR/lib.nix {
      inherit pkgs lib;
      hostName = \"testhost\";
      logPath = \"/nonexistent/fct.json\";
    };
    note = fct.mkApp {
      name = \"fct-note\";
      text = ''
        FCT_NOTE_LIMIT=50
      '' + import $FCT_DIR/note-script.nix { };
      runtimeInputs = with pkgs; [ findutils gnused ];
    };
    shim = pkgs.writeScript \"fct-shim\" (''
      #!\${pkgs.bash}/bin/bash
    '' + import $FCT_DIR/shim-script.nix {
      notePath = \"\${note}/bin/fct-note\";
      ignore = lib.escapeShellArgs [ \"/ignored-by-test\" ];
    });
  in pkgs.runCommand \"fct-shims\" { } ''
    mkdir -p \$out/bin
    touch \$out/bin/.fct-shims
    for c in cp mv rm rsync scp curl wget aria2c git; do ln -s \${shim} \$out/bin/\$c; done
  ''
" 2>&1 | tail -1)"

if [ -e "$SHIMS_OUT/bin/.fct-shims" ] && [ -x "$SHIMS_OUT/bin/cp" ]; then
  pass "the shims and fct-note build (shellcheck passes on fct-note)"
else
  fail "the shims failed to build: $SHIMS_OUT"
fi

echo "== Building matrix (it provides 'matrix status' and 'matrix log file') =="

MATRIX_OUT="$(nix build --impure --no-link --print-out-paths --expr "
  let
    pkgs = import <nixpkgs> {};
    eval = import (pkgs.path + \"/nixos/lib/eval-config.nix\") {
      system = \"x86_64-linux\";
      modules = [
        $REPO_ROOT/matrix/system/matrix/default.nix
        # A real hostName, because the module reads this host's data from its
        # vault note host-<hostName> — the NixOS default of \"nixos\" has no
        # such note and the module fails to evaluate.
        { networking.hostName = \"nebuchadnezzar\"; }
      ];
    };
  in pkgs.lib.findFirst (p: (p.pname or p.name or \"\") == \"matrix\") null eval.config.environment.systemPackages
" 2>&1 | tail -1)"

if [ -x "$MATRIX_OUT/bin/matrix" ]; then
  pass "matrix builds and shellcheck passes"
else
  fail "matrix failed to build: $MATRIX_OUT"
fi
MATRIX="$MATRIX_OUT/bin/matrix"

# Isolated HOME and runtime dir so nothing here touches the real trash, the
# real ~/.local/share/matrix logs, or the real /run/user/$UID state.
SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
export HOME="$SANDBOX/home"
export XDG_DATA_HOME="$HOME/.local/share"
export XDG_RUNTIME_DIR="$SANDBOX/run"
# Journal window for this run, so a previous run cannot satisfy an assertion.
RUN_STARTED="$(date +%s)"

# The wrappers under test are real, so their events are real journal records.
# Write them under a test-only tag: `matrix log file` reads matrix-fct, and
# without this every test run would leave permanent entries there under a
# fake host name, indistinguishable from real activity.
export FCT_LOG_TAG_OVERRIDE="matrix-fct-test"

# Same reasoning for the file sink: the wrappers now write one JSON record per
# event to MATRIX_LOG_FILE as well as to the journal, and pointing that at the
# sandbox keeps a test run out of the real log.
export FCT_LOG_FILE_OVERRIDE="$SANDBOX/fct-events.json"
mkdir -p "$HOME" "$XDG_RUNTIME_DIR"

WORK="$SANDBOX/work"
mkdir -p "$WORK"
cd "$WORK"

# ---------------------------------------------------------------------------
echo "== cp: option translation (dry run, nothing is touched) =="
# ---------------------------------------------------------------------------

mkdir -p src/sub existing
echo hello > src/a.txt
echo world > src/sub/b.txt
echo plain > file.txt

OUT="$(FCT_DRY_RUN=1 "$CP" -r src existing 2>&1)"
assert_contains "cp into an EXISTING dir keeps the source bare" "$OUT" "src existing/"

OUT="$(FCT_DRY_RUN=1 "$CP" -r src missing-dir 2>&1)"
assert_contains "cp to a MISSING dir adds the source trailing slash" "$OUT" "src/ missing-dir/"

# The trap this guards: rsync reads a trailing slash as "the contents of",
# but cp ignores it entirely, so it has to be stripped or `cp -r dir/ dest/`
# scatters dir's contents across dest instead of putting dir inside it.
OUT="$(FCT_DRY_RUN=1 "$CP" -r src/ existing 2>&1)"
assert_contains "cp strips a trailing slash from the source" "$OUT" "src existing/"

OUT="$(FCT_DRY_RUN=1 "$CP" file.txt copy.txt 2>&1)"
assert_not_contains "cp file->file adds no trailing slash" "$OUT" "copy.txt/"

OUT="$(FCT_DRY_RUN=1 "$CP" -a src arch 2>&1)"
assert_contains "cp -a preserves times" "$OUT" "--times"
assert_contains "cp -a preserves hard links" "$OUT" "--hard-links"
assert_contains "cp -a copies symlinks as symlinks" "$OUT" "--links"

OUT="$(FCT_DRY_RUN=1 "$CP" -n file.txt copy.txt 2>&1)"
assert_contains "cp -n becomes --ignore-existing" "$OUT" "--ignore-existing"

for flag in --reflink=auto -i -l -s -b -Z --attributes-only; do
  OUT="$(FCT_DRY_RUN=1 "$CP" "$flag" file.txt copy.txt 2>&1)"
  assert_contains "cp $flag falls back to the real cp" "$OUT" "FALLBACK: cp"
done

OUT="$(FCT_DRY_RUN=1 "$CP" src dest 2>&1)"
assert_contains "cp without -r on a directory falls back for cp's own error" "$OUT" "FALLBACK: cp"

# ---------------------------------------------------------------------------
echo "== cp: output is byte-identical to GNU cp =="
# ---------------------------------------------------------------------------

mkdir -p want-existing have-existing
cp -r src want-existing/
"$CP" -r src have-existing/ >/dev/null 2>&1
if diff -r want-existing have-existing >/dev/null 2>&1; then
  pass "cp into an existing dir matches GNU cp exactly"
else
  fail "cp into an existing dir differs from GNU cp"
fi

cp -r src want-missing
"$CP" -r src have-missing >/dev/null 2>&1
if diff -r want-missing have-missing >/dev/null 2>&1; then
  pass "cp to a missing dir matches GNU cp exactly"
else
  fail "cp to a missing dir differs from GNU cp"
fi

mkdir -p want-slash have-slash
cp -r src/ want-slash/
"$CP" -r src/ have-slash/ >/dev/null 2>&1
if diff -r want-slash have-slash >/dev/null 2>&1; then
  pass "cp with a trailing slash matches GNU cp exactly"
else
  fail "cp with a trailing slash differs from GNU cp"
fi

echo many > m1.txt; echo more > m2.txt
mkdir -p want-multi have-multi
cp m1.txt m2.txt want-multi/
"$CP" m1.txt m2.txt have-multi/ >/dev/null 2>&1
if diff -r want-multi have-multi >/dev/null 2>&1; then
  pass "cp with several sources matches GNU cp exactly"
else
  fail "cp with several sources differs from GNU cp"
fi

# ---------------------------------------------------------------------------
echo "== mv: same filesystem is a rename, not a transfer =="
# ---------------------------------------------------------------------------

OUT="$(FCT_DRY_RUN=1 "$MV" file.txt existing/ 2>&1)"
assert_contains "mv within one filesystem renames instead of rsyncing" "$OUT" "RENAME:"

OUT="$(FCT_DRY_RUN=1 "$MV" -i file.txt existing/ 2>&1)"
assert_contains "mv -i falls back to the real mv" "$OUT" "FALLBACK: mv"

echo moveme > moveme.txt
"$MV" moveme.txt existing/ >/dev/null 2>&1
if [ -f existing/moveme.txt ] && [ ! -e moveme.txt ]; then
  pass "mv actually moved the file"
else
  fail "mv did not move the file"
fi

# ---------------------------------------------------------------------------
echo "== rm: FreeDesktop trash =="
# ---------------------------------------------------------------------------

echo doomed > doomed.txt
"$RM" doomed.txt >/dev/null 2>&1
TRASH_DIR="$XDG_DATA_HOME/Trash"

if [ -f "$TRASH_DIR/files/doomed.txt" ]; then
  pass "rm moved the file into the trash"
else
  fail "rm did not put the file in $TRASH_DIR/files"
fi
if [ -e doomed.txt ]; then
  fail "rm left the original in place"
else
  pass "rm removed the original"
fi

INFO="$TRASH_DIR/info/doomed.txt.trashinfo"
if [ -f "$INFO" ]; then
  pass ".trashinfo was written"
  INFO_BODY="$(cat "$INFO")"
  assert_contains ".trashinfo has the spec header" "$INFO_BODY" "[Trash Info]"
  assert_contains ".trashinfo records the original absolute path" "$INFO_BODY" "Path=$WORK/doomed.txt"
  if grep -qE '^DeletionDate=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}$' "$INFO"; then
    pass ".trashinfo DeletionDate is in the spec's format"
  else
    fail ".trashinfo DeletionDate is malformed: $(grep DeletionDate "$INFO")"
  fi
else
  fail ".trashinfo was not written"
fi

# A path with characters that must be percent-encoded.
mkdir -p "spaced dir"
echo x > "spaced dir/od d#1.txt"
"$RM" "spaced dir/od d#1.txt" >/dev/null 2>&1
ENC_INFO="$TRASH_DIR/info/od d#1.txt.trashinfo"
if [ -f "$ENC_INFO" ]; then
  ENC_BODY="$(cat "$ENC_INFO")"
  assert_contains "trashinfo percent-encodes spaces" "$ENC_BODY" "%20"
  assert_contains "trashinfo percent-encodes #" "$ENC_BODY" "%23"
  assert_contains "trashinfo keeps path separators literal" "$ENC_BODY" "Path=$WORK/spaced"
else
  fail "trashing a name needing encoding produced no .trashinfo"
fi

# Same basename twice must not clobber the first entry.
echo one > dup.txt
"$RM" dup.txt >/dev/null 2>&1
echo two > dup.txt
"$RM" dup.txt >/dev/null 2>&1
if [ -f "$TRASH_DIR/files/dup.txt" ] && [ -f "$TRASH_DIR/files/dup.txt.2" ]; then
  pass "a repeated name is trashed as name.2 rather than overwriting"
else
  fail "a repeated name overwrote the earlier trash entry"
fi

OUT="$("$RM" -f /nonexistent-thing-xyz 2>&1)"; CODE=$?
assert_exit_code "rm -f on a missing file exits 0" 0 "$CODE"
if [ -z "$OUT" ]; then
  pass "rm -f on a missing file prints nothing"
else
  fail "rm -f on a missing file printed: $OUT"
fi

OUT="$("$RM" /nonexistent-thing-xyz 2>&1)"; CODE=$?
assert_exit_code "rm without -f on a missing file exits 1" 1 "$CODE"
assert_contains "rm without -f explains what is missing" "$OUT" "No such file or directory"

OUT="$("$RM" src 2>&1)"; CODE=$?
assert_exit_code "rm without -r on a directory exits 1" 1 "$CODE"
assert_contains "rm without -r says it is a directory" "$OUT" "Is a directory"

OUT="$("$RM" -rf / 2>&1)"; CODE=$?
assert_exit_code "rm -rf / is refused" 1 "$CODE"
assert_contains "rm -rf / says so plainly" "$OUT" "refusing to remove /"

OUT="$("$RM" --no-preserve-root -rf / 2>&1)"; CODE=$?
assert_exit_code "rm --no-preserve-root -rf / is still refused" 1 "$CODE"

OUT="$("$RM" --definitely-not-a-flag file.txt 2>&1)"; CODE=$?
assert_exit_code "an unknown rm flag is an error, never a permanent delete" 1 "$CODE"
assert_contains "an unknown rm flag suggests the escape hatch" "$OUT" "command rm"

echo purgeme > purgeme.txt
"$RM" -P purgeme.txt >/dev/null 2>&1
if [ ! -e purgeme.txt ] && [ ! -e "$TRASH_DIR/files/purgeme.txt" ]; then
  pass "rm -P deletes permanently instead of trashing"
else
  fail "rm -P did not permanently delete"
fi

# ---------------------------------------------------------------------------
echo "== trash: list and restore =="
# ---------------------------------------------------------------------------

OUT="$("$TRASH" list 2>&1)"
assert_contains "trash list shows a trashed file" "$OUT" "doomed.txt"

OUT="$("$TRASH" restore doomed.txt 2>&1)"; CODE=$?
assert_exit_code "trash restore exits 0" 0 "$CODE"
if [ -f doomed.txt ] && [ "$(cat doomed.txt)" = "doomed" ]; then
  pass "restore put the file back with its contents intact"
else
  fail "restore did not put the file back"
fi
if [ -e "$TRASH_DIR/info/doomed.txt.trashinfo" ]; then
  fail "restore left the .trashinfo entry behind"
else
  pass "restore cleaned up the .trashinfo entry"
fi

OUT="$("$TRASH" restore nope-not-here 2>&1)"; CODE=$?
assert_exit_code "restoring something that is not in the trash exits 1" 1 "$CODE"

# ---------------------------------------------------------------------------
echo "== curl/wget: the conversion gate =="
# ---------------------------------------------------------------------------

# These MUST convert.
OUT="$(FCT_DRY_RUN=1 "$CURL" -L -o f.iso https://example.com/f.iso 2>&1)"
assert_contains "curl -o FILE becomes aria2c" "$OUT" "TRANSLATED: aria2c"
assert_contains "curl -o FILE opens several connections" "$OUT" "--max-connection-per-server=8"
assert_contains "curl -o FILE names the output" "$OUT" "--out=f.iso"

OUT="$(FCT_DRY_RUN=1 "$CURL" -fsSL https://example.com/f.iso -o out.bin 2>&1)"
assert_contains "curl's bundled short flags are unpacked (-fsSL)" "$OUT" "--out=out.bin"

OUT="$(FCT_DRY_RUN=1 "$CURL" -k -H 'X-A: b' -u me:pw -o f https://example.com/f 2>&1)"
assert_contains "curl -k disables certificate checking" "$OUT" "--check-certificate=false"
assert_contains "curl -H carries the header over" "$OUT" "--header=X-A: b"
assert_contains "curl -u splits into user and password" "$OUT" "--http-passwd=pw"

# These MUST NOT convert — aria2c cannot write to stdout or send a body.
OUT="$(FCT_DRY_RUN=1 "$CURL" -s https://api.example/thing 2>&1)"
assert_contains "curl with no -o (stdout) falls back" "$OUT" "FALLBACK: curl"

OUT="$(FCT_DRY_RUN=1 "$CURL" -fsSL https://example.com/install.sh 2>&1)"
assert_contains "curl | sh style invocation falls back" "$OUT" "FALLBACK: curl"

OUT="$(FCT_DRY_RUN=1 "$CURL" -o - https://example.com/x 2>&1)"
assert_contains "curl -o - falls back" "$OUT" "FALLBACK: curl"

for args in "-X POST -o f https://e/x" "-d a=1 -o f https://e/x" "-I https://e/x" "-T up -o f https://e/x"; do
  # shellcheck disable=SC2086
  OUT="$(FCT_DRY_RUN=1 "$CURL" $args 2>&1)"
  assert_contains "curl $args falls back" "$OUT" "FALLBACK: curl"
done

OUT="$(FCT_DRY_RUN=1 "$CURL" -o a https://e/a https://e/b 2>&1)"
assert_contains "several curl URLs fall back (aria2c would treat them as mirrors)" "$OUT" "FALLBACK: curl"

OUT="$(FCT_DRY_RUN=1 "$CURL" 'magnet:?xt=urn:btih:deadbeef' 2>&1)"
assert_contains "a magnet link goes to aria2c's BitTorrent support" "$OUT" "--bt-save-metadata=true"

OUT="$(FCT_DRY_RUN=1 "$WGET" https://example.com/f.iso 2>&1)"
assert_contains "plain wget converts (it saves to a file by default)" "$OUT" "TRANSLATED: aria2c"

OUT="$(FCT_DRY_RUN=1 "$WGET" -qO- https://example.com/x 2>&1)"
assert_contains "wget -qO- falls back" "$OUT" "FALLBACK: wget"

for args in "--mirror https://e/" "-r -np https://e/" "-p https://e/" "--post-data=a=1 https://e/" "-N https://e/f"; do
  # shellcheck disable=SC2086
  OUT="$(FCT_DRY_RUN=1 "$WGET" $args 2>&1)"
  assert_contains "wget $args falls back" "$OUT" "FALLBACK: wget"
done

# -o is wget's LOG file, not its output file; mixing the two up would write
# the download into what the user expected to be a log.
OUT="$(FCT_DRY_RUN=1 "$WGET" -o log.txt https://e/f 2>&1)"
assert_contains "wget -o (log file) falls back rather than being read as output" "$OUT" "FALLBACK: wget"

# fct's defaults must come before the user's flags so the user's win.
OUT="$(FCT_DRY_RUN=1 "$WGET" -nc https://example.com/f 2>&1)"
LAST_OVERWRITE="$(echo "$OUT" | tr ' ' '\n' | grep -- '--allow-overwrite=' | tail -1)"
if [ "$LAST_OVERWRITE" = "--allow-overwrite=false" ]; then
  pass "wget -nc wins over the default --allow-overwrite=true"
else
  fail "wget -nc was overridden by fct's default (last flag was: $LAST_OVERWRITE)"
fi

# ---------------------------------------------------------------------------
echo "== scp and git clone =="
# ---------------------------------------------------------------------------

OUT="$(FCT_DRY_RUN=1 "$SCP" -r -P 2222 -i /k local.txt host:/remote/dir 2>&1)"
assert_contains "scp becomes rsync" "$OUT" "TRANSLATED: rsync"
assert_contains "scp -P/-i are folded into the ssh command" "$OUT" "--rsh=ssh -p 2222 -i /k"

OUT="$(FCT_DRY_RUN=1 "$SCP" -3 a host:/b 2>&1)"
assert_contains "scp -3 falls back" "$OUT" "FALLBACK: scp"

OUT="$(FCT_DRY_RUN=1 "$SCP" -l 800 a host:/b 2>&1)"
assert_contains "scp -l converts kilobits to rsync's kibibytes" "$OUT" "--bwlimit=100"

OUT="$(FCT_DRY_RUN=1 "$SCP" hostA:/a hostB:/b 2>&1)"
assert_contains "a remote-to-remote scp falls back" "$OUT" "FALLBACK: scp"

# Even when native scp owns a relay, the wrapper knows both endpoints.
# Replace the transport so this never connects to another machine.
cat > "$SANDBOX/check-relay" <<'EOF'
#!/usr/bin/env bash
cat "$XDG_RUNTIME_DIR"/matrix/fct/*.json > "$XDG_RUNTIME_DIR/relay.json"
exit 1
EOF
chmod +x "$SANDBOX/check-relay"
"$SCP" -3 -S "$SANDBOX/check-relay" -F /dev/null hostA:/a hostB:/b >/dev/null 2>&1 || true
if jq -e '.source == "hostA:/a" and .target == "hostB:/b"' "$XDG_RUNTIME_DIR/relay.json" >/dev/null 2>&1; then
  pass "the live scp relay reports both hosts"
else
  fail "the live scp relay lost its endpoints"
fi

"${BIN[fct-rsync]}" -ae "$SANDBOX/check-relay" --exclude '*.tmp' hostA:/a ./b >/dev/null 2>&1 || true
if jq -e '.command == "rsync" and .source == "hostA:/a" and .target == "./b"' "$XDG_RUNTIME_DIR/relay.json" >/dev/null 2>&1; then
  pass "rsync skips shell and filter values when reporting a remote source"
else
  fail "rsync reported an option value as the remote source"
fi

OUT="$(FCT_DRY_RUN=1 "$GITCLONE" https://example.com/repo.git 2>&1)"
assert_contains "git clone keeps being git" "$OUT" "TRANSLATED: git clone"
assert_contains "git clone is forced to report progress" "$OUT" "--progress"

OUT="$(FCT_DRY_RUN=1 "$GITCLONE" --recurse-submodules https://example.com/repo.git 2>&1)"
assert_contains "git clone fetches submodules in parallel" "$OUT" "--jobs="

# ---------------------------------------------------------------------------
echo "== shims: other programs' commands, run unchanged and logged =="
# ---------------------------------------------------------------------------

# The shim is plain bash outside printer.mkApp, so nothing checks it at build
# time; check it here.
SHIM_SRC="$(readlink -f "$SHIMS_OUT/bin/cp")"
if OUT="$(nix shell nixpkgs#shellcheck -c shellcheck -s bash "$SHIM_SRC" 2>&1)"; then
  pass "the shim passes shellcheck"
else
  fail "the shim fails shellcheck: $OUT"
fi

# Everything else in this suite lives under /tmp, which the shims skip on
# purpose. Their own work folder sits in the repo (gitignored) instead — or,
# when the repo is a read-only copy, in the real state folder. That copy is
# what `matrix health check-modules` runs (out of /nix/store), and a work
# folder that could not be made there failed the eight assertions below that
# need the script to have run.
SHIM_PARENT="$REPO_ROOT/tests"
if [ ! -w "$SHIM_PARENT" ]; then
  SHIM_PARENT="$REAL_STATE_HOME/fct-smoke-test"
  mkdir -p "$SHIM_PARENT"
fi
SHIM_WORK="$(mktemp -d "$SHIM_PARENT/.fct-shim-work.XXXXXX")"
trap 'rm -rf "$SANDBOX" "$SHIM_WORK"; rmdir "$REAL_STATE_HOME/fct-smoke-test" 2>/dev/null || true' EXIT
mkdir -p "$SHIM_WORK/src/sub"
echo a > "$SHIM_WORK/src/a.txt"
echo b > "$SHIM_WORK/src/sub/b.txt"

# A script, run the way a service or another program runs one: no terminal,
# shims first on PATH, nothing from the interactive shell.
cat > "$SHIM_WORK/my-job.sh" <<'JOB'
#!/usr/bin/env bash
cd "$1"
cp -r src copied
mv copied moved
rm -r moved
cp src/a.txt kept.txt
JOB
chmod +x "$SHIM_WORK/my-job.sh"

SHIM_PATH="$SHIMS_OUT/bin:$PATH"
OUT="$(PATH="$SHIM_PATH" "$SHIM_WORK/my-job.sh" "$SHIM_WORK" </dev/null 2>&1)"; CODE=$?
assert_exit_code "a script run through the shims exits 0" 0 "$CODE"
if [ -f "$SHIM_WORK/kept.txt" ] && [ ! -e "$SHIM_WORK/moved" ] && [ ! -e "$SHIM_WORK/copied" ]; then
  pass "the script's cp, mv and rm did exactly what the real ones do"
else
  fail "the script's files are not what the real commands leave: $(ls "$SHIM_WORK")"
fi
if [ -e "$XDG_DATA_HOME/Trash/files/moved" ]; then
  fail "a script's rm went to the trash (it must delete, like the real rm)"
else
  pass "a script's rm deletes like the real rm, not into the trash"
fi

OUT="$(PATH="$SHIM_PATH" bash -c "cp '$SHIM_WORK/nope' '$SHIM_WORK/x'" </dev/null 2>&1)"; CODE=$?
assert_exit_code "a failing cp through the shim keeps cp's exit status" 1 "$CODE"
assert_contains "a failing cp through the shim prints cp's own error" "$OUT" "No such file or directory"

OUT="$(PATH="$SHIM_PATH" bash -c 'cp --version' </dev/null 2>&1)"; CODE=$?
assert_exit_code "cp --version through the shim exits 0" 0 "$CODE"
assert_contains "cp --version through the shim is the real cp" "$OUT" "GNU coreutils"

# Output through a pipe is the real command's, and the pipe closes when the
# command ends (fct-note runs detached, holding nothing open).
OUT="$(printf 'piped\n' | PATH="$SHIM_PATH" bash -c "cp /dev/stdin '$SHIM_WORK/from-pipe.txt' && cat '$SHIM_WORK/from-pipe.txt'")"
assert_contains "stdin reaches the real command through the shim" "$OUT" "piped"

OUT="$(PATH="$SHIM_PATH" FCT_DISABLE=1 bash -c 'type -P cp; cp --version | head -1' 2>&1)"
assert_contains "FCT_DISABLE=1 still runs the real cp" "$OUT" "GNU coreutils"

# The records are written in the background; give them a moment.
for _ in $(seq 1 20); do
  jq -e -s 'map(select((.data // "") | test("via=shim"))) | length >= 6' "$FCT_LOG_FILE_OVERRIDE" >/dev/null 2>&1 && break
  sleep 0.25
done

SHIM_RECORDS="$(jq -c 'select((.data // "") | test("via=shim"))' "$FCT_LOG_FILE_OVERRIDE" 2>/dev/null)"
for c in cp mv rm; do
  if printf '%s\n' "$SHIM_RECORDS" | jq -e --arg c "$c" 'select(.command == $c and .status == "success")' >/dev/null 2>&1; then
    pass "the script's $c was logged"
  else
    fail "the script's $c was not logged"
  fi
done
if printf '%s\n' "$SHIM_RECORDS" | jq -e 'select((.data // "") | test("caller=my-job.sh"))' >/dev/null 2>&1; then
  pass "the record names the script that ran the command, not just bash"
else
  fail "no record names my-job.sh as the caller: $SHIM_RECORDS"
fi
if printf '%s\n' "$SHIM_RECORDS" | jq -e --arg t "$SHIM_WORK/kept.txt" 'select(.command == "cp" and .target == $t)' >/dev/null 2>&1; then
  pass "the record has the copy's absolute target"
else
  fail "no cp record with target $SHIM_WORK/kept.txt"
fi
if printf '%s\n' "$SHIM_RECORDS" | jq -e 'select(.command == "cp" and .status == "fail" and (.log | test("exited 1")))' >/dev/null 2>&1; then
  pass "a failed command is logged as a failure, in words"
else
  fail "the failing cp was not logged as a failure"
fi

BEFORE="$(printf '%s\n' "$SHIM_RECORDS" | grep -c . || true)"
PATH="$SHIM_PATH" bash -c "cd '$SANDBOX' && cp '$SANDBOX/fct-events.json' '$SANDBOX/ignored-copy.json'" </dev/null
PATH="$SHIM_PATH" FCT_DISABLE=1 bash -c "cp '$SHIM_WORK/kept.txt' '$SHIM_WORK/disabled.txt'" </dev/null
PATH="$SHIM_PATH" bash -c "curl --version >/dev/null" </dev/null 2>&1 || true
sleep 1
AFTER="$(jq -c 'select((.data // "") | test("via=shim"))' "$FCT_LOG_FILE_OVERRIDE" 2>/dev/null | grep -c . || true)"
assert_exit_code "copies inside /tmp, FCT_DISABLE=1 and a curl to stdout are not logged" "$BEFORE" "$AFTER"

# git: only `clone` is logged, the way fct-git-clone logs a typed one; every
# other git command goes straight to git and leaves no record.
git init -q --bare "$SHIM_WORK/origin.git" >/dev/null 2>&1
BEFORE="$(jq -c 'select((.data // "") | test("via=shim"))' "$FCT_LOG_FILE_OVERRIDE" 2>/dev/null | grep -c . || true)"
OUT="$(PATH="$SHIM_PATH" bash -c "git --version && git -C '$SHIM_WORK/origin.git' rev-parse --is-bare-repository" </dev/null 2>&1)"; CODE=$?
assert_exit_code "git commands other than clone run through the shim unchanged" 0 "$CODE"
assert_contains "git --version through the shim is the real git" "$OUT" "git version"
assert_contains "git output through the shim is git's own" "$OUT" "true"
PATH="$SHIM_PATH" bash -c "cd '$SHIM_WORK' && git clone -q origin.git cloned" </dev/null >/dev/null 2>&1
for _ in $(seq 1 20); do
  jq -e -s 'map(select(.command == "git-clone")) | length >= 1' "$FCT_LOG_FILE_OVERRIDE" >/dev/null 2>&1 && break
  sleep 0.25
done
if [ -d "$SHIM_WORK/cloned/.git" ]; then
  pass "git clone through the shim made the clone"
else
  fail "git clone through the shim made no clone in $SHIM_WORK/cloned"
fi
if jq -e -s --arg t "$SHIM_WORK/cloned" \
     'map(select(.command == "git-clone" and .status == "success" and .source == "origin.git" and .target == $t)) | length == 1' \
     "$FCT_LOG_FILE_OVERRIDE" >/dev/null 2>&1; then
  pass "a script's git clone was logged with the repository and the folder it made"
else
  fail "no git-clone record with source origin.git and target $SHIM_WORK/cloned"
fi
AFTER="$(jq -c 'select((.data // "") | test("via=shim")) | select(.command != "git-clone")' "$FCT_LOG_FILE_OVERRIDE" 2>/dev/null | grep -c . || true)"
assert_exit_code "git --version and rev-parse through the shim were not logged" "$BEFORE" "$AFTER"

# ---------------------------------------------------------------------------
echo "== the log and the live state =="
# ---------------------------------------------------------------------------

# fct events go to the journal through `systemd-cat -t matrix-fct`, like every
# service in the repo — there is no log file to inspect. Read them back with
# journalctl, windowed to this test run so a previous run cannot satisfy an
# assertion here.
JOURNAL="$(journalctl --user -t "$FCT_LOG_TAG_OVERRIDE" -o cat --no-pager --since "@$RUN_STARTED" 2>/dev/null || true)"

if [ -n "$JOURNAL" ]; then
  pass "events were written to the journal"
else
  fail "no matrix-fct events in the journal since this run started"
fi

# Every line has to be in the one shared format: [host: x] [date: x]
# [service: x] [command: x] [status: x], then whichever of the remaining fields
# are present. Each bracket names its own field, which is what makes a line
# readable when a field in the middle is empty and drops out.
BAD="$(printf '%s\n' "$JOURNAL" | grep -vcE '^(\[[a-z]+: [^]]*\] ){4}\[status: [^]]*\]' || true)"
if [ "$BAD" = "0" ]; then
  pass "every logged line is in the shared log_output format"
else
  fail "$BAD logged line(s) are not in the shared format"
fi

for svc in cp mv rm trash-restore; do
  if printf '%s\n' "$JOURNAL" | grep -qE "\[command: $svc\] \[status: success\]"; then
    pass "$svc logged a success event"
  else
    fail "$svc logged no success event"
  fi
done

if printf '%s\n' "$JOURNAL" | grep -q "\[status: started\]"; then
  pass "started events are logged as well as finished ones"
else
  fail "no started events in the log"
fi

# A failure has to say what went wrong in words, not as a bare exit code.
mkdir -p unwritable && chmod 500 unwritable
"$CP" -r src unwritable/ >/dev/null 2>&1
chmod 700 unwritable
# The log field is the last bracket on a failed line.
EXC="$(journalctl --user -t "$FCT_LOG_TAG_OVERRIDE" -o cat --no-pager --since "@$RUN_STARTED" 2>/dev/null \
  | grep -E "\[command: cp\] \[status: fail\]" | tail -1 | sed -n 's/.*\[log: \(.*\)\]$/\1/p')"
if [ -n "$EXC" ]; then
  pass "a failed cp logged a plain-English exception"
  # The convention: an exception is always a sentence, never a bare code you
  # have to go and look up.
  if [ -n "${EXC//[0-9 ]/}" ] && [ "${#EXC}" -gt 20 ]; then
    pass "the exception reads as a sentence rather than a bare code"
  else
    fail "the exception looks like a bare code: $EXC"
  fi
else
  fail "a failed cp logged no exception text"
fi

# ---------------------------------------------------------------------------
# The JSON sink. Same events, same call, second destination — this is what
# `matrix log file` reads, so it has to be parseable and carry the fields, not
# just the rendered sentence the journal MESSAGE holds.
# ---------------------------------------------------------------------------
EVENTS="$FCT_LOG_FILE_OVERRIDE"

if [ -s "$EVENTS" ]; then
  pass "events were written to the JSON log"
else
  fail "no events in $EVENTS"
fi

# Every line parseable on its own. jq -e over the whole file would pass on a
# file with one good line, so this counts the failures instead.
UNPARSEABLE=0
while IFS= read -r l; do
  [ -n "$l" ] || continue
  printf '%s' "$l" | jq -e . >/dev/null 2>&1 || UNPARSEABLE=$((UNPARSEABLE + 1))
done < "$EVENTS"
if [ "$UNPARSEABLE" = "0" ]; then
  pass "every JSON log line parses"
else
  fail "$UNPARSEABLE JSON log line(s) do not parse"
fi

# The fields have to survive as fields. A record whose status is only readable
# by grepping a sentence is the thing this format exists to stop.
if jq -e -s 'map(select(.service == "fct" and .command == "cp" and .status == "success")) | length > 0' \
     "$EVENTS" >/dev/null 2>&1; then
  pass "JSON records carry service, command and status as queryable fields"
else
  fail "no queryable cp/success record in $EVENTS"
fi

# epoch is what lets `matrix log` merge several hosts into one timeline, so a
# record without it would sort to the beginning of time and silently reorder
# the screen.
if jq -e -s 'map(select(.epoch == null)) | length == 0' "$EVENTS" >/dev/null 2>&1; then
  pass "every JSON record carries a sortable epoch"
else
  fail "some JSON records are missing epoch"
fi

LEFTOVER="$(find "$XDG_RUNTIME_DIR/matrix/fct" -name '*.json' 2>/dev/null | wc -l)"
if [ "$LEFTOVER" = "0" ]; then
  pass "no orphaned live-progress files were left behind"
else
  fail "$LEFTOVER live-progress file(s) left in $XDG_RUNTIME_DIR/matrix/fct"
fi

# ---------------------------------------------------------------------------
echo "== live progress actually moves (regression: buffered progress) =="
# ---------------------------------------------------------------------------

# This one failed silently once and is worth the six seconds it costs. A plain
# `tr '\r' '\n'` in the progress pipeline block-buffers, so every tick of a
# transfer arrived in one burst as it FINISHED and the live file sat at 0% for
# the entire copy — the wrappers still worked, the log was still correct, and
# the only symptom was a progress bar that never moved. lib.sh now pipes
# through `stdbuf -o0 tr`; this checks that it stays that way.
RSYNC_BIN="${BIN[fct-rsync]}"
PROG_SRC="$WORK/progress-src"
mkdir -p "$PROG_SRC"
head -c 60000000 /dev/urandom > "$PROG_SRC/big.bin"

# 60MB at 10MB/s ~ 6 seconds, long enough to sample partway through.
( "$RSYNC_BIN" --bwlimit=10000 -r "$PROG_SRC/" "$WORK/progress-dest/" >/dev/null 2>&1 ) &
PROG_PID=$!
SEEN_PARTIAL=0
SEEN_FILE=0
for _ in $(seq 1 12); do
  sleep 0.5
  STATE="$(find "$XDG_RUNTIME_DIR/matrix/fct" -name '*.json' 2>/dev/null | head -1)"
  [ -n "$STATE" ] || continue
  PCT="$(jq -r '.percent // 0' "$STATE" 2>/dev/null || echo 0)"
  CUR="$(jq -r '.current_file // ""' "$STATE" 2>/dev/null || echo "")"
  [ -n "$CUR" ] && SEEN_FILE=1
  if [ "$PCT" -gt 0 ] 2>/dev/null && [ "$PCT" -lt 100 ]; then
    SEEN_PARTIAL=1
    break
  fi
done
wait "$PROG_PID"

if [ "$SEEN_PARTIAL" = 1 ]; then
  pass "progress reaches the live state file while the transfer is still running"
else
  fail "progress never moved off 0% during the transfer (is tr buffering again?)"
fi
if [ "$SEEN_FILE" = 1 ]; then
  pass "the file being transferred is reported live"
else
  fail "current_file was never populated"
fi

# ---------------------------------------------------------------------------
echo "== matrix status =="
# ---------------------------------------------------------------------------

OUT="$("$MATRIX" 2>&1)"; CODE=$?
assert_exit_code "matrix (no args) still exits 1" 1 "$CODE"
assert_contains "matrix usage mentions status" "$OUT" "status"
assert_contains "matrix usage mentions the log command" "$OUT" "log <kind>"

OUT="$("$MATRIX" log bogus 2>&1)"; CODE=$?
assert_exit_code "matrix log bogus exits 1" 1 "$CODE"
# `file` is the kind fct's events land under, so this suite cares that it
# survived the move of every log kind into matrix.
assert_contains "matrix log bogus lists the file kind" "$OUT" "file"

# `matrix status` is a group now: alone it says what it holds.
OUT="$("$MATRIX" status 2>&1)"; CODE=$?
assert_exit_code "matrix status (no view) exits 0" 0 "$CODE"
assert_contains "matrix status lists the current view" "$OUT" "current"
assert_contains "matrix status lists the history view" "$OUT" "history"

# The live view, pointed at this machine alone: the real host list would ask
# mjolnir and the phone, and whatever units this machine happens to be
# running mid-test would change the answer. The fct state is what this
# suite is about.
SMOKE_HOSTS="$SANDBOX/matrix-hosts.json"
printf '[{"hostName":"smoke-host","ssh":{"ip":"127.0.0.1","port":22},"userName":"%s"}]\n' "$(id -un)" > "$SMOKE_HOSTS"
status_now() {
  MATRIX_HOSTS_JSON_OVERRIDE="$SMOKE_HOSTS" MATRIX_DEVICES_JSON_OVERRIDE="$SMOKE_HOSTS" \
    MATRIX_CURRENT_HOST_OVERRIDE=smoke-host MATRIX_STATUS_SKIP_UNITS=1 "$MATRIX" status current "$@" 2>&1
}

OUT="$(status_now)"; CODE=$?
assert_exit_code "matrix status current with nothing running exits 0" 0 "$CODE"
assert_contains "matrix status current says so in words" "$OUT" "nothing is being copied"

mkdir -p "$XDG_RUNTIME_DIR/matrix/fct"
sleep 60 & LIVE_PID=$!
jq -nc --argjson pid "$LIVE_PID" \
  '{id:"cp-live",pid:$pid,command:"cp",status:"running",percent:43,
    bytes_done:361334,bytes_total:840312,rate:"12.4MB/s",eta:"0:00:38",
    current_file:"photos/IMG_204.jpg",source:"/a",target:"/b",
    started:"2026-01-01T00:00:00Z"}' > "$XDG_RUNTIME_DIR/matrix/fct/cp-live.json"
jq -nc \
  '{id:"mv-dead",pid:4194303,command:"mv",status:"running",percent:99,
    bytes_done:1,bytes_total:1,rate:"",eta:"",current_file:"orphan",
    source:"/x",target:"/y",started:"2026-01-01T00:00:00Z"}' > "$XDG_RUNTIME_DIR/matrix/fct/mv-dead.json"

OUT="$(status_now)"
assert_contains "matrix status current shows a running operation" "$OUT" "photos/IMG_204.jpg"
assert_contains "matrix status current shows its percentage" "$OUT" "43%"
assert_not_contains "matrix status current hides the entry whose process is gone" "$OUT" "orphan"

if [ -f "$XDG_RUNTIME_DIR/matrix/fct/mv-dead.json" ]; then
  fail "matrix status current did not prune the dead process's state file"
else
  pass "matrix status current pruned the dead process's state file"
fi

OUT="$(status_now --json)"
if printf '%s' "$OUT" | jq -e 'any(.[]; .type == "file-operation" and .percent == 43)' >/dev/null 2>&1; then
  pass "matrix status current --json carries the running operation"
else
  fail "matrix status current --json carries the running operation (got: $OUT)"
fi
kill "$LIVE_PID" 2>/dev/null

echo
echo "== summary: $PASS_COUNT passed, $FAILURES failed =="
[ "$FAILURES" -eq 0 ]
