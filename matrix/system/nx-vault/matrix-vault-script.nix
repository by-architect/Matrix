# matrix-vault-script — the shell script behind `matrix vault` (and matrix-vault).
#
# Every nx-vault command (pull, setup, status, list, organize, renew, set, login, put, import-settings, check-password) is
# passed on to nx-vault, the program the builds run. create-key makes a new key and puts it into
# the vault by itself: a key maker (programs.nx-vault.keyMakers) does what making it takes (a
# sign-in, a pairing, reading a sensor) and prints the vault request; this stores it with
# `nx-vault put`, asking nothing. A vault item whose generate field says how to make a value
# (hex:64, …) gets a new one too.
#
# default.nix sets these first: NX_VAULT (the program), KEY_MAKERS_JSON ({name: {description,
# program}}), VAULT_COPY (the vault's copy, /run/matrix-vault/vault.json unless MATRIX_VAULT_FILE).
# Inside this Nix string, '' is written ''' and ${ is written ''${.
{ ... }:

''
  # The vault the builds read, and new keys made and put into it by themselves.
  #
  #   matrix vault create-key [name]
  #   matrix vault pull | setup | status | list | organize | renew | set | login | put | import-settings | check-password

  if help_wanted "$@"; then help_output; exit 0; fi

  # With a name, find its generator under either spelling while machines switch over.
  vault_names='${builtins.toJSON (import ./vault-script.nix { namesOnly = true; })}'
  renewable() {
    [ -s "$VAULT_COPY" ] || "$NX_VAULT" pull >&2 || true
    jq -r --arg name "''${1:-}" --argjson names "$vault_names" '
      def canonical: . as $key | $names[$key] // $key;
      (.expiries // [])[] | select((.generate // "") != "")
      | if $name == "" then "\(.name)\t\(.generate)"
        elif (.name | canonical) == ($name | canonical) then .generate else empty end
    ' "$VAULT_COPY" 2>/dev/null || true
  }

  list_keys() {
    echo "Keys this machine makes (matrix vault create-key <name>):"
    jq -r 'to_entries[] | "  \(.key)\t\(.value.description)"' "$KEY_MAKERS_JSON" | column -t -s "$(printf '\t')"
    local items
    # Not the ones a command above makes, nor those made by hand at a web page.
    items="$(renewable | awk -F '\t' '$2 !~ /^(matrix vault create-key|https?:\/\/)/' || true)"
    if [ -n "$items" ]; then
      echo
      echo "Vault items that get a new value as their generate field says (matrix vault create-key <item>):"
      printf '%s\n' "$items" | sed 's/^/  /' | column -t -s "$(printf '\t')"
    fi
  }

  # create_key <name> [arguments…]: the maker's request, stored. A maker talks to the person on the
  # terminal; only its request comes on stdout, kept in a file of this user's alone and removed.
  create_key() {
    local name="$1" maker count
    shift
    maker="$(jq -r --arg name "$name" '.[$name].program // empty' "$KEY_MAKERS_JSON")"
    if [ -z "$maker" ]; then
      # A vault item: its generate field says how. One made by a command names that command.
      local generate
      generate="$(renewable "$name")"
      if [[ "$generate" == *$'\n'* ]]; then
        echo "Multiple generators match $name. Check the item names in Vaultwarden." >&2
        return 1
      fi
      case "$generate" in
        "matrix vault create-key "*)
          create_key "''${generate#matrix vault create-key }" "$@"
          return
          ;;
        "")
          echo "No key here is called $name. These are:" >&2
          list_keys >&2
          return 1
          ;;
        http://* | https://*)
          echo "$name is made by hand, at $generate; then: matrix vault set $name key" >&2
          return 1
          ;;
        *)
          NX_VAULT_YES=1 "$NX_VAULT" renew "$name"
          return
          ;;
      esac
    fi

    # Global, not local: the EXIT trap runs after this function has returned.
    request="$(mktemp -p "''${XDG_RUNTIME_DIR:-/tmp}" matrix-vault-key.XXXXXX)"
    trap 'rm -f "''${request:-}"' EXIT
    if ! "$maker" "$@" >"$request"; then
      echo "No key was made; the vault is as it was." >&2
      return 1
    fi
    if ! jq -e '.items | type == "array"' "$request" >/dev/null 2>&1; then
      echo "The $name maker gave no key; the vault is as it was." >&2
      return 1
    fi
    count="$(jq '.items | length' "$request")"
    if [ "$count" -gt 0 ]; then
      "$NX_VAULT" put <"$request"
    fi
    rm -f "$request"
  }

  case "''${1:-}" in
    create-key)
      shift
      if [ $# -eq 0 ]; then
        list_keys
      else
        create_key "$@"
      fi
      ;;
    "")
      help_output
      ;;
    *)
      exec "$NX_VAULT" "$@"
      ;;
  esac
''
