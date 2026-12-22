#!/usr/bin/env bash
# logos-setup.sh — make the phone (Termux) keys-only and tailnet-only, and
# give the agent tools their way in.
#
# Now the phone's SSH is Seraph's (hosts/logos/default.nix): the same port,
# logging in user.name as Termux's own user, with the machines' rules.
# Steps 4 to 6 (Termux's sshd_config, its switch and its Termux:Boot script)
# are for a phone without it, and Termux's sshd must not run beside it. Steps
# 1 to 3 and 7 still install what the agent needs in Termux.
#
# How it works:
#   1. Reaches the phone on its new port (its vault note matrix-host-<phone>),
#      or on the old one (8022, or --port), and makes sure the main key logs
#      in; if it does not yet, asks for the Termux password once and adds it.
#   2. Installs jq and termux-api there (the agent's phone actions need them)
#      and copies matrix/system/agent-host/termux-agent.sh to
#      ~/.matrix-agent/matrix-agent-host.
#   3. Writes ~/.ssh/authorized_keys: the main key (ssh.main.authorized_keys)
#      and the agent's key, which may only start matrix-agent-host, and only
#      from the agent's machine (restrict,from=…,command=…).
#   4. Prepares a new sshd_config: the new port, listening on the phone's
#      Tailscale address only, keys only (no passwords, no
#      keyboard-interactive, no root), and only the machines (their vault
#      notes matrix-host-<name>) may log in.
#   5. Switches to it in a way that cannot lock you out: a script on the
#      phone swaps the config and restarts sshd, then waits 90 seconds for
#      this laptop to log in on the new port with the key. Only that login
#      keeps the new config; without it the old one comes back by itself.
#   6. Adds a Termux:Boot script (if Termux:Boot is installed) that starts
#      sshd once the Tailscale address exists.
#   7. Takes Tailscale and Termux out of Android's battery saving (needs
#      root): asleep (Doze), Android cuts a saved app's network, and the
#      phone drops off the tailnet for hours until its screen comes on.
#
# Usage:  scripts/logos-setup.sh [--port <current port>] [--host <name>]
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# The agent's key comes from the vault's copy, which every build fetches (nx-vault pull).
vault_copy="${MATRIX_VAULT_FILE:-/run/matrix-vault/vault.json}"
host="logos"
current_port=""
while [ $# -gt 0 ]; do
  case "$1" in
    --port) current_port="$2"; shift 2 ;;
    --host) host="$2"; shift 2 ;;
    -h | --help) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1 (try --help)" >&2; exit 2 ;;
  esac
done

command -v jq >/dev/null || { echo "jq is needed here" >&2; exit 1; }
# Every machine's data, from its vault note matrix-host-<name>: one <name>.json each in hosts_dir.
source "$repo/scripts/lib-host-data.sh"
hosts_dir="$(host_data_dir "$repo")" || exit 1
trap 'rm -rf "$hosts_dir"' EXIT
host_file="$hosts_dir/$host.json"
[ -f "$host_file" ] || { echo "no vault note matrix-host-$host for a machine in hosts/ (the vault's copy: $vault_copy)" >&2; exit 1; }

user="$(jq -r '.user.name' "$host_file")"
ip="$(jq -r '.ssh.ip' "$host_file")"
new_port="$(jq -r '.ssh.port' "$host_file")"
agent_pub="$(vault_ssh_field agent pub)"
agent_host="$(vault_ssh_field agent host)"
main_keys="$(vault_ssh_field main authorizedKeys)"
agent_ip="$(jq -r '.ssh.ip' "$hosts_dir/$agent_host.json" 2>/dev/null || true)"
[ -n "$agent_pub" ] && [ -n "$agent_ip" ] || { echo "Check matrix-ssh-agent (pub, host) in $vault_copy (nx-vault pull)" >&2; exit 1; }

# Every machine with a vault note may log in to the phone, by its tailnet
# address. Any user name: Termux has one user and takes whatever name is
# sent, so matching the name could only lock someone out.
allow_users="$(for f in "$hosts_dir"/*.json; do printf '*@%s ' "$(jq -r '.ssh.ip' "$f")"; done)"

key="$HOME/.ssh/id_rsa"
base_opts=(-F /dev/null -o ConnectTimeout=10 -o ControlMaster=no -o ControlPath=none
  -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$HOME/.ssh/known_hosts"
  -o IdentitiesOnly=yes -i "$key")
