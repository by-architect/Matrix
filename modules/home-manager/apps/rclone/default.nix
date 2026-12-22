# rclone — the rclone cloud storage tool, with your accounts set up.
#
# How it works:
#   1. Installs rclone: home-manager's programs.rclone.package, which the
#      host file may set to a copy that goes through the VPN.
#   2. Writes ~/.config/rclone/rclone.conf from `sections` (the host file's):
#      every account, and one union remote for each group of accounts. A
#      real file, not a link into /nix/store: rclone saves each Mega login
#      (session_id, master_key) back into it, and on a read-only one every
#      command first retries that for seconds. Written again only when the
#      sections change, so saved logins stay. A password from the vault
#      (plainPass) is obscured then, as rclone reads it.
#   3. It mounts nothing: the /mnt/cloud-<name> mounts are system-side
#      (modules/system/mounts/cloud.nix, which writes its own copy the same way).
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/rclone ];
# Settings:    sections, in the host file: matrix/helpers/cloud-helper.nix works them
#              out from the accounts list and the vault (its remotes)
{ config, pkgs, lib, ... }:

let
  cfg = config.programs.rclone;

  # One section of rclone.conf: a remote.
  section = lib.types.submodule {
    options = {
      title = lib.mkOption {
        type = lib.types.str;
        description = "The remote's name, the section's [title].";
      };
      settings = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        description = "The remote's settings (type, user, pass, …), each written as key = value.";
      };
      plainPass = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Its pass is plain (from the vault), and obscured when copied into place.";
      };
    };
  };

  # The line before a section whose pass is written as it is (plainPass).
  plainMark = "# pass from the vault: obscured when copied into place";
  # A section: [title], its mark, then its settings, keys in order.
  render = s:
    "[${s.title}]\n"
    + (if s.plainPass then "${plainMark}\n" else "")
    + lib.concatMapStrings (key: "${key} = ${toString s.settings.${key}}\n") (builtins.attrNames s.settings);
  accounts = pkgs.writeText "rclone.conf" (lib.concatStringsSep "\n" (map render cfg.sections));

  # The shell function `cloud_write_conf <conf> <file>`: copies conf to file
  # (readable by its owner only), each plainPass password obscured as rclone
  # reads it. With the plain rclone, whatever `package` is: obscure needs no
  # network.
  writeConf = ''
    cloud_write_conf() (
      umask 077
      plain=0
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
          '['*) plain=0 ;;
          '${plainMark}') plain=1; continue ;;
          'pass = '*)
            if [ "$plain" = 1 ]; then
              line="pass = $(printf '%s' "''${line#pass = }" | ${pkgs.rclone}/bin/rclone obscure -)" || exit 1
            fi
            ;;
        esac
        printf '%s\n' "$line"
      done < "$1" > "$2"
    )
  '';
in
{
  options.programs.rclone = {
    sections = lib.mkOption {
      type = lib.types.listOf section;
      default = [ ];
      description = ''
        The sections of rclone.conf: each account, and each group's union.
        Set it in the host file, from matrix/helpers/cloud-helper.nix (its remotes).
      '';
    };
  };

  config = {
    home.packages = [ cfg.package ];

    # After linkGeneration, which removes the link earlier generations made
    # here; the accounts it was copied from are kept next to it to compare.
    home.activation.rcloneConfig = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      ${writeConf}
      conf="${config.xdg.configHome}/rclone"
      if ! ${pkgs.diffutils}/bin/cmp -s ${accounts} "$conf/.accounts.conf"; then
        run mkdir -p "$conf"
        run cloud_write_conf ${accounts} "$conf/rclone.conf.new"
        run mv -f "$conf/rclone.conf.new" "$conf/rclone.conf"
        run install -m 0600 ${accounts} "$conf/.accounts.conf"
      fi
    '';
  };
}
