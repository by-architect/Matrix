#!/usr/bin/env bash
# install.sh — set this repo up on a NixOS machine, and keep it up to date.
#
# What it is
#   The first-install script for this flake. It takes a freshly installed
#   NixOS machine and turns it into one of the hosts in hosts/. By hand that
#   is easy to get wrong the first time: git is not installed yet, the
#   machine's data and secrets come from the vault, which wants its address
#   and your login once, flakes are not switched on, and the rebuild needs
#   two flags nobody remembers. This does it in order.
#   On a machine that is already set up, `install.sh --update` is the
#   everyday "pull and rebuild" in one command.
#
# Start it on a fresh machine
#   A new NixOS has no git, so borrow it for the clone, then run the script:
#
#     nix-shell -p git --run 'git clone --branch main https://github.com/by-architect/Matrix ~/Matrix' && ~/Matrix/scripts/install.sh <host>
#
#   A standalone copy uses the same address for fresh clones and updates
#   in ~/Matrix. Set MATRIX_REPO_URL to override it. Other checkouts use
#   their configured upstream for updates.
#
#   Leave out <host> to choose from a menu. Tools it needs and cannot find
#   (git, jq, ...) are fetched on the spot: it restarts itself in nix-shell.
#
# Modes
#   install.sh [host]           install, then switch to the new system now
#   install.sh --boot [host]    install; the new system starts at the next reboot
#   install.sh --dry [host]     install, but only a dry build: shows what would be built
#   install.sh --check [host]   every step except sudo and the rebuild; prints those instead
#   install.sh --update [host]  on a machine already set up: pull the repo, fetch the vault, rebuild
#   install.sh --help           every option
#
# The steps. Each one looks first and only acts when something is missing,
# so after a failure you fix the cause and run the same command again.
#   1. Preflight    NixOS? not root? online? enough disk? tools?
#   2. Repository   this checkout, or a fresh clone (default ~/Matrix)
#   3. Host         the name you gave, or a menu of hosts/*/default.nix
#   4. Vault        the Bitwarden vault's items, fetched for the build; the first
#                   time it asks for the vault's address, email and master password
#   5. Host data    the machine's vault note matrix-host-<host> (its user, address
#                   and keys), what it may reach (matrix.machine.access in its host
#                   file), and its host files added to git
#   6. Hardware     /etc/nixos/hardware-configuration.nix
#   7. Rebuild      the command the nx-rebuild-* aliases run
#   8. Next steps
set -euo pipefail

REPO_URL="${MATRIX_REPO_URL:-https://github.com/by-architect/Matrix}"
DEFAULT_REPO="$HOME/Matrix"
NIXOS_MARKER=/etc/NIXOS
# Every host imports this by absolute path, which is also why the rebuild
# needs --impure.
HW_FILE=/etc/nixos/hardware-configuration.nix

# Commands the steps call that a bare NixOS may not have (git and jq, in
# practice), and what nix-shell brings in when any one of them is missing.
# ssh is git's, for a checkout whose remote is an SSH one (--update). Python
# with cryptography and argon2 is the vault's (step 4).
NEEDED_COMMANDS=(git ssh jq curl python3)
NIX_SHELL_PACKAGES=(git openssh jq curl coreutils gnugrep gnused gawk
  "python3.withPackages (ps: [ ps.cryptography ps.argon2-cffi ])")

SELF="$(realpath -- "${BASH_SOURCE[0]:-}" 2>/dev/null || true)"

MODE=install      # install | update
ACTION=switch     # what nixos-rebuild does: switch | boot | dry-build
case "${MATRIX_INSTALL_NO_SUDO:-0}" in
  1 | true | yes) NO_SUDO=1 ;;  # same as --check
  *) NO_SUDO=0 ;;
esac
HOST=""
REPO=""
HOST_DATA=""      # every machine's data from the vault, one <name>.json each (step 5)
ORIG_ARGS=()
REPLY_VALUE=""
CLEANUP=()
STEP_NO=0
STEP_TOTAL=8

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  BOLD=$'\e[1m' GREEN=$'\e[32m' YELLOW=$'\e[33m' RED=$'\e[31m' RESET=$'\e[0m'
else
  BOLD="" GREEN="" YELLOW="" RED="" RESET=""
fi

# ------------------------------------------------------------------ output