key_opts=("${base_opts[@]}" -o BatchMode=yes -o PreferredAuthentications=publickey
  -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no)

key_login() {  # <port>: does the key alone get in?
  ssh "${key_opts[@]}" -p "$1" "$user@$ip" true 2>/dev/null
}

phone() {  # run on the phone over the port that works now
  ssh "${key_opts[@]}" -p "$port" "$user@$ip" "$@"
}

# --- 1. find the phone, make sure the key gets in -----------------------------
if key_login "$new_port"; then
  port="$new_port"
  echo "The key already logs in on the new port $new_port."
else
  port="${current_port:-8022}"
  if ! key_login "$port"; then
    echo "The key does not log in on port $port yet; adding it (Termux password, once)."
    printf '%s\n' "$main_keys" | ssh "${base_opts[@]}" -p "$port" "$user@$ip" \
      'umask 077; mkdir -p ~/.ssh; cat >> ~/.ssh/authorized_keys'
    key_login "$port" || { echo "Still no key login on port $port; stopping." >&2; exit 1; }
  fi
  echo "The key logs in on port $port."
fi

# --- 2. tools and the agent program -------------------------------------------
echo "Installing jq and termux-api on the phone if missing…"
# shellcheck disable=SC2016 # expanded on the phone, not here
phone 'for p in jq termux-api; do command -v "$([ "$p" = termux-api ] && echo termux-battery-status || echo "$p")" >/dev/null 2>&1 || pkg install -y "$p" >/dev/null 2>&1 || echo "could not install $p"; done'
phone 'mkdir -p ~/.matrix-agent && chmod 700 ~/.matrix-agent'
phone 'cat > ~/.matrix-agent/matrix-agent-host && chmod 700 ~/.matrix-agent/matrix-agent-host' \
  < "$repo/matrix/system/agent-host/termux-agent.sh"
# shellcheck disable=SC2016 # the phone's own $HOME
agent_bin="$(phone 'printf %s "$HOME/.matrix-agent/matrix-agent-host"')"

# --- 3. authorized_keys ---------------------------------------------------------
echo "Adding to authorized_keys: the main key, and the agent's key (matrix-agent-host only, from $agent_host)…"
# Merged into what is there, not written over it: a key some other device
# logs in with stays. Only an older matrix-agent line is replaced.
# shellcheck disable=SC2016 # $0 is awk's, on the phone
{
  printf '%s\n' "$main_keys"
  printf 'restrict,from="%s",command="%s" %s\n' "$agent_ip" "$agent_bin" "$agent_pub"
} | phone 'umask 077; mkdir -p ~/.ssh; touch ~/.ssh/authorized_keys
  { grep -v "matrix-agent@" ~/.ssh/authorized_keys; cat; } | awk "NF && !seen[\$0]++" > ~/.ssh/authorized_keys.new &&
  mv ~/.ssh/authorized_keys.new ~/.ssh/authorized_keys'
key_login "$port" || { echo "The key stopped working after writing authorized_keys; check ~/.ssh on the phone." >&2; exit 1; }

# --- 4. the new sshd_config -----------------------------------------------------
echo "Preparing sshd_config: port $new_port on $ip only, keys only…"
phone "cfg=\"\$PREFIX/etc/ssh/sshd_config\"
  {
    echo '# matrix (scripts/logos-setup.sh): keys only, tailnet only.'
    echo 'Port $new_port'
    echo 'ListenAddress $ip'
    echo 'PasswordAuthentication no'
    echo 'KbdInteractiveAuthentication no'
    echo 'PubkeyAuthentication yes'
    echo 'PermitRootLogin no'
    echo 'AllowUsers $allow_users'
    echo '# Termux defaults, minus every line set above:'
    grep -v -i -E '^[[:space:]]*(Port|ListenAddress|PasswordAuthentication|KbdInteractiveAuthentication|ChallengeResponseAuthentication|PubkeyAuthentication|PermitRootLogin|AllowUsers)[[:space:]]' \"\$cfg\" | grep -v '^# matrix'
  } > ~/.matrix-agent/sshd_config.new
  sshd -t -f ~/.matrix-agent/sshd_config.new"

