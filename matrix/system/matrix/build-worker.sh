# Run in the target user's own terminal, separate from all log readers.
# shellcheck shell=bash
set -euo pipefail
umask 077
action=$1 host=$2 phone=$3 log=$4 mode=$5
repo="$HOME/Matrix"
tool=""
refresh=""
# Keep the worker's terminal open for the lifetime of the job. Closing all
# three standard streams otherwise tells tmux the pane has gone away.
exec 3>&1 >>"$log" 2>&1

finish() {
  local rc=$? dir=${log%/*} keep=3
  local -a logs
  trap - EXIT
  if [[ -n $refresh ]]; then kill "$refresh" 2>/dev/null || true; fi
  if [[ -n $tool ]]; then rm -f -- "$tool"; fi
  # UTC names sort in start order. Only the worker rotates, even if
  # everybody disconnected. Clean has its own log outside the three.
  if [[ $action == clean ]]; then
    logs=("$dir"/clean-*.log)
    keep=1
  else
    logs=("$dir"/build-*.log)
  fi
  while (( ${#logs[@]} > keep )); do
    rm -f -- "${logs[0]}" "${logs[0]}.status"
    logs=("${logs[@]:1}")
  done
  printf '\nmatrix %s %s finished (exit %s)\n' "$action" "$host" "$rc"
  printf '%s\n' "$rc" > "$log.status"
}
trap finish EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
printf 'matrix %s %s started at %s\n' "$action" "$host" "$(date -Is)"

if [[ $mode == interactive ]]; then
  # sudo timestamps are terminal-specific. Authenticate on this terminal
  # before detaching, never ask for a password through a log or a pipe.
  sudo -v >&3 2>&1
  tmux detach-client -s matrix
  (while sleep 60; do sudo -n -v || break; done) &
  refresh=$!
fi
exec </dev/null

if [[ $action == clean ]]; then
  sudo -n nix-env --delete-generations +5 --profile /nix/var/nix/profiles/system
  sudo -n nix-collect-garbage -d
  nix-collect-garbage -d
  exit 0
fi

# Git, Nix and the vault run as the login user. Only the system switch
# needs root. Never pull or commit in the caller's working directory.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
export GIT_TERMINAL_PROMPT=0
export GIT_SSH_COMMAND="ssh -o BatchMode=yes"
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
if [[ $(git branch --show-current) != main ]]; then
  echo "Expected the Matrix checkout on branch main in $repo." >&2
  exit 1
fi
echo "Pulling main in $repo"
git -c submodule.recurse=false pull --ff-only "${remote[@]}"
if [[ $action == update ]]; then
  if ! git diff --quiet HEAD -- flake.lock; then
    echo "Save the existing changes to $repo/flake.lock before updating." >&2
    exit 1
  fi
  pmc limited nix flake update
  if git diff --quiet HEAD -- flake.lock; then
    echo "The flake is already up to date."
  else
    git commit --only -m "Update flake inputs" -- flake.lock
  fi
  # This also retries a push that failed after a previous update committed.
  git push "${remote[@]}"
fi

# The checkout's vault reader produces the format its modules expect.
script="$repo/matrix/system/nx-vault/vault-script.nix"
if [[ -f $script ]]; then
  tool="$(mktemp --suffix=.py)"
  nix-instantiate --store dummy:// --eval --strict --raw --argstr file "$script" \
    -E '{ file }: import (/. + file) { }' > "$tool"
  NX_VAULT_TOOL="$tool" nx-vault pull
else
  nx-vault pull
fi
if [[ -n $phone ]]; then
  pmc limited nix run "$repo#nixup-rebuild" -- switch --flake "$repo#$host" --target-host "$phone"
else
  pmc limited sudo -n nixos-rebuild switch --flake "$repo#$host" --impure
fi
