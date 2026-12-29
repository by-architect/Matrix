# setup-script — the shell script behind matrix-server-openshell-setup.
#
# Readies the gateway after each start: gives root's and the main user's
# `openshell` its client certificate, imports the profiles for Claude Code
# and Codex through CLIProxyAPI, gives their providers CLIProxyAPI's key,
# and checks the whole chain once after every change. It changes only what
# differs, so a restart leaves the running sandboxes alone.
#
# default.nix puts the values it uses before it: gateway, endpoint, tls_dir,
# state_dir, image_ref, user_name, user_group, user_home, self_check, and
# providers, one "<provider> <profile id> <profile file> <key variable> [vault item]"
# each. Agent keys come from the unit and project tool keys from the vault.
# Inside this Nix string, '' is written ''' and ${ is written ''${.
{ ... }:

''
  # root's own openshell settings, next to the gateway's state. The
  # gateway itself is registered in /etc/openshell (modules/system/apps/openshell).
  export HOME="$state_dir"
  export XDG_CONFIG_HOME="$state_dir/.config"
  unset OPENSHELL_GATEWAY
  install -d -m 700 "$state_dir"

  # put_certificate <folder> <owner> <group>: the gateway's client
  # certificate, where an openshell finds it for this gateway. Copied every
  # time: new names in the gateway's certificate make it a new set, and the
  # old copies stop working. Other machines copy the user's one
  # (matrix-openshell-certificate).
  put_certificate() {
    install -m 600 -o "$2" -g "$3" "$tls_dir/ca.crt" "$1/ca.crt"
    install -m 600 -o "$2" -g "$3" "$tls_dir/client/tls.crt" "$1/tls.crt"
    install -m 600 -o "$2" -g "$3" "$tls_dir/client/tls.key" "$1/tls.key"
  }

  if [ "''${1:-}" != project-credentials ]; then
    install -d -m 700 "$XDG_CONFIG_HOME/openshell/gateways/$gateway/mtls"
    put_certificate "$XDG_CONFIG_HOME/openshell/gateways/$gateway/mtls" root root

    user_certificate="$user_home/.config/openshell/gateways/$gateway/mtls"
    runuser -u "$user_name" -- mkdir -p "$user_certificate"
    chmod 700 "$user_certificate"
    put_certificate "$user_certificate" "$user_name" "$user_group"

    # A registration of this gateway in someone's own openshell folder wins
    # over /etc/openshell's. The first version of this module wrote one there,
    # with its old port, so a copy that differs is removed and /etc's applies.
    for config_dir in "$XDG_CONFIG_HOME" "$user_home/.config"; do
      own="$config_dir/openshell/gateways/$gateway/metadata.json"
      if [ -e "$own" ] && ! cmp -s "$own" "/etc/openshell/gateways/$gateway/metadata.json"; then
        echo "Removing the outdated registration $own"
        rm -f "$own"
      fi
    done
  fi

  # The container is up long before the gateway answers.
  ready=0
  for _ in $(seq 1 60); do
    if openshell status -g "$gateway" -o json 2>/dev/null \
      | jq -e '.status == "connected" and .authentication.status == "authenticated"' >/dev/null; then
      ready=1
      break
    fi
    sleep 2
  done
  if [ "$ready" != 1 ]; then
    echo "The gateway did not answer at $endpoint within 2 minutes:" >&2
    openshell status -g "$gateway" >&2 || true
    exit 1
  fi

  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT

  # The gateway can still have a working provider before the first vault
  # pull after a reboot. Apply policy changes independently of key rotation.
  setup_profile() {
    local profile_id="$1" profile_file="$2"
    local profile_mark="$state_dir/profile-$profile_id.sha256"
    local current version

    profile_hash="$(sha256sum "$profile_file" | cut -d ' ' -f 1)"
    if current="$(openshell profile export "$profile_id" -o json -g "$gateway" 2>/dev/null)"; then
      if [ "$(cat "$profile_mark" 2>/dev/null || true)" != "$profile_hash" ]; then
        version="$(jq -r '.resource_version // 0' <<<"$current")"
        jq --argjson version "$version" '. + {resource_version: $version}' "$profile_file" \
          >"$work/$profile_id.json"
        openshell profile update "$profile_id" -f "$work/$profile_id.json" -g "$gateway"
      fi
    else
      openshell profile import -f "$profile_file" -g "$gateway"
    fi
    echo "$profile_hash" >"$profile_mark"
  }

  # A new key gives running sandboxes a new stand-in. Only update the key
  # when it changes, and pass it through the environment, never arguments.
  # A provider of another type must be replaced: its type cannot change.
  setup_provider() {
    local provider="$1" profile_id="$2" key_variable="$3"
    local token_mark="$state_dir/provider-$provider.sha256"
    local type_mark="$state_dir/provider-$provider.type"

    token_hash="$(printf '%s' "''${!key_variable:?}" | sha256sum | cut -d ' ' -f 1)"
    if openshell provider get "$provider" -g "$gateway" >/dev/null 2>&1 \
      && [ "$(cat "$type_mark" 2>/dev/null || true)" != "$profile_id" ]; then
      echo "Replacing the provider $provider with one of type $profile_id"
      openshell provider delete "$provider" -g "$gateway"
    fi
    if openshell provider get "$provider" -g "$gateway" >/dev/null 2>&1; then
      if [ "$(cat "$token_mark" 2>/dev/null || true)" != "$token_hash" ]; then
        openshell provider update "$provider" --credential "$key_variable" -g "$gateway"
      fi
    else
      openshell provider create --name "$provider" --type "$profile_id" \
        --credential "$key_variable" -g "$gateway"
    fi
    echo "$profile_id" >"$type_mark"
    echo "$token_hash" >"$token_mark"
  }

  # check_agent <provider> <agent's name> <command…>
  #
  # The whole chain, once after every change of the image, the provider's
  # profile or its key: a throwaway sandbox with only that provider runs the
  # command, which asks a sum through CLIProxyAPI. A wrong or missing answer
  # fails this unit, which the switch reports.
  check_agent() {
    local provider="$1" agent="$2"
    shift 2
    local check_hash check_mark answer
    check_hash="$(printf '%s\n' "$image_ref" "$profile_hash" "$token_hash" | sha256sum | cut -d ' ' -f 1)"
    check_mark="$state_dir/check-$provider.sha256"
    [ "$(cat "$check_mark" 2>/dev/null || true)" != "$check_hash" ] || return 0

    # A fixed name, removed before and after: a check cut off by its time limit leaves its
    # sandbox behind (--no-keep only works when the check ends by itself).
    local sandbox="check-$provider" result=0
    openshell sandbox delete "$sandbox" -g "$gateway" </dev/null >/dev/null 2>&1 || true

    echo "Asking $agent a sum from a throwaway sandbox"
    if answer="$(timeout 600 openshell sandbox create --name "$sandbox" --no-keep --provider "$provider" -g "$gateway" \
        -- "$@" </dev/null 2>&1)" \
      && grep -q 7357 <<<"$answer"; then
      echo "$check_hash" >"$check_mark"
      echo "$agent answered from the sandbox through CLIProxyAPI."
    else
      echo "$agent gave no right answer from the sandbox:" >&2
      tail -n 40 <<<"$answer" >&2
      result=1
    fi
    openshell sandbox delete "$sandbox" -g "$gateway" </dev/null >/dev/null 2>&1 || true
    return "$result"
  }

  question='What is 6123 + 1234? Answer with the number only.'
  failed=0
  for spec in "''${providers[@]}"; do
    read -r provider profile_id profile_file key_variable item <<<"$spec"
    if [ -z "$item" ] && [ "''${1:-}" = project-credentials ]; then continue; fi
    setup_profile "$profile_id" "$profile_file"
    if [ -n "$item" ]; then
      # Read as the vault owner. Keep these credentials out of store paths,
      # arguments, image layers, unit definitions and the project checkout.
      # After a reboot the gateway retains the last provisioned credentials
      # even before the first nx-vault pull.
      # shellcheck disable=SC2016 # $item is a jq variable.
      if value="$(runuser -u "$user_name" -- jq -er --arg item "$item" \
          '((.items["config-accounts"] // .items["matrix-system-accounts"]).settings // "{}"
              | fromjson | .gitItem // "github.com") as $git
           | (.items[$item] // .items[{"key-github": $git, "key-gitlab": "gitlab.com"}[$item] // $item]).key | strings | select(length > 0)' /run/matrix-vault/vault.json 2>/dev/null)"; then
        export "$key_variable=$value"
        unset value
        setup_provider "$provider" "$profile_id" "$key_variable"
        unset "$key_variable"
      elif ! openshell provider get "$provider" -g "$gateway" >/dev/null 2>&1; then
        echo "Missing project provider $provider. Refresh the Matrix vault on this machine." >&2
      fi
      continue
    fi
    setup_provider "$provider" "$profile_id" "$key_variable"
    [ "$self_check" = 1 ] || continue
    case "$provider" in
      claude) check_agent "$provider" "Claude Code" claude -p "$question" || failed=1 ;;
      # `codex exec` reads more of the prompt from its input until that closes, and openshell
      # never closes it: the sandbox's own shell hands it a closed one.
      codex)
        # shellcheck disable=SC2016  # $1 is for that shell
        check_agent "$provider" "Codex" sh -c 'exec codex exec --skip-git-repo-check "$1" </dev/null' sh "$question" || failed=1
        ;;
    esac
  done
  [ "''${1:-}" != project-credentials ] || exit 0
  # The check before this one had a single mark for Claude; it is replaced by check-claude.sha256.
  rm -f "$state_dir/check.sha256"
  [ "$failed" = 0 ] || exit 1

  if [ -z "''${CLIPROXYAPI_API_KEY:-}" ]; then
    echo "OpenShell is ready without model providers."
    exit 0
  fi
  echo "OpenShell is ready: openshell sandbox create --provider claude -- claude"
  echo "                    openshell sandbox create --provider codex -- codex"
''
