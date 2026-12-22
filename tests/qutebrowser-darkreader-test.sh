#!/usr/bin/env bash
# qutebrowser-darkreader-test.sh — the test of Dark Reader in qutebrowser
# (modules/home-manager/apps/qutebrowser/darkreader.nix).
#
# How it works: builds the two user scripts from darkreader.nix, then runs
# qutebrowser-darkreader/e2e.py, a real qutebrowser, hidden (offscreen), on a
# throwaway profile with local pages: layers a page keeps see-through with a
# variable (Tailwind's and Bootstrap's bg-opacity) must stay as see-through
# under Dark Reader, and on a page whose Content Security Policy refuses
# inline scripts Dark Reader's helper must still run, and leave when Dark
# Reader is turned off for the site. About fifteen seconds. It needs nix (to
# build the scripts), the qutebrowser the module installs, and its own IPC
# socket (so not inside a sandbox that blocks sockets). Exits 1 when a check
# failed, keeping the files.
#
#   tests/qutebrowser-darkreader-test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODULE="$HERE/../modules/home-manager/apps/qutebrowser/darkreader.nix"

for tool in qutebrowser nix; do
  command -v "$tool" >/dev/null 2>&1 \
    || { echo "$tool is not on PATH: the test needs it." >&2; exit 1; }
done

echo "== Building Dark Reader's user scripts =="
SCRIPTS="$(nix build --impure --no-link --print-out-paths --expr "
  let pkgs = import <nixpkgs> {}; in
  import $MODULE { inherit pkgs; inherit (pkgs) lib; }
")" || { echo "build failed" >&2; exit 1; }
python3 "$HERE/qutebrowser-darkreader/e2e.py" "$SCRIPTS"
