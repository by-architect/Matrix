#!/usr/bin/env bash
# Run with pmc limited bash tests/sync-network-test.sh. All network calls are local fakes.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR
export MATRIX_VAULT_FILE="$work/hosts.json"
cat > "$MATRIX_VAULT_FILE" <<'JSON'
{"version":3,"items":{
 "matrix-system-accounts":{"settings":"{}"},
 "matrix-system-services":{"settings":"{\"card\":\"ABCD-1234\"}"},
 "matrix-host-logos":{"user":"test","ip":"192.0.2.1","sshPort":2222},
 "matrix-host-nebuchadnezzar":{"user":"test","ip":"192.0.2.2","sshPort":2222},
 "matrix-host-mjolnir":{"user":"test","ip":"192.0.2.3","sshPort":2222}
}}
JSON
# Two sets of scripts: this repo's own hosts, and made-up ones with the optional limits on mobile data.
mkdir -p "$work"/{own,sample/tests,sample/hosts/{logos,nebuchadnezzar,mjolnir}}
cp -r matrix "$work/sample/"
cp tests/sync-network-test.nix "$work/sample/tests/"
cat > "$work/sample/hosts/logos/default.nix" <<'NIX'
{ ... }: { matrix.machine = {
  system = "android"; access = "all"; consumableNetwork = true;
  sync = { pauseOnDataSaver = true; maxMobileSyncBytes = 1073741824; };
}; }
NIX
cat > "$work/sample/hosts/nebuchadnezzar/default.nix" <<'NIX'
{ ... }: { matrix.machine = {
  access = "all"; consumableNetwork = true;
  sync = { hotspotHost = "logos"; continueOnMobileData = false; };
}; }
NIX
echo '{ ... }: { matrix.machine.access = "all"; }' > "$work/sample/hosts/mjolnir/default.nix"
render() {
  nix-instantiate --store dummy:// --eval --json --strict "$1/tests/sync-network-test.nix" --argstr work "$work" --arg sample "$2" > "$3/scripts"
  local script
  for script in phone laptop copy pull logs timers tree server; do
    jq -er --arg name "$script" '.[$name]' "$3/scripts" > "$3/$script.sh"
    if command -v shellcheck >/dev/null; then
      shellcheck -s bash -e SC2034,SC2329,SC2119,SC2120,SC2016 "$3/$script.sh"
    fi
    bash -n "$3/$script.sh"
  done
}
render "$PWD" false "$work/own"
render "$work/sample" true "$work/sample"
cd "$work"
mkdir -p bin source target state/syncthing .local/state/matrix
for tool in grep find; do ln -s "$(command -v "$tool")" "bin/$tool"; done
REAL_RSYNC=$(command -v rsync)
export REAL_RSYNC
export HOME="$work" XDG_STATE_HOME="$work/state" PATH="$work/bin:$PATH"
export SAVER=disabled LINK=rmnet0 SSID=Home METERED=no
cat > bin/rsync <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$HOME/rsync-flags"
if [[ ${SLOW:-} == yes && "$*" != *--dry-run* ]]; then
  touch "$HOME/enable-saver"
  exec "$REAL_RSYNC" --bwlimit=32 "$@"
fi
exec "$REAL_RSYNC" "$@"
SH
cat > bin/cmd <<'SH'
#!/usr/bin/env bash
[[ "$*" == "netpolicy get restrict-background" ]] || exit 1
if [ -e "$HOME/enable-saver" ]; then SAVER=enabled; fi
echo "Restrict background status: $SAVER"
SH
cat > bin/ip <<'SH'
#!/usr/bin/env bash
echo "1.1.1.1 dev $LINK src 192.0.2.1"
SH
cat > bin/nmcli <<'SH'
#!/usr/bin/env bash
if [[ "$*" == *ACTIVE,SSID* ]]; then
  printf 'no:Logos\nyes:%s\n' "$SSID"
else
  printf 'GENERAL.TYPE:wifi\nGENERAL.STATE:100 (connected)\nGENERAL.METERED:%s\n' "$METERED"
