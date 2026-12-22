# enrollments — puts saved fingers back from the vault on a machine that has none.
#
# How it works:
#   1. fprintd keeps saved fingers in /var/lib/fprint; a reinstall loses them.
#   2. A copy lives in the vault, the item matrix-system-fingerprint-enrollments (a base64
#      tarball per user, as a field of its name), which the host file names
#      (hardware.gxfp.enrollments.<user>). It is put back before fprintd
#      starts, only for a user with no saved fingers yet.
#   3. After adding or removing a finger, refresh that copy (and the sensor's
#      key, matrix-key-fingerprint_psk) in the vault, asking nothing more than sudo:
#        matrix vault create-key fingerprint
#      A sensor with no key yet gets a new one (32 random bytes), which the
#      next build sends it (provision.nix).
#
# Warning: like every secret here, these fingerprints end up world-readable
# in /nix/store — and a fingerprint cannot be changed like a password.
#
# Settings:    hardware.gxfp.enrollments, in the host file from the vault. The
#              host also passes on the key maker of `matrix vault create-key fingerprint`:
#                programs.nx-vault.keyMakers.fingerprint = config.hardware.gxfp.keyMaker;
{ config, lib, pkgs, ... }:

let
  cfg = config.hardware.gxfp;

  # One store file per user rather than one long command line; a tarball of a
  # few templates is small, but it is still binary in an argv.
  restoreUser = user: b64: ''
    if [ -e ${dir}/${user} ]; then
      echo "fprint: ${user} already has prints, leaving them alone"
    else
      base64 -d ${pkgs.writeText "fprint-${user}-b64" b64} | tar -xzf - -C ${dir}
      chmod 0700 ${dir}/${user}
      echo "fprint: restored ${user}'s enrolled fingers"
    fi
  '';

  dir = "/var/lib/fprint";
  pskPath = "/var/lib/fprintd/gxfp/psk_raw32.bin";

  # `matrix vault create-key fingerprint`: the PSK the sensor was given (a new one when it has none) and a
  # tarball of the user's enrolled templates, both root-owned, as the vault request matrix vault stores.
  fingerprintMaker = pkgs.writeShellApplication {
    name = "matrix-vault-key-fingerprint";
    runtimeInputs = [ pkgs.coreutils pkgs.gnutar pkgs.gzip pkgs.sudo pkgs.jq ];
    text = ''
      user="''${USER:-$(id -un)}"

      if sudo test -s ${pskPath}; then
        psk_hex="$(sudo od -An -vtx1 ${pskPath} | tr -d ' \n')"
      else
        echo "The sensor has no key yet: a new one, which the next build sends it." >&2
        psk_hex="$(od -An -vtx1 -N32 /dev/urandom | tr -d ' \n')"
      fi
      if [ "''${#psk_hex}" -ne 64 ]; then
        echo "The sensor's key is ''${#psk_hex} hex characters, not 64; nothing was saved." >&2
        exit 1
      fi

      # Through a file, not a variable: these templates are bigger than one environment entry may be.
      tarball="$(mktemp -p "''${XDG_RUNTIME_DIR:-/tmp}")"
      trap 'rm -f "$tarball"' EXIT
      # The redirect landing as the invoking user is the point: root reads the
      # templates, the caller owns the temp file.
      # shellcheck disable=SC2024
      if sudo test -d ${dir}/"$user"; then
        sudo tar -C ${dir} -czf - "$user" >"$tarball"
        echo "Prints of $user: $(stat -c %s "$tarball") bytes." >&2
      else
        echo "No enrolled fingers of $user yet (fprintd-enroll): only the sensor's key goes into the vault." >&2
      fi

      # The tarball is long: put splits it over several fields of the item, which a build joins again.
      if [ -s "$tarball" ]; then
        base64 -w0 "$tarball" | jq -Rs --arg psk "$psk_hex" --arg user "$user" '{items: [
          {name: "matrix-key-fingerprint_psk", fields: {key: $psk, generate: "matrix vault create-key fingerprint"}},
          {name: "matrix-system-fingerprint-enrollments", fields: ({($user): .} + {expiry: "never", generate: "matrix vault create-key fingerprint"})}
        ]}'
      else
        jq -n --arg psk "$psk_hex" '{items: [
          {name: "matrix-key-fingerprint_psk", fields: {key: $psk, generate: "matrix vault create-key fingerprint"}}
        ]}'
      fi
    '';
  };

  gxfp-restore-enrollments = pkgs.writeShellApplication {
    name = "gxfp-restore-enrollments";
    runtimeInputs = [ pkgs.coreutils pkgs.gnutar pkgs.gzip ];
    text = ''
      install -d -m0700 ${dir}
      ${lib.concatStringsSep "\n" (lib.mapAttrsToList restoreUser cfg.enrollments)}
    '';
  };
in
{
  options.hardware.gxfp.enrollments = lib.mkOption {
    type = lib.types.attrsOf lib.types.str;
    default = { };
    description = ''
      Each user's enrolled fingers, as the base64 tarball the vault item matrix-system-fingerprint-enrollments keeps.

      By user name. Private: set it in the host file from the vault.
    '';
  };

  # The key maker is there whether or not a backup exists yet: making the
  # first one is exactly what it is for.
  options.hardware.gxfp.keyMaker = lib.mkOption {
    type = lib.types.attrs;
    readOnly = true;
    default = {
      description = "The fingerprint sensor's key and your enrolled fingers (sudo reads them), for a reinstall";
      program = fingerprintMaker;
    };
    defaultText = lib.literalExpression ''{ description = "The fingerprint sensor's key and your enrolled fingers …"; program = <matrix-vault-key-fingerprint>; }'';
    description = "The key maker of `matrix vault create-key fingerprint`: the host passes it on as programs.nx-vault.keyMakers.fingerprint.";
  };

  config = {
    # No backup in the vault: no unit. The restore is only for the empty case.
    systemd.services.gxfp-enrollments = lib.mkIf (cfg.enrollments != { }) {
      description = "Restore enrolled fingerprints from the vault";

      # Nothing to wait for but the filesystem: these are files, not the
      # device. Before fprintd so the first authentication already has them.
      before = [ "fprintd.service" ];
      wantedBy = [ "multi-user.target" ];

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.getExe gxfp-restore-enrollments;
      };
    };
  };
}
