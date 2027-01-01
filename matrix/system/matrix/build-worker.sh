# Run in the target user's own terminal, separate from all log readers.
# shellcheck shell=bash
set -euo pipefail
umask 077

home_trash() {
  local data="${XDG_DATA_HOME:-$HOME/.local/share}" trash dir
  trash="${data%/}/Trash"
  if [[ $HOME != /* || $HOME == / || $trash != "$HOME/"* ]]; then
    echo "Skipping Trash outside the home folder."
    return 0
  fi

  # Read the mount table without visiting drives. /home can be a subvolume
  # of the system disk. Reject other disks and any mount on or inside Trash,
  # including bind mounts that find -xdev alone would cross.
  if ! findmnt --json --list --nofsroot --output SOURCE,TARGET |
    jq -e --arg home "$HOME" --arg trash "$trash" '
      def under($dir): . == $dir or startswith($dir + "/");
      .filesystems as $mounts
      | ($mounts[] | select(.target == "/") | .source) as $system
      | $system != null and all($mounts[];
          .target as $path
          | if ($home | under($path)) then .source == $system
            else (($trash | under($path)) or ($path | under($trash))) | not end)
    ' >/dev/null; then
    echo "Skipping Trash because it could cross a mount."
    return 0
  fi
  [[ -d $trash ]] || return 0
  if [[ $(realpath -e -- "$trash") != "$trash" || -L $trash/files || -L $trash/info ]]; then
    echo "Skipping Trash because its folders are linked or redirected."
    return 0
  fi

  if [[ $1 != empty ]]; then
    if [[ $1 == clean-preview-deep ]]; then echo "Would permanently empty the home Trash."; fi
    du -shx -- "$trash"
    return
  fi
  echo "Permanently emptying the home Trash."
  for dir in "$trash/files" "$trash/info"; do
    if [[ -d $dir ]]; then
      find -P "$dir" -xdev -mindepth 1 -delete
    fi
  done
}

# These views run in the caller's foreground. They never create a session,
# join a running job or rotate its log.
case "$1" in
  clean-report | clean-preview | clean-preview-deep)
    sudo -n "$MATRIX_SYSTEM_JOB" "$1" </dev/null
    if [[ $1 == clean-preview-deep ]]; then
      echo "User Nix generations older than 30 days"
      nix-collect-garbage --dry-run --delete-older-than 30d
    fi
    if [[ $2 == local && $1 != clean-preview ]]; then home_trash "$1"; fi
    exit 0
    ;;
esac

action=$1 host=$2 phone=$3 log=$4 origin=$5 mode=$6
repo="$HOME/Matrix"
tool="" trial="" updating_lock=""
# Keep the worker's terminal open for the lifetime of the job. Closing all
# three standard streams otherwise tells tmux the pane has gone away.
exec 3>&1 </dev/null >>"$log" 2>&1

finish() {
  local rc=$? dir=${log%/*} keep=3 stop_command
  local -a logs
  trap - EXIT
  # matrix <action> --stop may press Ctrl+C again. Always finish cleaning up.
  trap '' HUP INT TERM
  if [[ -e $log.stop ]]; then
    if (( rc != 0 )); then
      rc=130
      stop_command=$(<"$log.stop")
      echo "Stopped by matrix ${stop_command:-$action --stop}."
      # The lock file matched the last commit before this update began.
      if [[ -n $updating_lock ]]; then
        git -C "$repo" restore --source=HEAD --staged --worktree -- flake.lock ||
          echo "Could not restore $repo/flake.lock." >&2
      fi
    fi
    rm -f -- "$log.stop"
  fi
  if [[ -n $tool ]]; then rm -f -- "$tool"; fi
  if [[ -n $trial ]]; then rm -rf -- "$trial"; fi
  # UTC names sort in start order. Only the worker rotates, even if
  # everybody disconnected. Routine checks must not evict build logs.
  if [[ $action == clean ]]; then
    logs=("$dir"/clean-*.log)
    keep=1
  elif [[ $action == security-update ]]; then
    logs=("$dir"/security-*.log)
  else
    logs=("$dir"/build-*.log)
  fi
  while (( ${#logs[@]} > keep )); do
    rm -f -- "${logs[0]}" "${logs[0]}.status" "${logs[0]}.stop"
    logs=("${logs[@]:1}")
  done
  printf '\nmatrix %s %s finished (exit %s)\n' "$action" "$host" "$rc"
  # The monitor notices a finished security check by this file, even if
  # the job took less than one poll. Publish only a complete result.
  printf '%s\n' "$rc" > "$log.status.tmp"
  mv -f -- "$log.status.tmp" "$log.status"
}
trap finish EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
printf 'matrix %s %s started at %s\n' "$action" "$host" "$(date -Is)"

# matrix <action> --stop leaves this file, then presses Ctrl+C here. A
# command can absorb the key press, so also check between the long steps.
stop_if_asked() {
  if [[ -e $log.stop ]]; then exit 130; fi
}

# Only --stop-force can bypass the installation lock. Both stop modes
# wait for short checkout changes to finish.
block_stop() {
  exec 7>>"${log%/*}/${1:-stop}.lock"
  flock 7
  stop_if_asked
}

without_stopping() {
  block_stop checkout
  "$@" 7>&-
  exec 7>&-
}

if [[ $action == clean ]]; then
  case "$mode" in
    "") sudo -n "$MATRIX_SYSTEM_JOB" clean ;;
    --deep)
      sudo -n "$MATRIX_SYSTEM_JOB" clean-deep
      stop_if_asked
      if [[ $origin == local ]]; then home_trash empty; fi
      ;;
    *) exit 2 ;;
  esac
  exit 0
fi

# Cover the whole job, including checkout, trial builds and the gap between
# sudo commands. The root helper also checks this lock for direct callers.
exec 6<"$MATRIX_BUILD_LOCK"
flock -s -w 60 6 || { echo "Matrix cleanup is still running. Retry after it finishes." >&2; exit 1; }

check_space() {
  local path="$1" minimum="$2" available
  available="$(LC_ALL=C df -k --output=avail -- "$path" | tail -n 1)" || exit 1
  if [[ ! $available =~ ^[[:space:]]*([0-9]+)$ ]]; then
    echo "Could not read free space on $path." >&2
    exit 1
  fi
  available=${BASH_REMATCH[1]}
  if (( available < minimum * 1024 * 1024 )); then
    echo "Only $(( available / 1024 )) MiB free on $path. Free at least $minimum GiB in total before building." >&2
    return 1
  fi
}

prepare_build() {
  if ! check_space /nix/store "$MATRIX_MIN_BUILD_GIB" || ! check_space /tmp 2; then
    stop_if_asked
    echo "Collecting unreferenced Nix files before building. Keeping generations, Docker data and Trash."
    pmc limited sudo -n "$MATRIX_SYSTEM_JOB" prepare
    stop_if_asked
    check_space /nix/store "$MATRIX_MIN_BUILD_GIB"
    check_space /tmp 2
  fi
}

# Git, Nix and the vault run as the login user. Only the system switch
# needs root. Never pull or commit in the caller's working directory.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
export GIT_TERMINAL_PROMPT=0
export GIT_SSH_COMMAND="ssh -o BatchMode=yes"
if [[ $phone == adb ]]; then
  # Nixup's bare adb target opens a picker. The detached worker has no input.
  # Pin the only USB phone before preparing the build, even with network peers.
  if ! serial=$(adb -d get-serialno) || [[ $serial == unknown || ! $serial =~ ^[a-zA-Z0-9._-]+$ ]] ||
     ! state=$(adb -s "$serial" get-state) || [[ $state != device ]]; then
    echo "Connect and authorize one USB phone. Check adb devices or select one with matrix build $host adb:<serial>." >&2
    exit 1
  fi
  phone="adb:$serial"
fi
check_pressure() {
  stop_if_asked
  if [[ $origin == automatic ]]; then
    pmc limited "$MATRIX_SECURITY_CHECK" pressure "$trial"
  fi
}

if [[ $action == security-update ]]; then
  trial="$(mktemp -d)"
  check_pressure
  pmc limited "$MATRIX_SECURITY_CHECK" scan "$trial"
  stop_if_asked
  [[ -s $trial/findings.json ]] || exit 0
  check_pressure
fi
prepare_build
stop_if_asked

remote=()
if [[ -n ${MATRIX_BUILD_REPO:-} ]]; then
  remote=("$MATRIX_BUILD_REPO" main)
  if [[ ! -e $repo ]]; then
    git clone --branch main -- "$MATRIX_BUILD_REPO" "$repo"
  fi
fi
cd -- "$repo"
if [[ ! -e .git || ! -f flake.nix ]]; then
  echo "No Matrix checkout in $repo." >&2
  exit 1
fi
# The half-hourly git-sync timer must not pull or stash a lock file
# between the flake update and the switch.
exec 8<.git
flock 8
check_checkout() {
  local status
  if [[ $(git branch --show-current) != main ]]; then
    echo "Expected the Matrix checkout on branch main in $repo." >&2
    exit 1
  fi
  if [[ $action == security-update ]]; then
    status="$(git status --porcelain)"
    if [[ -n $status ]]; then
      echo "Save the local changes in $repo before automatic updates." >&2
      exit 1
    fi
  fi
}
# Stopping during the download is safe. Only the checkout has to finish.
pull_main() {
  local target='@{upstream}'
  if (( ${#remote[@]} )); then target=FETCH_HEAD; fi
  git -c submodule.recurse=false fetch "${remote[@]}"
  without_stopping git -c submodule.recurse=false merge --ff-only "$target"
}

# Nix can discover a short download only when unpacking it, after its
# transfer retries have ended. Check just this command's part of the log.
update_flake() {
  local offset rc=0
  stop_if_asked
  offset=$(stat -c %s "$log")
  pmc limited nix flake update "$@" || rc=$?
  stop_if_asked
  if (( rc == 0 || rc >= 128 )); then return "$rc"; fi
  if ! tail -c "+$((offset + 1))" "$log" | grep -F 'Truncated tar archive detected' >/dev/null; then
    return "$rc"
  fi

  echo "Nix received an incomplete archive. Retrying the flake update once in 2 seconds."
  sleep 2
  stop_if_asked
  pmc limited nix flake update "$@"
  stop_if_asked
}

check_checkout
echo "Pulling main in $repo"
pull_main
if [[ $action == update ]]; then
  if ! git diff --quiet HEAD -- flake.lock; then
    echo "Save the existing changes to $repo/flake.lock before updating." >&2
    exit 1
  fi
  updating_lock=1
  update_flake
  if git diff --quiet HEAD -- flake.lock; then
    echo "The flake is already up to date."
  else
    without_stopping git commit --only -m "Update flake inputs" -- flake.lock
  fi
  updating_lock=""
  # This also retries a push that failed after a previous update committed.
  git push "${remote[@]}"
elif [[ $action == security-update ]]; then
  # Never publish a local commit or switch to someone's work in progress.
  base="$(git rev-parse HEAD)"
  if [[ $base != "$(git rev-parse FETCH_HEAD)" ]]; then
    echo "The local main has unpublished commits. Skipping automatic updates." >&2
    exit 1
  fi
  # main may already have moved to a new release on another host. Only
  # refresh the same two inputs the running system was built from.
  if ! jq -es '
    def sources:
      .nodes[.root].inputs as $inputs
      | select($inputs.nixpkgs == "nixpkgs" and $inputs["nixpkgs-unstable"] == "nixpkgs-unstable")
      | [.nodes.nixpkgs.original, .nodes["nixpkgs-unstable"].original];
    map(sources) | length == 2 and .[0] == .[1]
      and (.[0][0].ref | test("^nixos-[0-9]{2}[.](05|11)$"))
      and .[0][1].ref == "nixos-unstable"
  ' "$MATRIX_RUNNING_LOCK" flake.lock >/dev/null; then
    echo "The Nixpkgs sources changed. NixOS release upgrades are manual." >&2
    exit 1
  fi
  push_url="${MATRIX_BUILD_REPO:-}"
  if [[ -z $push_url ]]; then
    upstream="$(git config --get branch.main.remote)"
    push_url="$(git remote get-url --push "$upstream")"
  fi

  # A failed trial or a concurrent push from another host leaves main
  # clean and ready for the next timer tick. Only this clone edits the lock.
  git clone --quiet --shared --branch main -- "$repo" "$trial/Matrix"
  cd -- "$trial/Matrix"
  if [[ $(git rev-parse HEAD) != "$base" ]]; then
    echo "Main changed before the trial. Will retry on the next check." >&2
    exit 1
  fi
  update_flake nixpkgs nixpkgs-unstable
  if ! jq -es 'map(del(.nodes.nixpkgs.locked, .nodes["nixpkgs-unstable"].locked)) | .[0] == .[1]' \
    "$repo/flake.lock" flake.lock >/dev/null; then
    echo "Refusing changes outside the two Nixpkgs inputs." >&2
    exit 1
  fi
  pins() {
    jq -er '.nodes | .nixpkgs.locked.rev, .["nixpkgs-unstable"].locked.rev' "$1"
  }
  current="$(pins "$MATRIX_RUNNING_LOCK")"
  candidate="$(pins flake.lock)"
  previous="${log%/*}/security-last-trial"
  if [[ $candidate == "$current" ]]; then
    pmc limited "$MATRIX_SECURITY_CHECK" latest "$trial"
    # If a previously rejected candidate comes back, check its fixes again.
    rm -f -- "$previous"
    echo "Already running the latest Nixpkgs revisions. Waiting for fixes."
    exit 0
  fi
  # Do not rebuild the same unsuccessful candidate every hour. A change
  # to the system, checkout, pins or findings warrants another look.
  key="$( { printf '%s\n' "$base" "$candidate"; cat "$trial/findings.json"; } | sha256sum)"
  if [[ -f $previous && $(cat "$previous") == "$key" ]]; then
    echo "This candidate failed the security check. Waiting for changes."
    exit 0
  fi
fi

# The checkout's vault reader produces the format its modules expect.
script="$repo/matrix/system/nx-vault/vault-script.nix"
if [[ -f $script ]]; then
  tool="$(mktemp --suffix=.py)"
  nix-instantiate --store dummy:// --eval --strict --raw --argstr file "$script" \
    -E '{ file }: import (/. + file) { }' > "$tool"
  # Reconcile options for modules already saved on this target.
  stop_if_asked
  NX_VAULT_TOOL="$tool" MATRIX_CONFIG_REPO="$repo" MATRIX_CONFIG_BUILD_HOST="$host" \
    NIX_PATH="${MATRIX_CONFIG_NIX_PATH:-${NIX_PATH:-}}" nx-vault pull
  stop_if_asked
else
  nx-vault pull
fi
if [[ $action == security-update ]]; then
  target="$PWD#nixosConfigurations.$host.config.system.build.toplevel"
  if [[ $origin == automatic ]]; then
    check_pressure
    echo "Checking which packages need local builds for $host"
    pmc limited "$MATRIX_SECURITY_CHECK" plan "$target"
    check_pressure
  fi
  echo "Building a candidate system for $host"
  pmc limited nix build --impure --no-update-lock-file --out-link "$trial/system" "$target"
  stop_if_asked
  pmc limited "$MATRIX_SECURITY_CHECK" verify "$trial"
  if [[ ! -s $trial/approved ]]; then
    printf '%s\n' "$key" > "$previous"
    exit 0
  fi

  # Another host may already have published the right lock. In that
  # case apply it here without making or pushing a redundant commit.
  if ! git diff --quiet HEAD -- flake.lock; then
    git commit --only -m "Update Nixpkgs for security fixes" -- flake.lock
    git push "$push_url" main
  fi
  tested="$(git rev-parse HEAD)"
  cd -- "$repo"
  check_checkout
  if [[ $tested != "$base" ]]; then
    pull_main
  fi
  check_checkout
  if [[ $tested != "$(git rev-parse HEAD)" ]]; then
    echo "Main changed during the security check. Will retry with the new revision." >&2
    exit 1
  fi
fi

stop_if_asked
if [[ -n $phone ]]; then
  # Nixup builds and applies in one command. The stop command reads its
  # progress from the log to leave the phone alone once files are sent.
  rc=0
  pmc limited nix run "$repo#nixup-rebuild" -- switch --flake "$repo#$host" --target-host "$phone" || rc=$?
  # The phone can keep applying the profile after SSH drops. Never replay it automatically.
  if [[ $rc == 255 && $phone == "$host" && ! -e $log.stop ]] && grep -qxF "== Sending it to the phone" "$log"; then
    echo "SSH to $host may have dropped during a service restart. Check the last apply with matrix health check-android."
    echo "If the switch has stopped and needs a retry, connect $host by USB and run matrix build $host adb."
  fi
  exit "$rc"
fi
pmc limited sudo -n "$MATRIX_SYSTEM_JOB" build
# From here on the system changes. Keep the lock until this job ends.
block_stop
if [[ $action == security-update ]]; then
  # Announce the actual switch, including an already published fix. Scans,
  # trial builds and failed pushes must never look like an update starting.
  names="$(<"$trial/approved")"
  echo "Starting security update on $host for $names"
  logger --journald <<EOF || echo "Could not log the security update to the journal." >&2
SYSLOG_IDENTIFIER=matrix-security-update-start
MESSAGE=Starting security update for $names
MATRIX_HOST=$host
MATRIX_SERVICE=matrix
MATRIX_COMMAND=security-update
MATRIX_STATUS=started
MATRIX_NAME=$names
EOF
fi
pmc limited sudo -n "$MATRIX_SYSTEM_JOB" switch
if [[ $action == security-update ]]; then
  pmc limited "$MATRIX_SECURITY_CHECK" installed "$trial" ||
    echo "The switch succeeded but the package history could not be saved." >&2
fi
