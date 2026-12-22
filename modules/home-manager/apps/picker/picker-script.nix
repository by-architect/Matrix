# picker-script — the shell script behind `matrix-picker`, the basic picker.
# default.nix puts MENU, INPUT and PASSWORD_ARGS (programs.picker.command,
# inputCommand and passwordArgs, as bash arrays) in front of it and builds it
# with writeShellApplication (`set -euo pipefail`).
# Inside the string, '' is written ''' and ${ is written ''${.
{ ... }:

''
usage() {
    cat <<'EOF'
matrix-picker — pick one line from a list, in a small menu.

  printf '%s\n' red green blue | matrix-picker [--prompt TEXT] [--placeholder TEXT] [--index]
  matrix-picker --input [--password] [--prompt TEXT] [--placeholder TEXT]

The choices come on stdin, one per line, and the picked one is printed.
Esc prints nothing and exits 1.

  --prompt TEXT       the text before the search box (default "› ")
  --placeholder TEXT  the grey hint in the empty search box
  --index             print the picked line's number (from 0) instead
  --input             ask for a line of text instead, and print it
  --password          the same, hidden while it is typed

The menu is programs.picker.command (for --input, inputCommand): fuzzel,
unless the host set another.
EOF
}

prompt="› "
placeholder=""
index=0
input=0
password=0
while [ $# -gt 0 ]; do
    case $1 in
        --prompt=*) prompt=''${1#*=} ;;
        --placeholder=*) placeholder=''${1#*=} ;;
        --prompt | --placeholder)
            if [ $# -lt 2 ]; then
                echo "matrix-picker: $1 needs a value" >&2
                exit 2
            fi
            if [ "$1" = "--prompt" ]; then
                prompt=$2
            else
                placeholder=$2
            fi
            shift
            ;;
        --index) index=1 ;;
        --input) input=1 ;;
        --password)
            input=1
            password=1
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            echo "matrix-picker: unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
    shift
done

# A menu, with the caller's texts in place of {prompt} and {placeholder}.
# The replacement is quoted, so the texts go in exactly as given (bash would
# otherwise read an & in them as "the matched text").
args=()
filled() {
    local arg
    for arg in "$@"; do
        arg=''${arg//"{prompt}"/"$prompt"}
        arg=''${arg//"{placeholder}"/"$placeholder"}
        args+=("$arg")
    done
}

# A line of text: the input menu, with no choices; Esc or nothing typed is
# nothing.
if [ "$input" = 1 ]; then
    if [ "$index" = 1 ]; then
        echo "matrix-picker: --index lists choices, --input asks for text: not both" >&2
        exit 2
    fi
    filled "''${INPUT[@]}"
    if [ "$password" = 1 ]; then
        args+=("''${PASSWORD_ARGS[@]}")
    fi
    if ! typed=$("''${args[@]}" </dev/null); then
        exit 1
    fi
    typed=''${typed%%$'\n'*}
    if [ -z "$typed" ]; then
        exit 1
    fi
    printf '%s\n' "$typed"
    exit 0
fi

mapfile -t choices
if [ "''${#choices[@]}" -eq 0 ]; then
    exit 1
fi
filled "''${MENU[@]}"

# Esc, a closed menu, or a menu that could not start: nothing was picked.
if ! picked=$(printf '%s\n' "''${choices[@]}" | "''${args[@]}"); then
    exit 1
fi
picked=''${picked%%$'\n'*}
if [ -z "$picked" ]; then
    exit 1
fi

if [ "$index" = 0 ]; then
    printf '%s\n' "$picked"
    exit 0
fi
for i in "''${!choices[@]}"; do
    if [ "''${choices[$i]}" = "$picked" ]; then
        echo "$i"
        exit 0
    fi
done
# Typed text that is not one of the choices (menus that allow it).
exit 1
''
