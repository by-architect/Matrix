# provision — gives the fingerprint sensor its key (TLS-PSK) at boot.
#
# How it works:
#   1. The key comes from hardware.gxfp.psk (the host file's, from the vault).
#      It is written under /var/lib/fprintd/gxfp and also sent to the sensor,
#      so a reinstall needs no hands.
#   2. A stamp file remembers the last key sent: an unchanged key is skipped,
#      a new one is sent again by itself.
#   3. Runs when /dev/gxfp appears (the udev rule in ./default.nix starts it).
#
# Settings:    hardware.gxfp.psk, in the host file from the vault
{ config, lib, pkgs, ... }:

let
  cfg = config.hardware.gxfp;

  # World-readable in /nix/store, like every other secret this repo renders —
  # see the caveat in the root README. The copy that matters is the 0600 one
  # under /var/lib/fprintd, which is what libfprint reads.
  pskHexFile = pkgs.writeText "gxfp-psk-hex" cfg.psk;

  gxfp-tools = pkgs.callPackage ./tools.nix { };

  gxfp-provision = pkgs.writeShellApplication {
    name = "gxfp-provision";
    runtimeInputs = [ pkgs.coreutils pkgs.gnused gxfp-tools ];
    text = ''
      dir=/var/lib/fprintd/gxfp
      psk=$dir/psk_raw32.bin
      stamp=$dir/.provisioned

      install -d -m0700 "$dir"
      umask 077

      # hex -> 32 raw bytes. No xxd in the closure for four lines of work.
      printf '%b' "$(sed 's/\(..\)/\\x\1/g' ${pskHexFile})" > "$psk.new"
      size=$(stat -c%s "$psk.new")
      if [ "$size" -ne 32 ]; then
        rm -f "$psk.new"
        echo "gxfp: psk must be 64 hex characters (32 bytes), got $size bytes" >&2
        exit 1
      fi
      mv "$psk.new" "$psk"
      chmod 0600 "$psk"

      want=$(sha256sum "$psk" | cut -d' ' -f1)
      if [ "$(cat "$stamp" 2>/dev/null || true)" = "$want" ]; then
        echo "gxfp: sensor already holds this key"
        exit 0
      fi

      blob=$(mktemp)
      trap 'rm -f "$blob"' EXIT
      gxfp_psk_tool --build-bb010002 "$blob" --psk-raw32 "$psk"
      gxfp_psk_tool --upload-bb010002 "$blob"
      printf '%s\n' "$want" > "$stamp"
      echo "gxfp: sensor provisioned"
    '';
  };
in
{
  options.hardware.gxfp.psk = lib.mkOption {
    type = lib.types.str;
    default = "";
    description = ''
      The fingerprint sensor's key (TLS-PSK), as 64 hex characters.

      Private: set it in the host file from the vault.
    '';
  };

  config = {
    # Absent means the sensor would come up unusable with no visible reason,
    # so it is an assertion rather than a silent skip.
    assertions = [{
      assertion = cfg.psk != "";
      message = ''
        The GXFP5130 needs a TLS-PSK, and the host file sets no
        hardware.gxfp.psk (from the vault: vault."matrix-key-fingerprint_psk".key).
        Make one (the sensor's current key, or a fresh 32-byte one when it has
        none; the sensor is told whichever it is) and put it into the vault:

          matrix vault create-key fingerprint
      '';
    }];

    systemd.services.gxfp-provision = {
      description = "Provision the GXFP5130 fingerprint sensor's TLS-PSK";

      # modules-load brings /dev/gxfp into existence at boot; the udev rule
      # starts this unit when it does. The condition keeps a machine whose
      # module failed to load from failing this unit too.
      after = [ "systemd-modules-load.service" ];
      before = [ "fprintd.service" ];
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = "/dev/gxfp";

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.getExe gxfp-provision;
      };
    };
  };
}
