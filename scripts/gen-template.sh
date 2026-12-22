#!/usr/bin/env bash
# gen-template.sh — rewrite the TEMPLATE.nix files from the modules themselves.
#
# How it works:
#   1. Copies the repo (without .git) to a temp folder, so files git does not
#      track yet are seen too.
#   2. Lists the modules: every file whose header has a "Use it:" line,
#      and the option paths it declares (scripts/template/render.py scan).
#   3. Loads one host from the copy with every module imported, and lists
#      every option this repo declares, with its default and the first
#      sentence of its description (scripts/template/dump-options.nix).
#   4. Writes hosts/TEMPLATE.nix (every module as an import, then its
#      settings), and the option list at the end of modules/server,
#      modules/system/services and modules/home-manager/apps TEMPLATE.nix
#      (scripts/template/render.py). Secret values are hidden.
#
# Run it after adding or changing a module:
#   scripts/gen-template.sh                   (uses the first NixOS host in hosts/)
#   scripts/gen-template.sh nebuchadnezzar    (or a host you name)
#
# An option's explanation is the first sentence of its `description`, so
# keep that sentence short and plain.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Python renders the files; borrow it from nixpkgs when it is not installed.
if ! command -v python3 >/dev/null 2>&1; then
  exec nix-shell -p python3 --run "$(printf '%q ' "$0" "$@")"
fi

# A phone (matrix.machine.system = "android" in its host file) is no NixOS host.
is_phone() {
  [ "$(nix-instantiate --eval --strict --argstr name "$1" -E "{ name }: ((import $REPO/matrix/helpers/machines.nix { }).\${name} or { }).system or \"nixos\"" 2>/dev/null)" = '"android"' ]
}

HOST="${1:-}"
if [ -z "$HOST" ]; then
  for dir in "$REPO"/hosts/*/; do
    if [ -f "$dir/default.nix" ] && ! is_phone "$(basename "$dir")"; then
      HOST="$(basename "$dir")"
      break
    fi
  done
fi
[ -n "$HOST" ] || { echo "no host found in hosts/" >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "Copying the repo…"
# .claude at any depth: Claude Code leaves .claude/ folders where it edits.
# No secrets/: the machines' data is in the vault now, and a copy of that old
# folder left here would go into the store with the rest.
rsync -a --exclude='/.git' --exclude='/secrets' --exclude='.claude' "$REPO/" "$TMP/tree/"

echo "Listing the modules…"
python3 "$REPO/scripts/template/render.py" scan "$TMP/tree" > "$TMP/modules.json"

echo "Reading every option (host $HOST; this takes a minute or two)…"
nix eval --impure --json \
  --option extra-experimental-features 'nix-command flakes' \
  --expr "import $TMP/tree/scripts/template/dump-options.nix { flake = \"path:$TMP/tree\"; host = \"$HOST\"; modulesFile = $TMP/modules.json; }" \
  > "$TMP/options.json"

python3 "$REPO/scripts/template/render.py" render "$TMP/options.json" "$TMP/modules.json" "$REPO"
