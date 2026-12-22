#!/usr/bin/env bash
# VM test for drive-automount (matrix/system/drive-automount), with
# drive-recover, storage-watch and the sync runners' drive checks.
#
# Boots a NixOS VM with an exFAT disk, then mounts it by using it, lets it go
# idle, unplugs it and plugs it back in, in and out of a run. What each step
# checks is listed at the top of drive-automount-vm-test.nix.
#
# Run directly: ./tests/drive-automount-vm-test.sh
# (needs `nix`, KVM to finish in a few minutes, and the vault's copy, which
# nx-vault pull fetches: the modules read mjolnir's user from its vault note
# matrix-host-mjolnir; the VM's log scrolls by)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# A copy of the repo, so files git does not track yet are tested too, the way
# scripts/eval-hosts.sh does it (and without the folders it leaves out).
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
tar -C "$REPO_ROOT" --exclude=.git --exclude=./secrets --exclude=referanced-repo --exclude=.claude -cf - . \
  | tar -C "$TMP" -xf -

nice -n 19 nix build --impure -L --no-link --expr "
  let
    flake = builtins.getFlake \"path:$TMP\";
    pkgs = flake.inputs.nixpkgs.legacyPackages.\${builtins.currentSystem};
  in pkgs.testers.runNixOSTest (flake.outPath + \"/tests/drive-automount-vm-test.nix\")"
echo "drive-automount VM test: passed"
