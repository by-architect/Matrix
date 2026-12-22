#!/usr/bin/env bash
# qutebrowser-cards-test.sh — the test of filling payment card forms from the
# vault in qutebrowser (modules/home-manager/apps/qutebrowser: card-fill.nix,
# page-fill.nix's matrixFillCard, card-frame.nix).
#
# How it works:
#   1. qutebrowser-cards/e2e.py: a real, hidden qutebrowser fills a test card
#      into card forms of every kind (autocomplete-marked, Turkish with a
#      split number and lists, inside a frame of another site, split over
#      frames) and checks the values the pages saw; about half a minute.
#   2. It needs qutebrowser and nix-instantiate, and qutebrowser's own IPC
#      socket (so not inside a sandbox that blocks sockets).
#   3. Exits 1 when a check failed; e2e.py then keeps its work folder.
#
#   tests/qutebrowser-cards-test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
command -v qutebrowser >/dev/null 2>&1 \
  || { echo "qutebrowser is not on PATH: the test needs it." >&2; exit 1; }
python3 "$HERE/qutebrowser-cards/e2e.py" "$@"