step() {
  STEP_NO=$((STEP_NO + 1))
  printf '\n%s== Step %d/%d: %s ==%s\n' "$BOLD" "$STEP_NO" "$STEP_TOTAL" "$1" "$RESET"
}
ok() { printf '  %sok:%s %s\n' "$GREEN" "$RESET" "$*"; }
say() { printf '  %s\n' "$*"; }
warn() { printf '  %swarning:%s %s\n' "$YELLOW" "$RESET" "$*"; }

# die <what went wrong> [what to do about it, one line each...]
die() {
  printf '  %sFAIL:%s %s\n' "$RED" "$RESET" "$1" >&2
  shift
  local line
  for line in "$@"; do printf '        %s\n' "$line" >&2; done
  exit 1
}

die_usage() {
  printf 'install.sh: %s\nTry: install.sh --help\n' "$1" >&2
  exit 2
}

# A command the way you would type it: plain words bare, the rest quoted.
show_cmd() {
  local out="" word
  for word in "$@"; do
    case "$word" in
      "" | *[!A-Za-z0-9_./=:@%+,-]*) out+=" '${word//\'/\'\\\'\'}'" ;;
      *) out+=" $word" ;;
    esac
  done
  printf '%s\n' "${out# }"
}

# ask <prompt> <default>: the answer lands in REPLY_VALUE. Running out of
# input (no terminal, or a pipe that ended) takes the default.
ask() {
  local answer=""
  printf '  %s ' "$1"
  IFS= read -r answer || printf '\n'
  REPLY_VALUE="${answer:-$2}"
}

# ask_yes <question> <y|n>: the second argument is what Enter means.
ask_yes() {
  local hint="[y/N]"
  [ "$2" = y ] && hint="[Y/n]"
  ask "$1 $hint" "$2"
  case "${REPLY_VALUE,,}" in
    y | yes) return 0 ;;
    *) return 1 ;;
  esac
}

# Anything that needs root goes through here, so --check can print it
# instead of running it.
run_root() {
  if [ "$NO_SUDO" = 1 ]; then
    say "check mode, not running: $(show_cmd sudo "$@")"
    return 0
  fi
  say "running: $(show_cmd sudo "$@")"
  sudo "$@"
}

cleanup() {
  local path
  for path in "${CLEANUP[@]}"; do rm -rf -- "$path"; done
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: install.sh [options] [host]

Set this repo up on a NixOS machine and rebuild it as <host>, or update a
machine that is already set up. Leave out <host> to pick it from a menu.

Modes:
  (none)            install, then switch to the new system now
  --boot            install; the new system starts at the next reboot
                    (gentler on a desktop: the screen does not reset mid-way)
  --dry             install, but only a dry build: shows what would be built
                    and downloaded, and changes nothing
  --check           every step except the ones that need sudo, and no
                    rebuild: prints those commands instead
                    (the same as MATRIX_INSTALL_NO_SUDO=1)
  --update          for a machine already set up: pull the repo and fetch the
                    vault, then rebuild (works with --boot, --dry and --check too)

Options:
  --repo <dir>      the checkout to use, or where to clone it (default: the
                    checkout this script is in, otherwise ~/Matrix)
  -h, --help        show this help

The rebuild is the one the nx-rebuild-* aliases run:
  sudo nixos-rebuild switch --flake '<repo>#<host>' --impure
plus --option extra-experimental-features 'nix-command flakes', so it also
works before flakes are switched on.

Environment:
  MATRIX_REPO_URL   override https://github.com/by-architect/Matrix for fresh
                    clones and updates in ~/Matrix
EOF
}

parse_args() {
  local picked=""
  while [ $# -gt 0 ]; do
    case "$1" in
      -h | --help) usage; exit 0 ;;
      --boot | --dry | --dry-build)
        [ -z "$picked" ] || [ "$picked" = "$1" ] || die_usage "choose one of --boot and --dry"
        picked="$1"
        if [ "$1" = --boot ]; then ACTION=boot; else ACTION=dry-build; fi
        ;;
      --check) NO_SUDO=1 ;;
      --update) MODE=update ;;
      --secrets | --secrets=*)
        die_usage "--secrets is gone: each machine's data is its vault note matrix-host-<name>, which step 4 fetches"
        ;;
      --repo)
        [ $# -ge 2 ] || die_usage "--repo needs a folder"
        REPO="$2"
        shift
        ;;
      --repo=*) REPO="${1#*=}" ;;
      -*) die_usage "unknown option: $1" ;;
      *)
        [ -z "$HOST" ] || die_usage "give one host, not two ($HOST and $1)"
        HOST="$1"
        ;;
    esac
    shift
  done
}

