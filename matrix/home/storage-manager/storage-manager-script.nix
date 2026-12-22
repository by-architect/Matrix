# storage-manager-script — the top of `sm`: sends `sm music …` on to
# music-script.nix and prints help for anything else.
# Commands are `sm <domain> <command>`, so domains besides music can be added
# later. Returns the script text; default.nix builds it into `sm`.
{ ... }:

''

  # -h answers at any depth, with the screen of the deepest command named:
  # `sm music health check-songs -h` explains check-songs. A quoted search
  # that merely contains "-h" is one argument, not this.
  if help_wanted "$@"; then help_output "$@"; exit 0; fi

  case "''${1:-}" in
    music)
      shift
      music_dispatch "$@"
      ;;
    help) shift; help_output "$@" ;;
    --json) help_output --json ;;
    # Given nothing, say what there is rather than failing.
    "") help_output ;;
    *)
      fail "unknown domain: $1"
      echo >&2
      help_output >&2
      exit 1
      ;;
  esac
''
