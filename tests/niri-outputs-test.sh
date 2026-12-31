#!/usr/bin/env bash
# Simulate a laptop, a known external display and an unknown hot-plugged one.
set -euo pipefail
if (( $# )); then
    # The packaged script must supply its own scales.
    script=$1
    unset SCALES
else
    script="$(dirname "$0")/../modules/home-manager/desktop/main/niri/outputs.sh"
    export SCALES='{"eDP-1":1.6,"DP-2":1,"*":1.6}'
fi
niri() {
    case "$*" in
        "msg --json event-stream")
            cat <<'JSON'
{"WorkspacesChanged":{"workspaces":[{"output":"eDP-1"},{"output":"eDP-1"},{"output":"DP-2"}]}}
{"WorkspaceActivated":{"id":1}}
{"WorkspacesChanged":{"workspaces":[{"output":"DP-2"},{"output":"eDP-1"},{"output":"HDMI-A-1"}]}}
{"WorkspacesChanged":{"workspaces":[{"output":"eDP-1"}]}}
{"WorkspacesChanged":{"workspaces":[{"output":"eDP-1"},{"output":"HDMI-A-1"}]}}
JSON
            ;;
        "msg --json outputs")
            echo '{"eDP-1":{"modes":[{"width":3120,"height":2080},{"width":1280,"height":720}]},"DP-2":{"modes":[{"width":1920,"height":1080}]}}'
            ;;
        *) echo "$*" ;;
    esac
}
# shellcheck disable=SC1090
actual=$(source "$script")
expected='msg output DP-2 mode 1920x1080
msg output eDP-1 mode 3120x2080
msg output HDMI-A-1 scale 1.6
msg output HDMI-A-1 scale 1.6'
if [[ "$actual" != "$expected" ]]; then
    printf 'Unexpected display changes:\n%s\n' "$actual" >&2
    exit 1
fi
