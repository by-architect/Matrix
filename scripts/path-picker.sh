#!/usr/bin/env bash
# path-picker.sh — work on the file picker (matrix/home/path-picker).
#
#   scripts/path-picker.sh run [picker args]   build it and run it in this terminal
#                                              (e.g. run --mode save --suggested ~/x.txt)
#   scripts/path-picker.sh test                its unit tests
#   scripts/path-picker.sh update              move the crates forward (Cargo.lock)
#   scripts/path-picker.sh check [host]        build it the way the rebuild will, from a
#                                              copy of the repo, so new files that git
#                                              does not track yet are seen too
#
# run/test/update need cargo (nix-shell -p cargo rustc works). The cargo
# build goes to $XDG_CACHE_HOME/matrix-path-picker, not into the repo.
# check needs nothing but nix; it builds one package, not the whole machine.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CRATE="$REPO/matrix/home/path-picker"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/matrix-path-picker}"

cmd="${1:-}"
[ $# -gt 0 ] && shift

case "$cmd" in
  run)
    cargo build --release --manifest-path "$CRATE/Cargo.toml"
    exec "$CARGO_TARGET_DIR/release/matrix-path-picker-tui" "$@"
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
        # A phone (matrix.machine.system = "android" in its host file) is no NixOS host.
        if [ -f "$dir/default.nix" ] && [ "$(nix-instantiate --eval --strict --argstr name "$(basename "$dir")" -E "{ name }: ((import $REPO/matrix/helpers/machines.nix { }).\${name} or { }).system or \"nixos\"" 2>/dev/null)" != '"android"' ]; then
          HOST="$(basename "$dir")"
          break
        fi
      done
    fi
    TMP="$(mktemp -d)"
    trap 'rm -rf "$TMP"' EXIT
    # Everything but git's own data and the cloned reference repos.
    tar -C "$REPO" --exclude=./.git --exclude=./referanced-repo --exclude='./*/target' -cf - . | tar -C "$TMP" -xf -
    nice -n 19 nix build --impure --no-link --print-out-paths --max-jobs 1 --cores 4 --expr "
      let
        flake = builtins.getFlake \"path:$TMP\";
        user = flake.nixosConfigurations.$HOST.config.home-manager.users;
        home = user.\${builtins.head (builtins.attrNames user)};
      in builtins.head (builtins.filter (p: (p.name or \"\") == \"matrix-path-picker\") home.home.packages)
    "
    ;;
  *)
    sed -n '2,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