# --- 5. switch, with an automatic way back ---------------------------------------
echo "Switching sshd over; the phone puts the old config back unless this laptop logs in within 90s…"
phone 'cat > ~/.matrix-agent/apply-sshd.sh' <<'APPLY'
#!/data/data/com.termux/files/usr/bin/sh
cfg="$PREFIX/etc/ssh/sshd_config"
dir="$HOME/.matrix-agent"
restart() {
  # Only the listening sshd (its pid file): the sessions it already started,
  # this one included, keep running.
  [ -f "$PREFIX/var/run/sshd.pid" ] && kill "$(cat "$PREFIX/var/run/sshd.pid")" 2>/dev/null
  sleep 1
  sshd
}
rm -f "$dir/confirmed"
cp "$cfg" "$dir/sshd_config.backup"
cp "$dir/sshd_config.new" "$cfg"
restart
i=0
while [ "$i" -lt 90 ]; do
  [ -f "$dir/confirmed" ] && echo "kept the new config" && exit 0
  sleep 1
  i=$((i + 1))
done
cp "$dir/sshd_config.backup" "$cfg"
restart
echo "not confirmed in 90s: the old config is back"
APPLY
phone 'nohup sh ~/.matrix-agent/apply-sshd.sh > ~/.matrix-agent/apply-sshd.log 2>&1 &'

confirmed=0
for _ in $(seq 1 20); do
  sleep 3
  if ssh "${key_opts[@]}" -p "$new_port" "$user@$ip" 'touch ~/.matrix-agent/confirmed' 2>/dev/null; then
    confirmed=1
    break
  fi
done
if [ "$confirmed" != 1 ]; then
  echo "Could not log in on the new port $new_port within a minute. The phone restores its old" >&2
  echo "sshd config by itself in up to 90 seconds; see ~/.matrix-agent/apply-sshd.log there." >&2
  exit 1
fi
port="$new_port"
echo "Key login on port $new_port works; the new config stays."

# What the phone now offers to a login without a key: it must be publickey
# alone. (Trying a password here would prove nothing: no one types it.)
offered="$(ssh "${base_opts[@]}" -v -o BatchMode=yes -o PubkeyAuthentication=no \
  -o PreferredAuthentications=password,keyboard-interactive -p "$new_port" "$user@$ip" true 2>&1 \
  | grep -i 'authentications that can continue' | tail -n 1 || true)"
case "$offered" in
  *password* | *keyboard-interactive*)
    echo "WARNING: the phone still offers passwords ($offered); check its sshd_config." >&2 ;;
  *publickey*) echo "Password logins are refused (the phone offers publickey only)." ;;
  *) echo "Could not see which logins the phone offers: ${offered:-no answer}" >&2 ;;
esac

# --- 6. start sshd at boot, once the tailnet address exists -----------------------
if phone '[ -d ~/.termux/boot ]'; then
  phone 'cat > ~/.termux/boot/matrix-sshd && chmod 700 ~/.termux/boot/matrix-sshd' <<'BOOT'
#!/data/data/com.termux/files/usr/bin/sh
# matrix (scripts/logos-setup.sh): sshd listens on the Tailscale address only,
# which appears some time after boot; until then it cannot start. Try again
# every 10 seconds until it runs.
termux-wake-lock
until pgrep -x sshd >/dev/null 2>&1; do
  sshd 2>/dev/null
  sleep 10
done
BOOT
  echo "Termux:Boot starts sshd once Tailscale is up."
else
  echo "Termux:Boot is not installed: after a phone restart, open Termux and run sshd once Tailscale is connected."
fi

# --- 7. no battery saving for Tailscale and Termux ------------------------------
# The exemption list is kept across restarts. Undo one with
#   su -c 'dumpsys deviceidle whitelist -<package>'
echo "Taking Tailscale and Termux out of battery saving…"
# shellcheck disable=SC2016 # expanded on the phone, not here
if phone 'su -c true' >/dev/null 2>&1; then
  phone 'for p in com.tailscale.ipn com.termux com.termux.boot com.termux.api; do
    su -c "pm path $p" >/dev/null 2>&1 || continue
    su -c "dumpsys deviceidle whitelist +$p" >/dev/null 2>&1 || echo "could not exempt $p"
    su -c "cmd appops set $p RUN_ANY_IN_BACKGROUND allow" >/dev/null 2>&1 || true
  done'
  echo "Tailscale and Termux may now run and use the network while the phone sleeps."
else
  echo "No root on the phone: in Android's settings, set Tailscale and Termux to" >&2
  echo "\"Unrestricted\" battery use, or the phone drops off the tailnet while it sleeps." >&2
fi

echo
echo "Done. The phone now takes SSH only on $ip:$new_port, with keys."
