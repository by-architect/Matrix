#!/usr/bin/env bash
# qutebrowser-adblock-test.sh — the qutebrowser adblock plugin's tests
# (modules/home-manager/apps/qutebrowser/adblock-plugin).
#
# How it works:
#   1. The unit test (qutebrowser-adblock/test_youtube.js, in Node): YouTube's
#      answers lose their ads and keep the rest; under a second.
#   2. The end-to-end test (qutebrowser-adblock/e2e.py): a real qutebrowser,
#      hidden (offscreen), on throwaway profiles, with a local page of made-up
#      ads and a test filter list; every kind of element hiding, and none with
#      adblock off for the site. About half a minute. It needs the qutebrowser
#      the module installs on PATH, and its own IPC socket (so not inside a
#      sandbox that blocks sockets).
#   3. Exits 1 when a test failed; e2e.py then keeps its logs and says where.
#
#   tests/qutebrowser-adblock-test.sh           both
#   tests/qutebrowser-adblock-test.sh --unit    the unit test only
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

command -v node >/dev/null 2>&1 \
  || { echo "node is not on PATH: the unit test needs it." >&2; exit 1; }
echo "Unit test (youtube.js)"
node "$HERE/qutebrowser-adblock/test_youtube.js"

if [ "${1:-}" = "--unit" ]; then
  exit 0
fi

command -v qutebrowser >/dev/null 2>&1 \
  || { echo "qutebrowser is not on PATH: the end-to-end test needs it." >&2; exit 1; }
echo
echo "End-to-end test (a hidden qutebrowser)"
python3 "$HERE/qutebrowser-adblock/e2e.py"