banner() {
  local what=""
  case "$MODE:$ACTION" in
    install:switch) what="install, then switch to the new system" ;;
    install:boot) what="install; the new system starts at the next reboot" ;;
    install:dry-build) what="install checks, then a dry build that changes nothing" ;;
    update:switch) what="update: pull the repo and fetch the vault, then switch" ;;
    update:boot) what="update: pull the repo and fetch the vault; the new system starts at the next reboot" ;;
    update:dry-build) what="update: pull the repo and fetch the vault, then a dry build" ;;
  esac
  printf '%sMatrix installer%s: %s\n' "$BOLD" "$RESET" "$what"
  if [ "$NO_SUDO" = 1 ]; then
    printf 'Check mode: nothing that needs sudo runs, and there is no rebuild.\n'
  fi
}

# --------------------------------------------------------- step 1: preflight

reachable() { curl -fsS --max-time 10 -o /dev/null "$1" 2>/dev/null; }

check_network() {
  if ! command -v curl >/dev/null 2>&1; then
    warn "curl is missing, so the network was not checked"
    return 0
  fi
  if reachable https://github.com; then
    ok "github.com is reachable"
  elif [ "$NO_SUDO" = 1 ]; then
    warn "cannot reach github.com (check mode carries on anyway)"
  else
    die "Cannot reach github.com." "Connect this machine to the internet, then run this again."
  fi
  if reachable https://cache.nixos.org/nix-cache-info; then
    ok "cache.nixos.org is reachable"
  else
    warn "cannot reach cache.nixos.org: the rebuild would have to compile everything, which is very slow"
  fi
}

check_disk() {
  local free_kb
  free_kb="$(df -Pk /nix 2>/dev/null | awk 'NR == 2 { print $4 }')" || true
  [ -n "$free_kb" ] || return 0
  if [ "$free_kb" -lt $((15 * 1024 * 1024)) ]; then
    warn "only $((free_kb / 1024 / 1024)) GB free for /nix; a first build can need 15 GB or more"
  else
    ok "$((free_kb / 1024 / 1024)) GB free for /nix"
  fi
}

# Missing tools are not installed: the script starts again inside a
# nix-shell that has them, and they are gone when it ends.
ensure_tools() {
  local missing=() cmd nix_args
  for cmd in "${NEEDED_COMMANDS[@]}"; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  if command -v python3 >/dev/null 2>&1 && ! python3 -c 'import cryptography, argon2' >/dev/null 2>&1; then
    missing+=("python3's cryptography and argon2")
  fi
  if [ "${#missing[@]}" -eq 0 ]; then
    ok "tools are here: ${NEEDED_COMMANDS[*]}"
    return 0
  fi
  if [ -n "${MATRIX_INSTALL_REEXEC:-}" ]; then
    die "Still missing inside nix-shell: ${missing[*]}"
  fi
  say "missing: ${missing[*]}"
  say "starting again inside: nix-shell -p ${NIX_SHELL_PACKAGES[*]}"
  nix_args=(-p "${NIX_SHELL_PACKAGES[@]}")
  # nix-shell -p finds nixpkgs through NIX_PATH. A fresh NixOS has the
  # channel for that; a machine without one gets it from channels.nixos.org.
  if ! nix-instantiate --find-file nixpkgs >/dev/null 2>&1; then
    nix_args=(-I nixpkgs=channel:nixos-unstable "${nix_args[@]}")
  fi
  exec env MATRIX_INSTALL_REEXEC=1 nix-shell "${nix_args[@]}" \
    --run "exec $(printf '%q ' bash "$SELF" "${ORIG_ARGS[@]}")"
}

