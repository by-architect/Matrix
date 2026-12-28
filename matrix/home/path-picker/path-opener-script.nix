# path-opener-script — `matrix-path-opener` (super+e): the file picker as a
# launcher. It opens the picker in its own Ghostty window, starting where the
# last pick was (home, or startPath, until something is picked), and opens
# what you pick with its default app.
# xdg-portal.nix builds it next to matrix-path-picker.
# Inside the string, '' is written ''' and ${ is written ''${.
{ lib, terminal ? [ ], xdgOpen, ... }:

''
OPENER_TERMINAL=(${lib.escapeShellArgs terminal})
XDG_OPEN=${lib.escapeShellArg xdgOpen}
SELF=$(realpath -- "''${BASH_SOURCE[0]}")

# Inside the window: pick, then hand the path to the default app. The app is
# started by Hyprland itself (as if from the launcher), not by this window,
# so closing the window cannot take it down; without Hyprland, setsid cuts
# it loose instead. Esc in the picker opens nothing.
if [ "''${1:-}" = "--inside" ]; then
    if ! picked=$(matrix-path-picker --suggested "$HOME"); then
        exit 0
    fi
    while IFS= read -r path; do
        if [ -z "$path" ]; then
            continue
        fi
        # Quote the path for the shell, then the whole command for Lua.
        command=$(printf '%q %q' "$XDG_OPEN" "$path" | jq -Rs .)
        if ! hyprctl dispatch "hl.dsp.exec_cmd($command)" >/dev/null 2>&1; then
            setsid -f "$XDG_OPEN" "$path" </dev/null >/dev/null 2>&1
        fi
    done <<<"$picked"
    exit 0
fi

exec "''${OPENER_TERMINAL[@]}" "$SELF" --inside
''
