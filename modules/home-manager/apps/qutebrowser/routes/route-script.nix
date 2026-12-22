# route-script — the qutebrowser userscript behind the runner's "VPN for this
# tab" and "VPN for qutebrowser: on": lists the VPNs (the .ovpn files of the
# VPN folder) in the basic picker, the same menu the runner uses, and has
# qutebrowser send the tab, or all of it, through the one picked:
#   tab   the current tab (:ws-tab-route vpn:NAME)
#   all   all of qutebrowser (:ws-route vpn:NAME)
# Each line says how that VPN is doing (status.json, written by
# matrix-qute-route); ✓ marks the one all of qutebrowser goes through. A VPN
# whose .ovpn asks for a user name and password, with no NAME.auth beside it
# yet, has them asked here first (the password hidden) and kept in NAME.auth
# (0600), so it is asked once.
# default.nix puts PICKER (matrix-picker's path) and FOLDER (the VPN folder) in
# front of it and builds it with writeShellApplication (`set -euo pipefail`,
# jq on PATH). Inside the string, '' is written ''' and ${ is written ''${.
{ ... }:

''
# qutebrowser starts it (`spawn --userscript matrix-route <what>`) and reads
# the commands it writes to $QUTE_FIFO, one per line.
if [ -z "''${QUTE_FIFO:-}" ]; then
    echo "matrix-route: start it from qutebrowser: the runner (Alt+Enter), VPN for this tab" >&2
    exit 2
fi

what="''${1:-tab}"
case "$what" in
    tab)
        prompt="VPN for this tab › "
        command="ws-tab-route"
        ;;
    all)
        prompt="VPN for qutebrowser › "
        command="ws-route"
        ;;
    *)
        echo "matrix-route: say tab or all, not $what" >&2
        exit 2
        ;;
esac

status="''${MATRIX_ROUTE_DIR:-''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/matrix-qute-route}/status.json"
saved="''${QUTE_DATA_DIR:-$HOME/.local/share/qutebrowser}/matrix-route.json"
current=""
if [ "$what" = all ] && [ -r "$saved" ]; then
    current=$(jq -r '.all // ""' "$saved" 2>/dev/null || true)
fi

names=()
labels=()
shopt -s nullglob
for file in "$FOLDER"/*.ovpn; do
    [ -f "$file" ] || continue
    name=$(basename "$file" .ovpn)
    # Names qutebrowser's command line can't carry, or hidden files.
    case "$name" in
        .* | *";"* | "") continue ;;
    esac
    state=""
    if [ -r "$status" ]; then
        state=$(jq -r --arg n "$name" '.vpn[$n].state // ""' "$status" 2>/dev/null || true)
    fi
    label="🛡 $name"
    case "$state" in
        up) label+="  · connected" ;;
        starting) label+="  · connecting…" ;;
        failed) label+="  · failed last time" ;;
    esac
    if [ "$current" = "vpn:$name" ]; then
        label+="  ✓"
    fi
    names+=("$name")
    labels+=("$label")
done

if [ "''${#names[@]}" -eq 0 ]; then
    echo "message-error No VPN yet: put .ovpn files in $FOLDER (or have the host file link them there, then rebuild)." >>"$QUTE_FIFO"
    exit 0
fi

# Esc in the picker does nothing.
if ! i=$(printf '%s\n' "''${labels[@]}" | "$PICKER" --index --prompt "$prompt" --placeholder "Search the VPNs"); then
    exit 0
fi
name="''${names[$i]}"

# A bare "auth-user-pass": openvpn would ask on a terminal there is none of.
if grep -qiE '^[[:space:]]*auth-user-pass[[:space:]]*$' "$FOLDER/$name.ovpn" && [ ! -e "$FOLDER/$name.auth" ]; then
    user=$("$PICKER" --input --prompt "$name: user name › " --placeholder "The VPN's user name" </dev/null) || exit 0
    password=$("$PICKER" --password --prompt "$name: password › " --placeholder "The VPN's password" </dev/null) || exit 0
    if [ -z "$user" ]; then
        exit 0
    fi
    (
        umask 077
        printf '%s\n%s\n' "$user" "$password" >"$FOLDER/$name.auth"
    )
fi

echo "$command vpn:$name" >>"$QUTE_FIFO"
''