step_preflight() {
  step "Preflight"
  if [ -n "${MATRIX_INSTALL_REEXEC:-}" ]; then
    say "(running inside nix-shell now)"
  fi
  [ -e "$NIXOS_MARKER" ] || die "This is not NixOS ($NIXOS_MARKER is missing)." \
    "This script only sets up NixOS machines."
  ok "this is NixOS"
  [ "$(id -u)" -ne 0 ] || die "Do not run this as root or with sudo." \
    "Run it as your normal user. It asks for sudo itself, only where it has to."
  ok "running as $(id -un), not root"
  # flake.nix builds every host for x86_64-linux.
  if [ "$(uname -m)" != x86_64 ]; then
    warn "this machine is $(uname -m); the hosts in this repo are built for x86_64-linux"
  fi
  check_network
  check_disk
  ensure_tools
}

# -------------------------------------------------------- step 2: repository

# is_repo_top <dir>: <dir> is the top of its own git work tree, not merely a
# folder inside some other repo.
is_repo_top() {
  local top
  top="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null)" || return 1
  [ "$(cd -- "$top" && pwd -P)" = "$(cd -- "$1" && pwd -P)" ]
}

is_checkout() {
  [ -f "$1/flake.nix" ] && [ -d "$1/hosts" ] && is_repo_top "$1"
}

resolve_repo() {
  local here
  if [ -z "$REPO" ]; then
    here="$(dirname -- "$SELF")/.."
    if is_checkout "$here"; then
      REPO="$(cd -- "$here" && pwd)"
    else
      REPO="$DEFAULT_REPO"
    fi
  fi
  case "$REPO" in
    /*) ;;
    *) REPO="$PWD/$REPO" ;;
  esac
  REPO="${REPO%/}"
}

pull_repo() {
  local branch
  local -a source=()
  branch="$(git -C "$REPO" branch --show-current)"
  [ -n "$branch" ] || die "The repo is not on a branch (detached HEAD), so there is nothing to pull." \
    "Check a branch out first: git -C $REPO switch main"
  if [ "$REPO" -ef "$DEFAULT_REPO" ]; then
    [ "$branch" = main ] || die "Expected the main branch in $DEFAULT_REPO. Found $branch."
    source=("$REPO_URL" main)
  else
    git -C "$REPO" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' >/dev/null 2>&1 \
      || die "Branch $branch does not follow a remote branch, so there is nothing to pull." \
        "Set one: git -C $REPO branch --set-upstream-to=origin/$branch"
  fi
  say "pulling $branch (fast-forward only: your own commits are never rewritten)"
  # submodule.recurse=false: the pull changes the repo's own files only and
  # leaves any nested checkout alone.
  git -C "$REPO" -c submodule.recurse=false pull --ff-only "${source[@]}" \
    || die "git pull failed; the reason is above." \
      "Usually your local commits or changes clash with the new ones." \
      "Sort that out in $REPO, then run this again."
  ok "the repo is up to date"
}

step_repo() {
  local branch
  step "Repository"
  if is_checkout "$REPO"; then
    ok "using the checkout at $REPO"
    if [ "$MODE" = update ]; then pull_repo; fi
  elif [ -f "$REPO/flake.nix" ]; then
    die "$REPO has the files but is not a git checkout." \
      "The flake build reads the repo through git, so it has to be a clone:" \
      "git clone --branch main https://github.com/by-architect/Matrix <dir>"
  elif [ -e "$REPO" ] && [ -n "$(ls -A -- "$REPO" 2>/dev/null)" ]; then
    die "$REPO already exists and is not this repo." \
      "Move it away, or choose another place with --repo <dir>."
  else
    say "cloning the repository into $REPO"
    git clone --branch main -- "$REPO_URL" "$REPO" || die "git clone failed; the reason is above."
    ok "cloned the repo into $REPO"
  fi
  REPO="$(cd -- "$REPO" && pwd)"
  branch="$(git -C "$REPO" branch --show-current)"
  ok "on ${branch:-a detached HEAD}, at commit $(git -C "$REPO" rev-parse --short HEAD)"
}

# -------------------------------------------------------------- step 3: host

# A host is a folder with a default.nix under hosts/ — the same rule the
# flake is expected to use, so flake.nix itself is not read here. A phone
# has one too, but its host file says matrix.machine.system = "android":
# Seraph configures it, so it is never a machine to install.
is_phone() {
  [ "$(nix-instantiate --eval --strict --argstr name "$1" -E "{ name }: ((import $REPO/matrix/helpers/machines.nix { }).\${name} or { }).system or \"nixos\"" 2>/dev/null)" = '"android"' ]
}

is_host() { [ -f "$REPO/hosts/$1/default.nix" ] && ! is_phone "$1"; }

list_hosts() {
  local file name
  for file in "$REPO"/hosts/*/default.nix; do
    [ -f "$file" ] || continue
    name="$(basename -- "$(dirname -- "$file")")"
    is_phone "$name" || printf '%s\n' "$name"
  done
}