fi
SH
cat > bin/ssh <<'SH'
#!/usr/bin/env bash
# Run both SSH probes and the rsync sender locally.
while [[ $# -gt 0 && "$1" != test@* && "$1" != 192.0.2.* && "$1" != logos ]]; do shift; done
[[ $# -gt 0 ]] || exit 1
shift
exec sh -c "$*"
SH
ln -s "$(command -v sh)" bin/su
chmod +x bin/{cmd,ip,nmcli,ssh,rsync}

run_pair() {
  local status=0
  bash -euo pipefail "$hosts/$1.sh" >out 2>&1 || status=$?
  if [ "$status" != "$2" ]; then
    cat out >&2
    echo "$1 of $hosts returned $status, expected $2" >&2
    exit 1
  fi
}
echo "Data Saver alone holds back this repo's own hosts"
hosts=own
echo contents > source/small
SAVER=enabled LINK=wlan0 run_pair pull 75
SAVER=enabled run_pair pull 75
SAVER=enabled SSID=Logos run_pair copy 75
test ! -e target/small
# Mobile data and other metered networks do not: nothing is measured or left out there.
run_pair pull 0
test -e target/small
echo contents > source/metered
METERED=yes SSID=SomewhereElse run_pair copy 0
test -e target/metered
echo contents > source/hotspot
METERED=yes SSID=Logos run_pair copy 0
test -e target/hotspot
if grep -qE -- '--max-size|--dry-run' rsync-flags; then exit 1; fi
rm source/* target/*

echo "Data Saver on Logos over Wi-Fi and mobile data"
hosts=sample
echo contents > source/small
SAVER=enabled LINK=wlan0 run_pair pull 75
SAVER=enabled run_pair pull 75
test ! -e target/small
echo "Mobile copies keep oversized and old files safe"
truncate -s 1073741825 source/large
touch -d '20 days ago' source/{small,large}
run_pair pull 0
test -f target/small
test ! -e source/small
test ! -e target/large
test -e source/large

echo "The active Logos hotspot follows the phone even when a server starts the copy"
export SSID=Logos METERED='yes (guessed)'
SAVER=enabled run_pair copy 75
SAVER=enabled run_pair logs 75
SAVER=unknown run_pair copy 75
SAVER=enabled run_pair timers 0
grep -q "Data Saver is on" out
run_pair timers 0
grep -q '^running$' out
SSID=SomewhereElse run_pair copy 75
export SSID=logos
echo contents > source/also-small
run_pair copy 0
test -f target/also-small
test ! -e target/large

echo "The combined size check counts only changed files"
truncate -s 600000000 source/a source/b
run_pair copy 75
run_pair tree 75
test ! -e target/a
test ! -e target/b
cp --sparse=always -p source/a target/a
cp --sparse=always -p source/b target/b
echo contents > source/tiny
run_pair copy 0
test -e target/tiny
# Away from the hotspot the phone's switch has no effect.
mv source/large source/held
truncate -s 10 source/held
: >rsync-flags
SSID=Home METERED=no SAVER=enabled run_pair copy 0
test -e target/held
if grep -qE -- '--max-size|--dry-run' rsync-flags; then exit 1; fi
echo contents > source/local-only
SAVER=enabled run_pair server 0
test -e target/local-only
touch .local/state/matrix/sync-paused
run_pair copy 75
rm .local/state/matrix/sync-paused

echo "Turning on Data Saver during a copy stops it before cleanup"
head -c 524288 /dev/urandom >source/in-progress
SLOW=yes run_pair copy 75
test -e enable-saver
test ! -e target/in-progress
rm enable-saver

echo "Syncthing holds devices for Data Saver and only oversized folders for size"
echo '<apikey>test</apikey>' > state/syncthing/config.xml
export DEVICES='[{"deviceID":"local"},{"deviceID":"peer","paused":false}]'
export FOLDERS='[{"id":"music","devices":[{"deviceID":"peer"}]},{"id":"notes","devices":[]},{"id":"manual","paused":true}]'
export DOWNLOAD=0 UPLOAD=0
# The sourced guard calls these stub functions.
# shellcheck disable=SC2329
run_guard() {
  : >calls
  (
    # Run one iteration of the actual guard, including its REST requests.
    sleep() { exit 0; }
    pgrep() { return 0; }
    curl() {
      printf '%s\n' "$*" >>calls
      case "${!#}" in
        */system/status) echo '{"myID":"local"}' ;;
        */config/devices) echo "$DEVICES" ;;
        */config/folders) echo "$FOLDERS" ;;
        *completion*music*peer) echo "{\"needBytes\":$UPLOAD}" ;;
        *completion*music*) echo "{\"needBytes\":$DOWNLOAD}" ;;
        *completion*) echo '{"needBytes":12}' ;;
      esac
    }
    # shellcheck disable=SC1090
    source "$hosts/$1.sh"
  )
}
expect_no_call() {
  if grep -q "$1" calls; then cat calls >&2; exit 1; fi
}
hosts=own
for guard in phone laptop; do
  METERED=yes DOWNLOAD=1073741825 run_guard "$guard"
  expect_no_call 'PATCH.*true'
  expect_no_call '/system/pause'
  SAVER=enabled run_guard "$guard"
  grep -q '/system/pause' calls
done
hosts=sample
for guard in phone laptop; do
  touch .local/state/matrix/sync-paused
  run_guard "$guard"
  grep -q '/system/pause' calls
  rm .local/state/matrix/sync-paused
  SAVER=enabled run_guard "$guard"
  grep -q '/system/pause' calls
  expect_no_call '/db/completion'
  DOWNLOAD=1073741824 run_guard "$guard"
  expect_no_call 'PATCH'
  DOWNLOAD=536870912 UPLOAD=536870913 run_guard "$guard"
  grep -q 'PATCH.*true.*folders/music' calls
  SSID=Home METERED=no LINK=wlan0 run_guard "$guard"
  grep -q 'PATCH.*false.*folders/music' calls
  DOWNLOAD=1073741825 run_guard "$guard"
  grep -q 'PATCH.*true.*folders/music' calls
  SSID=Home METERED=no LINK=wlan0 run_guard "$guard"
  grep -q 'PATCH.*false.*folders/music' calls
  UPLOAD=1073741825 run_guard "$guard"
  grep -q 'PATCH.*true.*folders/music' calls
  expect_no_call 'PATCH.*folders/notes'
  SSID=Home METERED=no LINK=wlan0 run_guard "$guard"
  grep -q 'PATCH.*false.*folders/music' calls
  expect_no_call 'PATCH.*folders/manual'
  DEVICES='[{"deviceID":"peer","paused":true}]' run_guard "$guard"
  grep -q '/system/resume' calls
done
