#!/usr/bin/env bash
# qutebrowser-routes-test.sh — the tests of VPN, Tor and custom DNS in qutebrowser, per tab
# and for all of it (modules/home-manager/apps/qutebrowser/routes, and the
# workspaces plugin's route.py).
#
# How it works:
#   1. The unit tests: the proxy (matrix-qute-route) and the VPN's namespace
#      helper (matrix-qute-vpn), their parsing, the proxy at work on this
#      machine (custom DNS too), the custom DNS entries' editor (matrix-hosts)
#      (qutebrowser-routes/test_*.py), and the plugin's ways and the data
#      model (qutebrowser-workspaces/test_route.py); plain python3, no Qt, a
#      second.
#   2. The end-to-end test (qutebrowser-routes/e2e.py): a VPN made for it
#      (an OpenVPN server in a namespace of its own, no root), the proxy, and
#      a real, hidden qutebrowser sending a tab, then all of it, through the
#      VPN, killing openvpn (nothing may go direct) and starting again;
#      about a minute. --tor adds a tab through Tor (needs the internet). It
#      needs qutebrowser, openvpn, pasta and dnspython (looked for in the Nix
#      store too), and namespaces and /dev/net/tun, so not inside a sandbox.
#   3. Exits 1 when a test failed; e2e.py then keeps its work folder and says
#      where.
#
#   tests/qutebrowser-routes-test.sh           both
#   tests/qutebrowser-routes-test.sh --unit    the unit tests only
#   tests/qutebrowser-routes-test.sh --tor     both, and a tab through Tor
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "Unit tests"
python3 -m unittest discover -s "$HERE/qutebrowser-routes" -p 'test_*.py'
python3 -m unittest discover -s "$HERE/qutebrowser-workspaces" -p 'test_route.py'

if [ "${1:-}" = "--unit" ]; then
  exit 0
fi

command -v qutebrowser >/dev/null 2>&1 \
  || { echo "qutebrowser is not on PATH: the end-to-end test needs it." >&2; exit 1; }
echo
echo "End-to-end test (a VPN of its own, a hidden qutebrowser)"
python3 "$HERE/qutebrowser-routes/e2e.py" "$@"
