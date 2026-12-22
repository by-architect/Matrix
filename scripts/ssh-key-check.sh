#!/usr/bin/env bash
# ssh-key-check.sh — can every machine log in to every other one with its key alone?
#
# How it works:
#   1. Reads every machine from its vault note matrix-host-<name> (address, user, port).
#   2. From this machine, logs in to each one with the key only: password
#      and keyboard-interactive switched off, a fresh connection (no shared
#      one reused), and the main key ~/.ssh/id_rsa. Prints ok or why not.
#   3. A machine that does not answer on the port in its note is tried on
#      its old port too (22, or 8022 for the phone), so this answers both
#      before and after the move to the new port: "ok on old port 22" means
#      the key works and that machine has not been rebuilt yet.
#   4. --all: also from each NixOS machine that answered, to every other
#      machine, the same way (what `matrix`, ssh-link and backups need), as
#      far as it may reach (6. below).
#   5. --agent: also the agent tools' own key (the vault's matrix-ssh-agent item),
#      which may only start matrix-agent-host: it must answer that program's
#      JSON, and nothing else.
#   6. Access (matrix.machine.access in each host file): a machine logs in
#      only where it may reach. Where it may not (a test phone to one of your
#      machines), the login must be refused: one that works is a failure too.
#   7. Exits 1 if any login failed, or worked where it must not, so nothing
#      is switched to keys-only before this passes.
#
# Usage:  scripts/ssh-key-check.sh [--all] [--agent]
set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
key="${SSH_KEY_CHECK_KEY:-$HOME/.ssh/id_rsa}"
all=0
agent=0
for arg in "$@"; do
  case "$arg" in
    --all) all=1 ;;
    --agent) agent=1 ;;
    -h | --help) sed -n '2,25p' "$0"; exit 0 ;;
    *) echo "unknown argument: $arg (try --help)" >&2; exit 2 ;;
  esac
done

command -v jq >/dev/null || { echo "jq is needed" >&2; exit 2; }
[ -r "$key" ] || { echo "no key at $key" >&2; exit 2; }

# Every machine's data, from its vault note matrix-host-<name>: one <name>.json each in hosts_dir.
source "$repo/scripts/lib-host-data.sh"
hosts_dir="$(host_data_dir "$repo")" || exit 2
trap 'rm -rf "$hosts_dir"' EXIT

