# runner-script — the qutebrowser userscript behind the runner (Alt+Enter): lists
# the runner's commands in the basic picker and runs the one picked.
# default.nix puts PICKER (matrix-picker's path) and NAMES / COMMANDS (from
# runner-data.nix and programs.qutebrowser.runnerCommands, as bash arrays) in
# front of it and builds it with writeShellApplication (`set -euo pipefail`).
# Inside the string, '' is written ''' and ${ is written ''${.
{ ... }:

''
# qutebrowser starts it (`spawn --userscript matrix-runner`) and reads the
# commands it writes to $QUTE_FIFO, one per line.
if [ -z "''${QUTE_FIFO:-}" ]; then
    echo "matrix-runner: start it from qutebrowser: Alt+Enter or :spawn --userscript matrix-runner" >&2
    exit 2
fi

# Esc in the picker runs nothing.
if ! i=$(printf '%s\n' "''${NAMES[@]}" | "$PICKER" --index --prompt "Run › " --placeholder "Search the commands"); then
    exit 0
fi
printf '%s\n' "''${COMMANDS[$i]}" >>"$QUTE_FIFO"
''
