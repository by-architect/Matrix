# containers-script — the qutebrowser userscript behind the container picker
# (Alt+E, and the runner's container lines). It lists the workspaces'
# containers in the basic picker, the same menu the runner (Alt+,) uses, and
# has qutebrowser do what was asked with the one picked:
#   tab     the current tab, opened again in it (:ws-tab-container)
#   space   new tabs of the space shown open in it (:ws-container)
# "New temporary container" (white) is there in both: a container made for
# it, kept in memory only, gone with its cookies when its last tab closes (in
# "space": a new one for each new tab). There is no "no container": a tab
# without one gets a temporary one.
# The containers come from the workspaces file ($QUTE_DATA_DIR/workspaces.json),
# which the plugin saves at once when a container is made or changed.
# default.nix puts PICKER (matrix-picker's path) in front of it and builds it
# with writeShellApplication (`set -euo pipefail`, jq on PATH).
# Inside the string, '' is written ''' and ${ is written ''${.
{ ... }:

''
# qutebrowser starts it (`spawn --userscript matrix-containers <what>`) and
# reads the commands it writes to $QUTE_FIFO, one per line.
if [ -z "''${QUTE_FIFO:-}" ]; then
    echo "matrix-containers: start it from qutebrowser: Alt+E, or the runner (Alt+,)" >&2
    exit 2
fi

what="''${1:-tab}"
case "$what" in
    tab) prompt="Open this tab again in › " ;;
    space) prompt="New tabs of this space in › " ;;
    *)
        echo "matrix-containers: say tab or space, not $what" >&2
        exit 2
        ;;
esac

file="''${QUTE_DATA_DIR:-$HOME/.local/share/qutebrowser}/workspaces.json"

# The color's dot, as the sidebar marks a container's tabs with its color.
dot() {
    case "$1" in
        blue | turquoise | cyan) printf '🔵' ;;
        green) printf '🟢' ;;
        yellow) printf '🟡' ;;
        orange) printf '🟠' ;;
        red) printf '🔴' ;;
        pink | purple) printf '🟣' ;;
        *) printf '⚫' ;;
    esac
}

# The container the space shown uses now ("temp": a new temporary one for
# each tab, as with none), marked with ✓ in "space".
current=0
names=()
keys=()
if [ -r "$file" ]; then
    current=$(jq -r ".activeZenSpace as \$a | ([.spaces[]? | select(.uuid == \$a) | if .qutebrowserTemporaryTabs == true then \"temp\" else .containerTabId end] | first) // 0" "$file" 2>/dev/null || echo 0)
    while IFS=$'\t' read -r id color name; do
        mark=""
        if [ "$what" = space ] && [ "$id" = "$current" ]; then
            mark="  ✓"
        fi
        names+=("$(dot "$color") $name$mark")
        # The command names it by name when that reads well on the command
        # line, by number otherwise (spaces, quotes, ;, or a name like "none").
        case "$name" in
            "" | [Nn][Oo][Nn][Ee] | [Dd][Ee][Ff][Aa][Uu][Ll][Tt] | *[[:space:]\;\"\'\\]*) keys+=("$id") ;;
            *) keys+=("$name") ;;
        esac
    done < <(jq -r '.containers.identities[]? | select(.public != false) | [.userContextId, .color, .name] | @tsv' "$file" 2>/dev/null)
fi
mark=""
if [ "$what" = space ] && { [ "$current" = temp ] || [ "$current" = 0 ]; }; then
    mark="  ✓"
fi
if [ "$what" = space ]; then
    names+=("⚪ A new temporary container for each tab$mark")
else
    names+=("⚪ New temporary container (gone with its last tab)")
fi
keys+=("temp")

# Esc in the picker does nothing.
if ! i=$(printf '%s\n' "''${names[@]}" | "$PICKER" --index --prompt "$prompt" --placeholder "Search the containers"); then
    exit 0
fi
key="''${keys[$i]}"
case "$what" in
    tab) echo "ws-tab-container $key" ;;
    space) echo "ws-container $key" ;;
esac >>"$QUTE_FIFO"
''
