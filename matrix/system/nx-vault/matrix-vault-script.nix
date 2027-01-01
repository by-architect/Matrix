# The installed makers come from the host. The vault client resolves names and
# generation rules against the same items it updates.
{ ... }:
''
  if [ "$#" -eq 0 ]; then help_output; exit 0; fi
  case "$1" in
    key | item | create-key | clipboard)
      # Detailed subcommand help comes from the parser that accepts the options.
      if [ "$#" -eq 1 ] && [ "$1" != create-key ]; then set -- "$1" --help; fi
      if [ "$1" = create-key ] && help_wanted "$@"; then set -- create-key --help; fi
      ;;
    *)
      if help_wanted "$@"; then help_output; exit 0; fi
      ;;
  esac
  export MATRIX_VAULT_KEY_MAKERS="$KEY_MAKERS_JSON"
  exec "$NX_VAULT" "$@"
''
