# shellcheck shell=bash
# Invoked through one symlink per command. Only translate copy requests.
# The native programs handle reads, clearing, primary selections and modes
# such as --sensitive and --paste-once that a group copy cannot honour.
tool=${0##*/}
original=("$@")
case "$tool" in
  wl-copy)
    while (( $# )); do
      case "$1" in
        --) shift; break ;;
        -n|--trim-newline) export MATRIX_COPY_TRIM_NEWLINE=1 ;;
        -t|--type)
          (( $# >= 2 )) || exec wl-copy "${original[@]}"
          export MATRIX_COPY_TYPE="$2"
          shift ;;
        --type=*) export MATRIX_COPY_TYPE="${1#*=}" ;;
        -*) exec wl-copy "${original[@]}" ;;
        *) break ;;
      esac
      shift
    done
    ;;
  xclip)
    files=()
    while (( $# )); do
      case "$1" in
        -i|-in|-silent) ;;
        -r|-rmlastnl) export MATRIX_COPY_TRIM_NEWLINE=1 ;;
        -sel|-selection)
          case "${2:-}" in
            c|clip|clipboard) shift ;;
            *) exec xclip "${original[@]}" ;;
          esac ;;
        -t|-target)
          [[ ${2:-} == UTF8_STRING ]] || exec xclip "${original[@]}"
          shift ;;
        --) files+=("${@:2}"); break ;;
        -*) exec xclip "${original[@]}" ;;
        *) files+=("$1") ;;
      esac
      shift
    done
    case ${#files[@]} in
      0) exec matrix-copy ;;
      1) exec matrix-copy < "${files[0]}" ;;
      *) cat -- "${files[@]}" | matrix-copy; exit ;;
    esac
    ;;
  xsel)
    input=false
    for arg in "$@"; do
      case "$arg" in
        -i|--input|-ib|-bi) input=true ;;
        -b|--clipboard) ;;
        *) exec xsel "${original[@]}" ;;
      esac
    done
    if [[ $input == false && -t 0 ]]; then exec xsel "${original[@]}"; fi
    exec matrix-copy
    ;;
  termux-clipboard-set|pbcopy)
    case "${1:-}" in
      -h|--help) exec matrix-copy --help ;;
      --) shift ;;
    esac
    ;;
esac

# Keep the payload off the matrix-copy and SSH command lines. Argument
# input, like a pipe, must not acquire an extra trailing newline.
if (( $# )); then
  printf %s "$*" | matrix-copy
else
  exec matrix-copy
fi
