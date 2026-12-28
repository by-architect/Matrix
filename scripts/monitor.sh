#!/usr/bin/env bash
# monitor.sh — work on `matrix monitor` (matrix/system/matrix/monitor).
#
#   scripts/monitor.sh run [monitor args]   build it and open it on the real machines,
#                                           with this checkout's host list and theme
#   scripts/monitor.sh demo [monitor args]  build it and open it on made-up machines
#   scripts/monitor.sh print <tab> [args]   print one screen of a tab as text
#                                           (add --demo for made-up machines)
#   scripts/monitor.sh test                 its unit tests
#   scripts/monitor.sh update               move the crates forward (Cargo.lock)
#   scripts/monitor.sh check [host]         build it the way the rebuild will, from a
#                                           copy of the repo, so new files that git
#                                           does not track yet are seen too
#
# run/demo/print/test/update need cargo (nix-shell -p cargo rustc works). The
# cargo build goes to $XDG_CACHE_HOME/matrix-monitor, not into the repo. run
# reads the hosts from their vault notes matrix-host-<name> (nx-vault pull) and
# the log paths from the installed matrix; the other machines answer with their
# own `matrix monitor --agent` once rebuilt, and with the basic view until then.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CRATE="$REPO/matrix/system/matrix/monitor"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/matrix-monitor}"
BIN="$CARGO_TARGET_DIR/release/matrix-monitor"
# host_data_dir: every machine's data, from its vault note matrix-host-<name>.
source "$REPO/scripts/lib-host-data.sh"

cmd="${1:-}"
[ $# -gt 0 ] && shift

build() {
  cargo build --release --manifest-path "$CRATE/Cargo.toml"
}

# A phone (matrix.machine.system = "android" in its host file) is no NixOS host.
is_phone() {
  [ "$(nix-instantiate --eval --strict --argstr name "$1" -E "{ name }: ((import $REPO/matrix/helpers/machines.nix { }).\${name} or { }).system or \"nixos\"" 2>/dev/null)" = '"android"' ]
}

# The registries the matrix command hands over, made from this checkout:
# the same shapes default.nix bakes in.
registries() {
  local dir hosts_dir
  dir="$(mktemp -d)"
  # What each machine runs: matrix.machine.system in its host file.
  machines="$(nix-instantiate --eval --strict --json -E "import $REPO/matrix/helpers/machines.nix { }")"
  # Its address and user: its vault note, one file each in hosts_dir, removed once devices.json has them.
  hosts_dir="$(host_data_dir "$REPO")" || exit 1
  # Who each may reach (matrix.machine.access) tells the Security tab whose tries are trusted.
  jq -s --argjson m "$machines" '[.[].hostName] as $all | [.[] | .hostName as $h | ($m[$h].access // "none") as $access
      | {hostName, ssh, userName: .user.name, system: ($m[$h].system // "nixos"),
         reaches: (if $access == "all" then $all - [$h] elif ($access | type) == "array" then $access else [] end)}]' "$hosts_dir"/*.json > "$dir/devices.json" \
    || { rm -rf "$hosts_dir"; exit 1; }
  rm -rf "$hosts_dir"
  # NixOS hosts are the folders in hosts/ with a default.nix that are not
  # a phone — the same rule as the flake and the matrix module.
  local nixos=() d
  for d in "$REPO"/hosts/*/; do
    if [ -f "$d/default.nix" ] && ! is_phone "$(basename "$d")"; then
      nixos+=("$(basename "$d")")
    fi
  done
  jq --args '[.[] | select(.hostName as $h | $ARGS.positional | index($h))]' "${nixos[@]}" \
    < "$dir/devices.json" > "$dir/hosts.json"
  # A phone's apps by package, named as their modules name them (default.nix
  # makes the same list).
  grep -hE '^[[:space:]]+[a-z][a-zA-Z0-9_]*([.][a-zA-Z0-9_]+)+[[:space:]]+#[[:space:]]' "$REPO"/modules/android/apps/*/default.nix \
    | sed -E 's/^[[:space:]]+([^[:space:]]+)[[:space:]]+#[[:space:]]+(.*)$/\1\t\2/' \
    | jq -R -s 'split("\n") | map(select(length > 0) | split("\t") | {(.[0]): .[1]}) | add // {}' > "$dir/apps.json"
  export MATRIX_ANDROID_APPS="$dir/apps.json"
  export MATRIX_DEVICES_JSON="$dir/devices.json"
  export MATRIX_HOSTS_JSON="$dir/hosts.json"
  # Log paths: the installed matrix knows where every host keeps each log.
  if command -v matrix >/dev/null 2>&1; then
    MATRIX_LOG_PATHS_JSON="$(matrix --help --json 2>/dev/null | jq -r '.paths[]? | select(.name == "log files") | .path' || true)"
    export MATRIX_LOG_PATHS_JSON
    MATRIX_SELF="$(command -v matrix)"
    export MATRIX_SELF
  fi
}

case "$cmd" in
  run)
    build
    registries
    exec "$BIN" "$@"
    ;;
  demo)
    build
    exec "$BIN" --demo "$@"
    ;;
  print)
    build
    registries
    exec "$BIN" --print "${1:-overview}" "${@:2}"
    ;;
  test)
    exec cargo test --manifest-path "$CRATE/Cargo.toml"
    ;;
  update)
    exec cargo update --manifest-path "$CRATE/Cargo.toml"
    ;;
  check)
    HOST="${1:-}"
    if [ -z "$HOST" ]; then
      for dir in "$REPO"/hosts/*/; do
        if [ -f "$dir/default.nix" ] && ! is_phone "$(basename "$dir")"; then
          HOST="$(basename "$dir")"
          break
        fi
      done
    fi
    TMP="$(mktemp -d)"
    trap 'rm -rf "$TMP"' EXIT
    # Everything but git's own data, the cloned reference repos and an old
    # secrets/ (nothing reads it now: the copy goes into the store without it).
    # .claude folders are editor leftovers git does not track.
    tar -C "$REPO" --exclude=./.git --exclude=./secrets --exclude=./referanced-repo --exclude='./*/target' --exclude=.claude -cf - . | tar -C "$TMP" -xf -
    nice -n 19 nix build --impure --no-link --print-out-paths --max-jobs 1 --cores 4 --expr "
      let flake = builtins.getFlake \"path:$TMP\";
      in flake.nixosConfigurations.$HOST.pkgs.callPackage $TMP/matrix/system/matrix/monitor/package.nix { }
    "
    ;;
  *)
    sed -n '2,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
