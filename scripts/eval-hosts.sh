#!/usr/bin/env bash
# eval-hosts.sh — check that every host still evaluates, without building or
# switching anything.
#
# How it works:
#   1. Fetches the vault (nx-vault pull), as every build does, and copies the
#      repo (without .git, and without an old secrets/ folder, which nothing
#      reads now) to a temp folder, so new files that git does not track yet
#      are seen too.
#   2. Evaluates each host's system derivation from that copy. Only this
#      machine gets the hardware files from /etc/nixos. Other hosts get
#      stand-in disks to get past their mounts: "/" and each drive
#      drive-recover remounts (it checks that they are in fileSystems).
#   3. Prints "ok <host>" or the error for each one; exits 1 if any failed.
#   4. A phone (a host whose host file says matrix.machine.system =
#      "android", configured by Seraph) gets the part that evaluates without
#      it: its repositories and secrets. The rest needs the phone's app
#      indexes: `nixup-rebuild dry-activate` checks all of it (see
#      hosts/logos/default.nix), and --build leaves phones out.
#   5. --build also builds the system, without switching to it: that is what
#      runs shellcheck over every tool and unit script, which evaluating
#      alone never does. Only what changed is built; the rest comes from the
#      store. Meant for this machine: another host's system can need packages
#      that are not in the store here (mjolnir's CUDA ones would be compiled).
#
# Everything runs at the lowest CPU and disk priority (nice/ionice), one host
# at a time: a full evaluation takes ~500 MB of memory and copies the repo
# into /nix/store, so several at once make the laptop crawl.
#
#   scripts/eval-hosts.sh                       (every configured host)
#   scripts/eval-hosts.sh mjolnir               (only the hosts you name)
#   scripts/eval-hosts.sh --build nebuchadnezzar
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

BUILD=0
if [ "${1:-}" = --build ]; then
  BUILD=1
  shift
fi

# The vault's items, which modules and hosts read (matrix/helpers/vault.nix),
# fetched first as every build does (nx-vault, matrix/system/nx-vault).
# Without them, only the hosts that read the vault fail, and say why.
# With this checkout's own nx-vault program, read out of its vault-script.nix,
# so the copy has the form this checkout reads.
if command -v nx-vault >/dev/null 2>&1; then
  vault_tool="$(mktemp --suffix=.py)"
  if nix-instantiate --store dummy:// --eval --strict --raw --argstr file "$REPO/matrix/system/nx-vault/vault-script.nix" \
    -E '{ file }: import (/. + file) { }' > "$vault_tool" && NX_VAULT_TOOL="$vault_tool" nx-vault pull; then
    :
  else
    echo "warning: the vault was not fetched (above): hosts that read it will fail" >&2
  fi
  rm -f "$vault_tool"
fi

# .claude at any depth: Claude Code leaves .claude/ folders where it edits.
# No secrets/: the machines' data is in the vault now, and a copy of that old
# folder left here would go into the store with the rest.
nice -n 19 ionice -c3 tar -C "$REPO" --exclude=.git --exclude=./secrets --exclude=referanced-repo --exclude=.claude -cf - . | tar -C "$TMP" -xf -

if [ $# -gt 0 ]; then
  HOSTS=("$@")
else
  source "$REPO/scripts/lib-host-data.sh"
  mapfile -t HOSTS < <(matrix_host_names "$REPO")
  [ "${#HOSTS[@]}" -gt 0 ] || { echo "No configured hosts found" >&2; exit 1; }
fi

# A phone, as the flake tells: matrix.machine.system = "android" in its host file
# (matrix/helpers/machines.nix reads it).
is_phone() {
  [ "$(nix-instantiate --eval --strict --argstr name "$1" -E "{ name }: ((import $REPO/matrix/helpers/machines.nix { }).\${name} or { }).system or \"nixos\"" 2>/dev/null)" = '"android"' ]
}

THIS="$(hostname)"
status=0
for host in "${HOSTS[@]}"; do
  if is_phone "$host"; then
    [ "$BUILD" = 1 ] && { echo "skip $host (a phone: nixup-rebuild builds it, with the phone)"; continue; }
    expr="let b = (builtins.getFlake \"path:$TMP\").nixupConfigurations.$host.config.system.build; in { inherit (b) repos secrets; }"
    if out="$(nice -n 19 ionice -c3 nix eval --impure --json --expr "$expr" 2>&1)"; then
      echo "ok $host (a phone: its repositories and secrets; nixup-rebuild dry-activate checks the rest)"
    else
      echo "FAIL $host"
      echo "$out" | tail -40
      status=1
    fi
    continue
  fi
  if [ "$host" = "$THIS" ]; then
    extra='{ }'
  else
    extra='{ specialArgs.matrixHardwareDirectory = null;
      modules = [ ({ lib, config, ... }: { fileSystems = lib.mkForce ({ "/" = { device = "/dev/sda1"; fsType = "ext4"; }; }
      // lib.genAttrs (lib.attrByPath [ "services" "drive-recover" "drives" ] [ ] config) (_: { device = "/dev/sdb1"; fsType = "ext4"; })); }) ]; }'
  fi
  expr="
      let f = builtins.getFlake \"path:$TMP\";
      in (f.nixosConfigurations.$host.extendModules $extra).config.system.build.toplevel"
  if [ "$BUILD" = 1 ]; then
    # --keep-going: one failing script should not hide the next one's error.
    run=(nix build --impure --no-link --keep-going --print-out-paths --expr "$expr")
  else
    run=(nix eval --impure --raw --expr "$expr.drvPath")
  fi
  if out="$(nice -n 19 ionice -c3 "${run[@]}" 2>&1)"; then
    echo "ok $host"
  else
    echo "FAIL $host"
    echo "$out" | tail -40
    status=1
  fi
done
exit $status
