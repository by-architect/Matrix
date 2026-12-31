#!/usr/bin/env bash
# lib-host-data.sh — every machine's data from the vault, one file per machine, for the scripts that read it.
# Loaded (source), not run.
#
# How it works:
#   1. A machine's data is its vault note host-<name>: description, user, fullName, ip, sshPort, public,
#      adbKey, adbPort, hostKeyPub, interface, ipv4, ipv6 (setup-vault-hosts.sh in the project's scripts made
#      them). matrix/helpers/host-data.nix reads them from the vault's copy
#      (${MATRIX_VAULT_FILE:-/run/matrix-vault/vault.json}, which nx-vault pull fetches), for every machine with
#      a machine configuration and a note.
#   2. host_data_dir <repo> [<parent>] writes each one as <folder>/<name>.json, and prints the folder:
#        { hostName, description, user: { name, description }, ssh: { ip, port, hostKeyPub? }, public?,
#          adb: { publicKey?, port? }?, network: { interface, ipv4, ipv6 }? }
#      The folder is a new temporary one (mktemp -d), or one made inside <parent> when that is given (a folder
#      the caller removes anyway, like pmc's $WORK). The caller removes it: its cleanup, or a trap.
#   3. With no copy of the vault, an older one, or no machine's note in it, it says why on stderr and returns 1,
#      writing nothing. It never prints a value.
#   It reads with nix-instantiate on a dummy store: no nix daemon, no flakes switched on, nothing built.
#
# Use it:      source "$REPO/scripts/lib-host-data.sh"
#              hosts_dir="$(host_data_dir "$REPO")" || exit 1
#              trap 'rm -rf "$hosts_dir"' EXIT
#              jq -r '.ssh.ip' "$hosts_dir/mjolnir.json"

# Query the flake inventory without evaluating a host or printing its settings.
matrix_host_names() {
  nix-instantiate --store dummy:// --eval --strict --raw \
    --argstr file "$1/matrix/helpers/machines.nix" --argstr kind "${2:-}" -E '
      { file, kind }:
      let
        machines = import (/. + file) { };
        names = builtins.filter (n: kind == "" || machines.${n}.system == kind)
          (builtins.attrNames machines);
      in builtins.concatStringsSep "" (map (n: n + "\n") names)'
}

# The cache contains the real name only. Stop before using an ambiguous or missing key.
vault_ssh_field() {
  jq -er --arg key "$1" --arg field "$2" '
    [.items["ssh-" + $key], .items["matrix-ssh-" + $key]] | map(select(. != null))
    | if length == 1 and (.[0]._duplicates == null) then .[0][$field] | strings | select(length > 0)
      else error("Expected one ssh-" + $key + " item") end
  ' "${MATRIX_VAULT_FILE:-/run/matrix-vault/vault.json}"
}

host_data_dir() {
  local repo="$1" parent="${2:-}" json names name dir
  if ! json="$(nix-instantiate --store dummy:// --eval --strict --json \
      --argstr file "$repo/matrix/helpers/host-data.nix" -E '{ file }: import (/. + file) { }')"; then
    echo "Could not read the machines' data (their vault notes host-<name>) with $repo/matrix/helpers/host-data.nix; the reason is above." >&2
    return 1
  fi
  if ! names="$(jq -r 'keys[]' <<< "$json")" || [ -z "$names" ]; then
    echo "The vault copy has no host-<name> note for a configured machine." >&2
    return 1
  fi
  if [ -n "$parent" ]; then dir="$(mktemp -d "$parent/hosts.XXXXXX")"; else dir="$(mktemp -d)"; fi || return 1
  while IFS= read -r name; do
    jq --arg name "$name" '.[$name]' <<< "$json" > "$dir/$name.json" || { rm -rf "$dir"; return 1; }
  done <<< "$names"
  printf '%s\n' "$dir"
}