pick_host() {
  local current="$1" i default=""
  shift
  local hosts=("$@")
  say "Which host should this machine become?"
  for i in "${!hosts[@]}"; do
    if [ "${hosts[$i]}" = "$current" ]; then
      default=$((i + 1))
      say "  $((i + 1))) ${hosts[$i]}   (this machine's name now)"
    else
      say "  $((i + 1))) ${hosts[$i]}"
    fi
  done
  say "(A new machine needs its own hosts/<name>/default.nix first: copy hosts/TEMPLATE.nix)"
  ask "Number or name${default:+ [$default]}:" "$default"
  if [[ "$REPLY_VALUE" =~ ^[0-9]+$ ]] && [ "$REPLY_VALUE" -ge 1 ] && [ "$REPLY_VALUE" -le "${#hosts[@]}" ]; then
    HOST="${hosts[$((REPLY_VALUE - 1))]}"
  else
    HOST="$REPLY_VALUE"
  fi
  [ -n "$HOST" ] || die "No host chosen." "Name it on the command line: install.sh <host>"
}

step_host() {
  local hosts=() current
  step "Host"
  mapfile -t hosts < <(list_hosts)
  [ "${#hosts[@]}" -gt 0 ] || die "No hosts found: nothing matches $REPO/hosts/*/default.nix"
  current="$(uname -n)"

  if [ -z "$HOST" ] && [ "$MODE" = update ] && is_host "$current"; then
    HOST="$current"
  fi
  [ -n "$HOST" ] || pick_host "$current" "${hosts[@]}"

  [[ "$HOST" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || die "'$HOST' is not a host name."
  is_phone "$HOST" && die "'$HOST' is a phone (matrix.machine.system = \"android\" in hosts/$HOST/default.nix): Seraph configures it, not this script." \
    "Apply it with nx-rebuild-$HOST, or: nix run '.#nixup-rebuild' -- switch --flake '.#$HOST' --target-host $HOST"
  is_host "$HOST" || die "There is no host called '$HOST'." \
    "Hosts in this repo: ${hosts[*]}" \
    "A new machine needs its own hosts/<name>/default.nix first: copy hosts/TEMPLATE.nix"
  ok "host: $HOST"

  # Building one machine's config onto another is the one mistake here that
  # is hard to undo, so it has to be said out loud.
  if [ "$current" != "$HOST" ] && is_host "$current"; then
    warn "this machine is called $current, and that is a different host in this repo"
    ask_yes "Really turn $current into $HOST?" n || die "Stopped. Nothing was changed."
  fi
}

# ------------------------------------------------------------- step 4: vault

# The vault's items, fetched for the build, as every nx-rebuild-* does: the
# modules and hosts that read the vault (matrix/helpers/vault.nix) need
# them, and step 5 reads this machine's data from them. The first time on a
# machine nx-vault asks for the vault's address, the account's email and
# master password, and keeps only the account's API key and the key that
# opens its items (matrix/system/nx-vault/vault-script.nix tells how). A new
# machine is not on the tailnet yet, so mjolnir's vault does not answer it:
# bitwarden.com, which keeps a copy, does.
step_vault() {
  local script="$REPO/matrix/system/nx-vault/vault-script.nix" tool dir ready=1
  step "Vault"
  [ -f "$script" ] || die "This checkout has no matrix/system/nx-vault, so it cannot fetch the vault every host reads." \
    "Use a newer checkout (git -C $REPO pull), then run this again."
  # Its two folders, yours alone (the new system makes them at every boot).
  for dir in /var/lib/matrix-vault /run/matrix-vault; do
    if [ ! -d "$dir" ] || [ ! -w "$dir" ]; then
      run_root install -d -m 0700 -o "$(id -u)" -g "$(id -g)" "$dir"
      [ -w "$dir" ] || ready=0
    fi
  done
  if [ "$ready" = 0 ]; then
    ok "check mode: the vault is fetched once its folders are made (sudo)"
    return 0
  fi
  # The program is the text of vault-script.nix.
  tool="$(mktemp --suffix=.py)"
  nix-instantiate --store dummy:// --eval --strict --raw --argstr file "$script" \
    -E '{ file }: import (/. + file) { }' > "$tool" || die "Could not read nx-vault's program out of $script."
  if ! python3 -I "$tool" pull; then
    rm -f "$tool"
    die "Could not fetch the vault; the reason is above." \
      "A new machine is not on the tailnet yet: choose bitwarden.com, which keeps a copy of mjolnir's." \
      "Fix it and run this again: every step is safe to repeat."
  fi
  rm -f "$tool"
  ok "the vault's items are fetched for the build (in memory only: /run/matrix-vault)"
}

# --------------------------------------------------------- step 5: host data

# has_key <file> <dotted.path>: the key is there and holds something. Only
# the answer comes out, never the value.
has_key() {
  jq -e --arg path "$2" 'getpath($path | split(".")) | . != null and . != ""' "$1" >/dev/null 2>&1
}

# The vault has no note for this machine: say what it needs. Only the
# fields' names are printed, never a value.
explain_missing_note() {
  say "The vault has no note matrix-host-$HOST. It is this machine's identity: its user,"
  say "its address and its keys, which the build and the other machines read."
  say "Make it like the other machines' notes: the easiest way is to clone one of them"
  say "(matrix-host-<name>) in a Bitwarden app, name it matrix-host-$HOST, and change"
  say "its fields. Leave out, or empty, what this machine does not have:"
  say "  description  what the machine is, in a few words"
  say "  user         your login name on this machine"
  say "  fullName     that user's full name"
  say "  ip           its Tailscale address; the other machines reach it there"
  say "  sshPort      the port its SSH server listens on"
  say "  public       a true/false field: true only for a machine on the open internet"
  say "  adbKey, adbPort, hostKeyPub, interface, ipv4, ipv6   as another machine's note has them"
  say "The user's password is not in the note: the host file takes it from the vault item"
  say "matrix-login-$HOST (its user and password, or hashedPassword on a machine on the open internet)."
  die "Stopped: make the vault note matrix-host-$HOST, then run this again (it fetches the vault again)."
}

step_host_data() {
  local vault_copy="${MATRIX_VAULT_FILE:-/run/matrix-vault/vault.json}" host_json="" key access file
  local missing=() untracked=() others=()
  step "Host data"
  if [ "$NO_SUDO" = 1 ] && [ ! -r "$vault_copy" ]; then
    warn "check mode: there is no copy of the vault yet, so the vault note matrix-host-$HOST is checked once it is fetched"
  else
    [ -f "$REPO/scripts/lib-host-data.sh" ] ||
      die "$REPO has no scripts/lib-host-data.sh, which reads the machines' data from the vault." \
        "That checkout is older than this script: pull it, then run this again."
    source "$REPO/scripts/lib-host-data.sh"
    HOST_DATA="$(host_data_dir "$REPO")" ||
      die "Could not read the machines' data from the vault's copy; the reason is above." \
        "Run this again: step 4 fetches the vault again."
    CLEANUP+=("$HOST_DATA")
    host_json="$HOST_DATA/$HOST.json"
    [ -f "$host_json" ] || explain_missing_note
    for key in user.name:user user.description:fullName; do
      has_key "$host_json" "${key%%:*}" || missing+=("${key#*:}")
    done
    [ "${#missing[@]}" -eq 0 ] ||
      die "The vault note matrix-host-$HOST has no ${missing[*]}." "Every host needs them to create its user."
    for key in ssh.ip:ip ssh.port:sshPort; do
      has_key "$host_json" "${key%%:*}" || missing+=("${key#*:}")
    done
    if [ "${#missing[@]}" -gt 0 ]; then
      warn "the vault note matrix-host-$HOST has no ${missing[*]}; other parts of the repo read them"
    fi
    ok "the vault note matrix-host-$HOST has the fields a host needs (values not shown)"
  fi

  # What it may reach: matrix.machine.access in its host file ("all", "none" or a list of machines). The
  # machines that may reach it are the ones whose access names it.
  access="$(nix-instantiate --eval --strict --json --argstr name "$HOST" \
    -E "{ name }: ((import $REPO/matrix/helpers/machines.nix { }).\${name} or { access = \"none\"; }).access" 2>&1)" ||
    die "hosts/$HOST/default.nix: its matrix.machine does not read:" "$access"
  if [ -n "$host_json" ] && jq -e '.public == true' "$host_json" >/dev/null 2>&1; then
    ok "$HOST is public: it reaches none of the others, and no machine trusts it"
  else
    ok "$HOST may reach: $(jq -r 'if type == "array" then (if length == 0 then "none" else join(", ") end) else . end' <<< "$access") (matrix.machine.access)"
  fi

  # The flake build sees only what git tracks. An untracked file is simply
  # not there, and the error ("path ... does not exist") does not say why.
  mapfile -t untracked < <(git -C "$REPO" ls-files --others --exclude-standard -- "hosts/$HOST")
  if [ "${#untracked[@]}" -gt 0 ]; then
    warn "not added to git, so the build cannot see them: ${untracked[*]}"
    ask_yes "Add them now? (git add only; nothing is committed)" y ||
      die "Stopped." "git add them, then run this again."
    git -C "$REPO" add -- "${untracked[@]}"
    ok "added to git: ${untracked[*]}"
  else
    ok "hosts/$HOST is all tracked by git"
  fi

  mapfile -t others < <(git -C "$REPO" ls-files --others --exclude-standard)
  if [ "${#others[@]}" -gt 0 ]; then
    warn "${#others[@]} other new file(s) are not in git, so the build will not see them:"
    for file in "${others[@]:0:5}"; do say "    $file"; done
    [ "${#others[@]}" -le 5 ] || say "    ..."
  fi
}

# ---------------------------------------------------------- step 6: hardware

step_hardware() {
  step "Hardware"
  if [ -f "$HW_FILE" ]; then
    ok "$HW_FILE is there"
  else
    say "$HW_FILE is missing. Every host imports it: it lists this machine's disks and drivers."
    run_root nixos-generate-config
    if [ "$NO_SUDO" != 1 ]; then
      [ -f "$HW_FILE" ] || die "nixos-generate-config did not create $HW_FILE."
      ok "created $HW_FILE"
    fi
  fi
  if grep -qE '^[^#]*boot\.loader\.systemd-boot\.enable[[:space:]]*=[[:space:]]*true' \
    "$REPO/hosts/$HOST/default.nix" && [ ! -d /sys/firmware/efi ]; then
    warn "$HOST boots with systemd-boot, which needs UEFI, but this machine started in"
    warn "legacy BIOS mode. Installing the boot loader will fail."
  fi
}

# ----------------------------------------------------------- step 7: rebuild

step_rebuild() {
  local flake="$REPO#$HOST" cmd
  step "Rebuild"
  # What nx-rebuild-* runs, plus flakes switched on for this one command: a
  # fresh NixOS does not have them yet (this repo's config turns them on).
  cmd=(nixos-rebuild "$ACTION" --flake "$flake" --impure
    --option extra-experimental-features "nix-command flakes")
  # A dry build only reads, so it does not need root.
  [ "$ACTION" = dry-build ] || cmd=(sudo "${cmd[@]}")
  say "host:    $HOST"
  say "repo:    $REPO"
  say "command: $(show_cmd "${cmd[@]}")"
  if [ "$NO_SUDO" = 1 ]; then
    ok "check mode: stopping here; nothing was built and the system was not changed"
    return 0
  fi
  if [ "$MODE" = install ] && [ "$ACTION" != dry-build ]; then
    say "The first build downloads and builds a lot, so it can take a long time."
    if [ "$ACTION" = switch ]; then
      say "On a desktop, --boot is gentler: the screen does not reset half-way; you reboot at the end."
    fi
    ask_yes "Start the rebuild now?" y || die "Stopped before the rebuild; the system was not rebuilt."
  fi
  "${cmd[@]}" || die "The rebuild failed; the error is above." \
    "\"path '...' does not exist\": a new file is not added to git yet (git add it)." \
    "\"attribute '...' missing\": a vault item lacks a field the config reads (add it in the vault)." \
    "Fix it and run this again: every step is safe to repeat."
  ok "nixos-rebuild $ACTION finished"
}

# -------------------------------------------------------- step 8: next steps

# The running system's kernel or boot files differ from the ones it booted.
reboot_needed() {
  local part
  for part in initrd kernel kernel-modules; do
    [ "$(readlink -f "/run/booted-system/$part")" = "$(readlink -f "/run/current-system/$part")" ] || return 0
  done
  return 1
}

# Resolve the home used by zsh.mainCheckout in the host file.
main_checkout() {
  local user="${1:-$(id -un)}" home="$HOME" main
  # shellcheck disable=SC2016 # these are literal Nix expressions
  local home_marker='${home}' user_marker='${hostConfig.user.name}'
  [ "$user" = "$(id -un)" ] || home="/home/$user"
  main="$(sed -nE 's/^[^#]*zsh\.mainCheckout[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' \
    "$REPO/hosts/$HOST/default.nix" | sed -n 1p)"
  main="${main//"$home_marker"/$home}"
  printf '%s\n' "${main//"$user_marker"/$user}"
}

step_next() {
  local script="$REPO/scripts/install.sh" user main
  step "Next steps"
  [ -f "$script" ] || script="$SELF"
  if [ "$NO_SUDO" = 1 ]; then
    say "That was a check run: the system was not changed."
    say "To do it for real, run the same command without --check (or MATRIX_INSTALL_NO_SUDO=1)."
    return 0
  fi
  case "$ACTION" in
    dry-build)
      say "That was a dry build: nothing was installed or changed."
      say "To do it for real, run the same command without --dry."
      return 0
      ;;
    boot) say "Reboot to start the new system: sudo reboot" ;;
    switch)
      if reboot_needed; then
        say "Reboot now, the kernel or boot files changed: sudo reboot"
      elif [ "$MODE" = install ]; then
        say "Reboot once anyway, so everything starts clean on the new system: sudo reboot"
      else
        ok "no reboot needed"
      fi
      ;;
  esac
  [ "$MODE" = install ] || return 0

  user=""
  [ -z "$HOST_DATA" ] || user="$(jq -r '.user.name // empty' "$HOST_DATA/$HOST.json")"
  if [ -n "$user" ] && [ "$user" != "$(id -un)" ]; then
    say ""
    say "This host's user (user in the vault note matrix-host-$HOST) is not $(id -un)."
    say "After the reboot, log in as that user. If it is a new user, its password is"
    say "the vault item matrix-login-$HOST's password. This checkout is in $(id -un)'s home, so clone"
    say "the repo again in the new user's home to keep working on it."
  fi
  say ""
  say "From now on, in a new terminal:"
  say "  nx-rebuild-here    rebuild from the checkout you are in"
  main="$(main_checkout "$user")"
  if [ -n "$main" ]; then
    say "  nx-rebuild-main    rebuild from this host's main checkout: $main"
    [ "$main" = "$REPO" ] ||
      say "                     (use nx-rebuild-here to build from $REPO)"
  fi
  say "  $script --update"
  say "                     pull the repo, fetch the vault, then rebuild"
  if grep -qE '^[^#]*tailscale\.enable[[:space:]]*=[[:space:]]*true' "$REPO/hosts/$HOST/default.nix"; then
    say ""
    say "Tailscale joins the tailnet by itself, with the key the host file takes from the vault."
    say "Check it with: tailscale status. Auth keys expire (after 90 days by default): if it does"
    say "not join, put a fresh key in that file and rebuild."
  fi
  say ""
  say "Before any rebuild, git add new files: the flake only sees files git knows about."
  say "  git -C $REPO add <file>"
}

# ----------------------------------------------------------------------- main

main() {
  ORIG_ARGS=("$@")
  parse_args "$@"
  [ -n "$SELF" ] && [ -f "$SELF" ] || die "Run this script from a file, not through a pipe:" \
    "curl -fsSL <url> -o install.sh && bash install.sh <host>"
  # After the nix-shell restart the banner has already been shown once.
  [ -n "${MATRIX_INSTALL_REEXEC:-}" ] || banner
  step_preflight
  resolve_repo
  step_repo
  step_host
  step_vault
  step_host_data
  step_hardware
  step_rebuild
  step_next
}

# Only when run, not when sourced (the tests source it to reach single steps).
if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
  main "$@"
fi
