#!/usr/bin/env bash
# Only change modes and fallback scaling at connection time.
set -euo pipefail
if (( $# )); then
    # The packaged script must supply its own scales.
    script=$1
    unset SCALES
else
    script="$(dirname "$0")/../modules/home-manager/desktop/main/umbriel/outputs.sh"
    export SCALES='{"eDP-1":1.6,"DP-2":1,"*":1.6}'
fi
umbriel() {
    case "$*" in
        "subscribe outputs")
            cat <<'JSON'
{"event":"outputs","data":[{"name":"eDP-1","enabled":true,"modes":[{"width":3120,"height":2080},{"width":1280,"height":720,"current":true}]},{"name":"DP-2","enabled":true,"modes":[{"width":1920,"height":1080,"current":true}]}]}
{"event":"outputs","data":[{"name":"eDP-1","enabled":true},{"name":"HDMI-A-1","enabled":true,"modes":[]}]}
{"event":"outputs","data":[{"name":"HDMI-A-1","enabled":true,"scale":1.25}]}
{"event":"outputs","data":[{"name":"HDMI-A-1","enabled":false}]}
{"event":"outputs","data":[{"name":"HDMI-A-1","enabled":true,"modes":[]}]}
JSON
            ;;
        *) echo "$*" ;;
    esac
}
# shellcheck disable=SC1090
actual=$(source "$script")
expected='config set output."eDP-1".mode "3120x2080"
config set output."HDMI-A-1".scale 1.6
config set output."HDMI-A-1".scale 1.6'
if [[ "$actual" != "$expected" ]]; then
    printf 'Unexpected display changes:\n%s\n' "$actual" >&2
    exit 1
fi
