#!/usr/bin/env bash
# qutebrowser-downloads-test.sh — the test of qutebrowser's downloads
# (modules/home-manager/apps/qutebrowser: downloads-hook.nix hands them to fct,
# download-picker-hook.nix asks where to save the ones qutebrowser keeps).
#
# How it works:
#   1. qutebrowser-downloads/e2e.py: a real, hidden qutebrowser with the
#      workspaces plugin and both hooks (rendered from Nix), stand-ins for
#      matrix-download and the path picker, and a web server here: downloads
#      from normal tabs (temporary containers), :download and a container's
#      tab go to fct with their cookies (after a restart too, from disk), and
#      with fct off the path picker asks where; about half a minute.
#   2. It needs qutebrowser and nix-instantiate, and qutebrowser's own IPC
#      socket (so not inside a sandbox that blocks sockets).
#   3. Exits 1 when a check failed; e2e.py then keeps its work folder.
#
#   tests/qutebrowser-downloads-test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
command -v qutebrowser >/dev/null 2>&1 \
  || { echo "qutebrowser is not on PATH: the test needs it." >&2; exit 1; }
python3 "$HERE/qutebrowser-downloads/e2e.py" "$@"