# The options every probe uses: the key and nothing else, no prompts, no
# shared connection, and no user ssh config that could change any of that.
ssh_opts=(-F /dev/null -o BatchMode=yes -o ConnectTimeout=8
  -o PreferredAuthentications=publickey -o PasswordAuthentication=no
  -o KbdInteractiveAuthentication=no -o IdentitiesOnly=yes
  -o ControlMaster=no -o ControlPath=none
  -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$HOME/.ssh/known_hosts")

# name<TAB>user<TAB>ip<TAB>port<TAB>system for every machine: system is "android" for a phone
# (matrix.machine.system in its host file), else "linux".
machines="$(nix-instantiate --eval --strict --json -E "import $repo/matrix/helpers/machines.nix { }" 2>/dev/null || echo '{}')"
mapfile -t hosts < <(for f in "$hosts_dir"/*.json; do
  jq -r --argjson m "$machines" '[.hostName, .user.name, .ssh.ip, ((.ssh.port // 22) | tostring),
    (if ($m[.hostName].system // "nixos") == "android" then "android" else "linux" end)] | @tsv' "$f"
done)

failures=0

# may_reach <from> <to>: whether machine <from> may reach machine <to> (6.
# above): <from>'s access is "all", or names <to>. A machine with no host file
# reaches none.
access_file="$(mktemp)"
trap 'rm -rf "$hosts_dir" "$access_file"' EXIT
nix-instantiate --eval --strict --json -E "builtins.mapAttrs (_: m: m.access) (import $repo/matrix/helpers/machines.nix { })" \
  > "$access_file" 2>/dev/null || echo '{}' > "$access_file"
may_reach() {
  jq -e --arg from "$1" --arg to "$2" '
    (.[$from] // "none") as $a
    | if $a == "all" then true elif $a == "none" then false else ($a | index($to)) != null end' "$access_file" > /dev/null
}

# probe <user> <ip> <port> -> prints "ok" or the reason, returns 0 on ok.
probe() {
  local out
  if out="$(ssh "${ssh_opts[@]}" -i "$key" -p "$3" "$1@$2" true 2>&1)"; then
    echo ok
    return 0
  fi
  out="$(tail -n 1 <<< "$out")"
  echo "${out:-failed}"
  return 1
}

old_port() {
  if [ "$1" = android ]; then echo 8022; else echo 22; fi
}

echo "From $(hostname), key $key:"
reachable=()
for line in "${hosts[@]}"; do
  IFS=$'\t' read -r name user ip port system <<< "$line"
  [ "$name" = "$(hostname)" ] && continue
  if ! may_reach "$(hostname)" "$name"; then
    if probe "$user" "$ip" "$port" > /dev/null; then
      printf '  %-16s FAILED: logs in, but %s may not reach it (matrix.machine.access)\n' "$name" "$(hostname)"
      failures=$((failures + 1))
    else
      printf '  %-16s ok: refused, as its access says\n' "$name"
    fi
    continue
  fi
  if result="$(probe "$user" "$ip" "$port")"; then
    printf '  %-16s ok (port %s)\n' "$name" "$port"
    [ "$system" = linux ] && reachable+=("$line")
    continue
  fi
  old="$(old_port "$system")"
  if [ "$old" != "$port" ] && probe "$user" "$ip" "$old" >/dev/null; then
    printf '  %-16s ok on old port %s (port %s: %s) — not moved to the new port yet\n' "$name" "$old" "$port" "$result"
    [ "$system" = linux ] && reachable+=("$name"$'\t'"$user"$'\t'"$ip"$'\t'"$old"$'\t'"$system")
    continue
  fi
  printf '  %-16s FAILED: %s\n' "$name" "$result"
  failures=$((failures + 1))
done

if [ "$all" = 1 ]; then
  for from in "${reachable[@]}"; do
    IFS=$'\t' read -r from_name from_user from_ip from_port _ <<< "$from"
    [ "$from_name" = "$(hostname)" ] && continue
    echo "From $from_name:"
    for line in "${hosts[@]}"; do
      IFS=$'\t' read -r name user ip port system <<< "$line"
      [ "$name" = "$from_name" ] && continue
      old="$(old_port "$system")"
      # The same probe, run there with that machine's own key.
      remote="for p in $port $old; do if ssh -F /dev/null -o BatchMode=yes -o ConnectTimeout=8 -o PreferredAuthentications=publickey -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no -o IdentitiesOnly=yes -o ControlMaster=no -o ControlPath=none -o StrictHostKeyChecking=accept-new -i ~/.ssh/id_rsa -p \$p $user@$ip true 2>/dev/null; then echo ok \$p; exit 0; fi; done; echo FAILED"
      result="$(ssh "${ssh_opts[@]}" -i "$key" -p "$from_port" "$from_user@$from_ip" "$remote" 2>&1 | tail -n 1)"
      if ! may_reach "$from_name" "$name"; then
        case "$result" in
          ok*) printf '  -> %-13s FAILED: logs in, but %s may not reach it (matrix.machine.access)\n' "$name" "$from_name"; failures=$((failures + 1)) ;;
          *) printf '  -> %-13s ok: refused, as its access says\n' "$name" ;;
        esac
        continue
      fi
      case "$result" in
        "ok $port") printf '  -> %-13s ok (port %s)\n' "$name" "$port" ;;
        ok*) printf '  -> %-13s ok on old port %s — not moved yet\n' "$name" "${result#ok }" ;;
        *) printf '  -> %-13s FAILED: %s\n' "$name" "$result"; failures=$((failures + 1)) ;;
      esac
    done
  done
fi

if [ "$agent" = 1 ]; then
  agent_key="$(mktemp)"
  trap 'rm -rf "$hosts_dir" "$access_file" "$agent_key"' EXIT
  # The agent's key: the vault's matrix-ssh-agent item, from the copy every build
  # fetches (nx-vault pull).
  vault_copy="${MATRIX_VAULT_FILE:-/run/matrix-vault/vault.json}"
  if ! vault_ssh_field agent key > "$agent_key" 2>/dev/null \
     || ! agent_host="$(vault_ssh_field agent host)"; then
    echo "Check matrix-ssh-agent in the vault's copy ($vault_copy; nx-vault pull fetches it)." >&2
    failures=$((failures + 1))
  else
    chmod 600 "$agent_key"
    # The agent's key is only let in from its own machine; from here the
    # answer is "not allowed", which is the right one. Run it there instead.
    echo "Agent key (ssh.agent, allowed only from $agent_host):"
    request="$(printf '%s' '{"what":"uptime"}' | base64 -w0)"
    for line in "${hosts[@]}"; do
      IFS=$'\t' read -r name user ip port system <<< "$line"
      if [ "$(hostname)" = "$agent_host" ]; then
        target_ip="$ip"; [ "$name" = "$agent_host" ] && target_ip=127.0.0.1
        out="$(ssh "${ssh_opts[@]}" -i "$agent_key" -p "$port" "$user@$target_ip" info "$request" 2>&1 | tail -n 1)"
      else
        out="(run this on $agent_host to test it: the key is refused anywhere else, as it should be)"
      fi
      case "$out" in
        '{"ok": true'* | '{"ok":true'*) printf '  %-16s ok: %s\n' "$name" "$(jq -r '.text' <<< "$out" | head -n 1)" ;;
        '('*) printf '  %-16s %s\n' "$name" "$out" ;;
        *) printf '  %-16s FAILED: %s\n' "$name" "$out"; failures=$((failures + 1)) ;;
      esac
    done
  fi
fi

echo
if [ "$failures" -eq 0 ]; then
  echo "Every login worked with the key alone."
else
  echo "$failures login(s) failed, or worked where access says no. Do not switch those machines to keys only yet."
  exit 1
fi
