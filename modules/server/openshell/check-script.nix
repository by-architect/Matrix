# Run after gateway setup. OpenShell supplies each sandbox's credentials.
# Read only the hashes from setup so successful checks survive a rebuild.
{ ... }:
''
  export HOME="$state_dir"
  export XDG_CONFIG_HOME="$state_dir/.config"
  unset OPENSHELL_GATEWAY

  check_agent() {
    local provider="$1" agent="$2"
    shift 2
    local profile_id profile_hash token_hash check_hash answer
    local check_mark="$state_dir/check-$provider.sha256" sandbox="check-$provider"
    profile_id="$(<"$state_dir/provider-$provider.type")"
    profile_hash="$(<"$state_dir/profile-$profile_id.sha256")"
    token_hash="$(<"$state_dir/provider-$provider.sha256")"
    check_hash="$(printf '%s\n' "$image_ref" "$profile_hash" "$token_hash" | sha256sum | cut -d ' ' -f 1)"
    [ "$(cat "$check_mark" 2>/dev/null || true)" != "$check_hash" ] || return 0

    # --no-keep can leave a sandbox behind when a check times out.
    openshell sandbox delete "$sandbox" -g "$gateway" </dev/null >/dev/null 2>&1 || true
    echo "Asking $agent a sum from a throwaway sandbox"
    if answer="$(timeout 600 openshell sandbox create --name "$sandbox" --no-keep --provider "$provider" -g "$gateway" \
        -- "$@" </dev/null 2>&1)" && grep -qw 7357 <<<"$answer"; then
      echo "$check_hash" >"$check_mark"
      echo "$agent answered from the sandbox through CLIProxyAPI."
    else
      # A subscription outage must not fail activation or skip the other agent.
      echo "<4>$agent check failed. Check its login in CLIProxyAPI. The next run will retry it." >&2
      tail -n 40 <<<"$answer" >&2
    fi
    openshell sandbox delete "$sandbox" -g "$gateway" </dev/null >/dev/null 2>&1 || true
  }

  question='What is 6123 + 1234? Answer with the number only.'
  check_agent claude "Claude Code" claude -p "$question"
  # Close stdin inside the sandbox so Codex does not wait for more input.
  # shellcheck disable=SC2016  # $1 is for that shell
  check_agent codex Codex sh -c 'exec codex exec --skip-git-repo-check "$1" </dev/null' sh "$question"
''
