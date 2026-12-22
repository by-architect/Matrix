#!/usr/bin/env bash
# qutebrowser-workspaces-test.sh — the qutebrowser workspaces' tests
# (modules/home-manager/apps/qutebrowser/workspaces).
#
# How it works:
#   1. The unit tests (qutebrowser-workspaces/test_*.py): the data model,
#      Zen's files and the merge, Zen's sync records, and the sync helper
#      (zensync.py) against a stand-in for Mozilla's servers
#      (fake_mozilla.py); plain python3 with the cryptography package, no
#      Qt, a few seconds.
#   2. The end-to-end test (qutebrowser-workspaces/e2e.py): a real qutebrowser,
#      hidden (offscreen), on throwaway profiles, with a local web server,
#      driven through every :ws- command, the sidebar's clicks and menus, a
#      restart, a Zen import, the container picker (Alt+E), closing tabs
#      (the next awake one, the empty page) and the sync with Zen (signing
#      in, joining, changes both ways, against the same stand-in); about
#      five minutes. It needs the qutebrowser the module installs on PATH,
#      and its own IPC socket (so not inside a sandbox that blocks sockets);
#      the container picker part also needs nix-instantiate and jq (it is
#      skipped without them).
#   3. Exits 1 when a test failed; e2e.py then keeps its logs and says where.
#
#   tests/qutebrowser-workspaces-test.sh           both
#   tests/qutebrowser-workspaces-test.sh --unit    the unit tests only
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "Unit tests"
python3 -m unittest discover -s "$HERE/qutebrowser-workspaces" -p 'test_*.py'

if [ "${1:-}" = "--unit" ]; then
  exit 0
fi

command -v qutebrowser >/dev/null 2>&1 \
  || { echo "qutebrowser is not on PATH: the end-to-end test needs it." >&2; exit 1; }
echo
echo "End-to-end test (a hidden qutebrowser)"
python3 "$HERE/qutebrowser-workspaces/e2e.py"
