# Run inside the reservation selected by session.py. Only stdout from SSH
# carries guest data, including binary screenshots produced by NixOS tests.
guest() {
  ssh -F /dev/null -o BatchMode=yes -o IdentitiesOnly=yes -o IdentityAgent=none \
    -o "ProxyCommand=$MATRIX_TEST_PROXY" \
    -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -o LogLevel=ERROR \
    -o ConnectTimeout=320 -i "$MATRIX_TEST_LOGIN" "$@"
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
      case "/$path/" in
        */secrets/*|*/.git/*|*/.ssh/*|*/.gnupg/*|*/.env/|*/.env.local/|*/.env.*.local/) continue ;;
      esac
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
  start) guest -T root@matrix-test nixos-version ;;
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
      printf -v command 'nix-build modules/system/services/test-vm/build.nix --no-out-link --argstr profile %q' "$MATRIX_TEST_PROFILE"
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
  test)
    sync_checkout
    case "$1" in
      visual|network) command="nix-build tests/matrix-test-scenarios.nix -A $1" ;;
      *) printf -v command 'nix-build %q' "$1" ;;
    esac
    guest -T root@matrix-test "set -o pipefail; cd /work && $command 2>&1 | tee /var/log/matrix-test-build.log"
    if [[ $1 == visual ]]; then
      guest -T root@matrix-test 'cat /work/result/desktop.png' > matrix-test-visual.png
      echo "Saved matrix-test-visual.png"
    fi
    ;;
esac
