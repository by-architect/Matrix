#!/usr/bin/env bash
# qutebrowser-address-test.sh — the test of Ctrl+L in qutebrowser
# (modules/home-manager/apps/qutebrowser/address-hook.nix).
#
# How it works: runs qutebrowser-address/e2e.py, a real qutebrowser, hidden
# (offscreen), on a throwaway profile with local pages and search shortcuts:
# the address or a search's words come up selected, near misses show the
# address, and typing over them opens the new text in the same tab. About
# fifteen seconds. It needs the qutebrowser the module installs and
# nix-instantiate on PATH, and its own IPC socket (so not inside a sandbox
# that blocks sockets). Exits 1 when a check failed, keeping the files.
#
#   tests/qutebrowser-address-test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

for tool in qutebrowser nix-instantiate; do
  command -v "$tool" >/dev/null 2>&1 \
    || { echo "$tool is not on PATH: the test needs it." >&2; exit 1; }
done
python3 "$HERE/qutebrowser-address/e2e.py"
