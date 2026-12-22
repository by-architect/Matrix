# path-picker-script — the shell script behind `matrix-path-picker`, the
# file dialog's front door. It opens the terminal window; the picker itself
# is the Rust program in path-picker/ (matrix-path-picker-tui).
# xdg-portal.nix passes the settings in and builds it.
# Inside the string, '' is written ''' and ${ is written ''${.
{ lib
, terminal ? [ ]
, configFile
, fallbackPath ? ""
, ...
}:

''
PICKER_TERMINAL=(${lib.escapeShellArgs terminal})
PICKER_CONFIG=${lib.escapeShellArg (toString configFile)}

# Tools the picker brings for a machine that has none of its own (adb), put
# after yours on PATH: an adb that differs from the one Android Studio
# started replaces its server.
PATH="$PATH:"${lib.escapeShellArg fallbackPath}

# Entry points:
#
#   matrix-path-picker [--mode M] [--suggested P] [--start D] [--out F]
#       By hand: the picker in the terminal you are in, starting in the
#       folder you are in. It prints the chosen paths, one per line, and
#       exits 0; a cancel prints nothing and exits 1. Modes: open (the
#       default), open-many, folder, folders, save. xdg-open takes one path
#       as an argument, not from stdin, so to open what you pick:
#         matrix-path-picker | xargs -r -d '\n' -n1 xdg-open
#         f=$(matrix-path-picker) && xdg-open "$f"
#       (--here, the old way to ask for this, still works.)
#   matrix-path-picker MULTIPLE DIRECTORY SAVE PATH OUT [DEBUG]
#       What the portal runs (see xdg-desktop-portal-termfilechooser(5)):
#       $1 1 = the app accepts more than one path, $2 1 = it wants a folder,
#       $3 1 = it is saving (the path need not exist yet), $4 the path it
#       suggested, $5 the file to write the chosen paths into, one per line,
#       $6 1 = trace. Opens a fullscreen terminal running the picker and
#       waits for it. Writing nothing and exiting non-zero is how a cancel
#       is reported. The portal always passes these; nothing else does.
#
# Runs under writeShellApplication's `set -euo pipefail`, which is why tests
# are written as `if`s: a bare `[ x ] && y` that tests false would end it.

SELF=$(realpath -- "''${BASH_SOURCE[0]}")

portal() {
    local multiple=''${1:-0} directory=''${2:-0} save=''${3:-0} suggested=''${4:-} out=''${5:-} debug=''${6:-0}
    if [ "$debug" = "1" ]; then
        set -x
    fi
    if [ -z "$out" ]; then
        echo "matrix-path-picker: called with no output file — not by the portal?" >&2
        echo "  to pick in this terminal: matrix-path-picker" >&2
        exit 1
    fi

    local mode=open
    if [ "$save" = "1" ]; then
        mode=save
    elif [ "$directory" = "1" ]; then
        mode=folder
        if [ "$multiple" = "1" ]; then
            mode=folders
        fi
    elif [ "$multiple" = "1" ]; then
        mode=open-many
    fi

    # The portal is a D-Bus-activated user service, which in a Hyprland
    # session started from a TTY can come up before WAYLAND_DISPLAY was pushed
    # into the user environment. The terminal cannot open without it, so
    # find the socket.
    if [ -z "''${WAYLAND_DISPLAY:-}" ]; then
        local sock
        for sock in "''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"/wayland-*; do
            case $sock in *.lock) continue ;; esac
            if [ -S "$sock" ]; then
                export WAYLAND_DISPLAY=''${sock##*/}
                break
            fi
        done
    fi
    if [ -z "''${WAYLAND_DISPLAY:-}" ]; then
        notify-send -u critical "File picker" "No Wayland display — cannot open the picker" 2>/dev/null || true
        exit 1
    fi

    : >"$out"
    "''${PICKER_TERMINAL[@]}" "$SELF" --tui --mode "$mode" --suggested "$suggested" --out "$out" || true
    if [ -s "$out" ]; then
        exit 0
    fi
    exit 1
}

# By hand: in this terminal, from the folder the shell is in, unless the
# arguments say where (--suggested, --start).
here() {
    local arg
    for arg in "$@"; do
        case $arg in
        --suggested | --start) exec matrix-path-picker-tui --config "$PICKER_CONFIG" "$@" ;;
        esac
    done
    exec matrix-path-picker-tui --config "$PICKER_CONFIG" --start "$PWD" "$@"
}

case ''${1:-} in
--tui)
    # Inside the portal's window: the portal said where.
    shift
    exec matrix-path-picker-tui --config "$PICKER_CONFIG" "$@"
    ;;
--here)
    shift
    here "$@"
    ;;
"" | --mode | --suggested | --start | --out)
    here "$@"
    ;;
-h | --help)
    sed -n '/^# Entry points/,/^# Runs under/{/^# Runs under/d;s/^# \{0,1\}//;p}' "$SELF"
    ;;
*) portal "$@" ;;
esac
''
