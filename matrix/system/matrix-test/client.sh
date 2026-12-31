case "${1:-shell}" in
  help) help_output; exit 0 ;;
  -h|--help) help_output "$@"; exit 0 ;;
  start|shell|sync|stop) if (( $# > 1 )); then help_output >&2; exit 2; fi ;;
  run) if (( $# < 2 )); then help_output >&2; exit 2; fi ;;
  build|logs) ;;
  *) help_output >&2; exit 2 ;;
esac

if [[ ! -S $access/ssh.sock || ! -r $access/id ]]; then
  echo "matrix-test: no access to the local VM. Check matrix-test.socket and matrix-test-key.service on the host." >&2
  exit 1
fi

# The root-owned directory and systemd socket identify the local guest.
# Every new disk has a fresh SSH host key. Never use a personal SSH agent.
guest() {
  ssh -F /dev/null -o BatchMode=yes -o IdentitiesOnly=yes -o IdentityAgent=none \
    -o "ProxyCommand=socat STDIO UNIX-CONNECT:$access/ssh.sock" \
    -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -o LogLevel=ERROR \
    -o ConnectTimeout=320 -i "$access/id" "$@"
}

sync_checkout() (
  root=$(git rev-parse --show-toplevel)
  cd "$root" || exit
  # Send file contents from disk, including uncommitted changes. Skip
  # deletions, submodule directories, Git metadata and secrets at any depth.
  # Variables in the SSH command expand only in the guest.
  # shellcheck disable=SC2016
  git ls-files -z --cached --others --exclude-standard --deduplicate |
    while IFS= read -r -d '' path; do
      case "/$path/" in */secrets/*|*/.git/*) continue ;; esac
      parent=$path
      while [[ $parent == */* ]]; do
        parent=${parent%/*}
        if [[ -L $parent ]]; then continue 2; fi
      done
      if [[ -f $path || -L $path ]]; then printf '%s\0' "$path"; fi
    done |
    tar -cf - --no-recursion --null -T - |
    guest -T root@matrix-test 'set -e
      next=$(mktemp -d /work.new.XXXXXXXX)
      tar -xf - -C "$next"
      rm -rf /work
      mv "$next" /work'
)

action=${1:-shell}
if (( $# )); then shift; fi
case "$action" in
  start)
    echo "Waiting for guest SSH. A fresh VM can take up to five minutes to start." >&2
    guest -T root@matrix-test nixos-version || {
      status=$?
      prefix=""
      if [[ $access == /sandbox/* ]]; then prefix="system-helper "; fi
      echo "matrix-test: connection failed. Check startup with ${prefix}journalctl -b -u matrix-test-vm.service -n 30" >&2
      exit "$status"
    }
    ;;
  shell) guest -t root@matrix-test 'cd /work && exec bash -l' ;;
  sync) sync_checkout ;;
  run)
    printf -v command '%q ' "$@"
    guest -T root@matrix-test "cd /work && exec $command"
    ;;
  build)
    sync_checkout
    if (( $# )); then
      printf -v command '%q ' nix build -L --no-link --print-out-paths "$@"
    else
      command="nix-build '<nixpkgs/nixos>' -A system --no-out-link -I nixos-config=/work/modules/system/services/test-vm/guest.nix"
    fi
    guest -T root@matrix-test "set -o pipefail; cd /work && $command 2>&1 | tee /var/log/matrix-test-build.log"
    ;;
  logs)
    if [[ $# == 1 && $1 == build ]]; then
      guest -T root@matrix-test 'cat /var/log/matrix-test-build.log'
    else
      printf -v command '%q ' journalctl --no-pager "$@"
      guest -T root@matrix-test "$command"
    fi
    ;;
  stop) guest -T root@matrix-test 'systemctl --no-block poweroff' ;;
esac
