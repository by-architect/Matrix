# cloud-mounts — each cloud account, or group of accounts, as one folder under /mnt.
#
# How it works:
#   1. Mounts the disks the host file names (`disks`), with the accounts of
#      rclone.conf's `sections`. The host file works both out from its
#      "rclone" list (matrix/helpers/cloud-helper.nix): an account on its own
#      is a disk, and the accounts of a group are one disk together, with all
#      their files and all their free space.
#   2. Makes a folder /mnt/cloud-<title> for each disk, owned by `user`.
#   3. Mounts the disk there with rclone on first use. The mounts read their
#      own copy of the accounts, /var/lib/cloud-mounts/rclone.conf, which
#      cloud-mounts-config writes before the first mount: rclone (1.75 and
#      later) saves each Mega login (session_id, master_key) back into its
#      config, and a read-only one makes every save retry for seconds, so
#      five accounts ran the mount past systemd's 90 s and it was killed.
#      Not the user's ~/.config/rclone/rclone.conf: the mounts run as root,
#      and root saving into it would leave it root's, unreadable to the user.
#   4. The copy is written again only when the sections change, so the saved
#      logins survive restarts and a mount logs straight in. A password from
#      the vault (plainPass) is obscured then, as rclone reads it.
#   5. A mount has `mountTimeout` to come up, and rclone's daemon
#      `daemonWait`: rclone as a mount helper logs in to every account, then
#      starts the daemon that serves the folder, which logs in again, and Mega
#      reads each account's whole file tree at login. Five accounts took 90 s
#      a login on 2026-12-02 (182 s for a mount): systemd's 90 s and rclone's
#      own 60 s wait for the daemon killed every mount, on both machines,
#      since 2026-11-22. The sync pairs wait 10 minutes for an idle drive.
#
# Use it:      import it in a host: imports = [ …/modules/system/mounts/cloud.nix ];
# Settings:    sections, disks and user, in the host file: matrix/helpers/cloud-helper.nix
#              works out the first two from the "rclone" list and the vault
{ config, pkgs, lib, ... }:

let
  cfg = config.services.cloud-mounts;
  mountPoint = disk: "/mnt/cloud-${disk}";
  # The files on the disk belong to the main user: its own uid where the host
  # sets one, else 1000, the first user's.
  uid = toString (if config.users.users.${cfg.user}.uid or null == null then 1000 else config.users.users.${cfg.user}.uid);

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
  # The same accounts the rclone app writes for the user.
  accounts = pkgs.writeText "rclone.conf" (lib.concatStringsSep "\n" (map render cfg.sections));

  # The shell function `cloud_write_conf <conf> <file>`: copies conf to file
  # (readable by its owner only), each plainPass password obscured as rclone
  # reads it. The rclone app has the same.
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

  configDir = "/var/lib/cloud-mounts";
  configService = "cloud-mounts-config";

  # How long a mount may take (5. above): the helper's login, then the
  # daemon's, which rclone waits `daemonWait` for.
  mountTimeout = "8min";
  daemonWait = "5m";
in
{
  options.services.cloud-mounts = {
    sections = lib.mkOption {
      type = lib.types.listOf section;
      default = [ ];
      description = ''
        The mounts' rclone.conf sections: each account, and each group's union.
        Set it in the host file, from matrix/helpers/cloud-helper.nix (its remotes).
      '';
    };

    disks = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        The sections to mount, each at /mnt/cloud-<title>.
        Set it in the host file, from matrix/helpers/cloud-helper.nix (its disks).
      '';
    };

    user = lib.mkOption {
      type = lib.types.str;
      description = "The user the files on the disks belong to: the machine's main user. Set it in the host file.";
    };
  };

  config = {
    assertions = map
      (disk: {
        assertion = lib.any (s: s.title == disk) cfg.sections;
        message = "services.cloud-mounts.disks: ${disk} is not one of the sections (services.cloud-mounts.sections).";
      })
      cfg.disks;

    environment.systemPackages = with pkgs; [ rclone ];
    programs.fuse.userAllowOther = true;

    systemd.tmpfiles.rules = map
      (disk: "d ${mountPoint disk} 0755 ${cfg.user} users -")
      cfg.disks;

    systemd.services.${configService} = {
      description = "Writes the rclone accounts the /mnt/cloud-* mounts read, where rclone can save its logins";
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      # Compared with the accounts it was copied from (kept next to it), so
      # an unchanged copy keeps the logins rclone saved into it.
      script = ''
        ${writeConf}
        install -d -m 0700 ${configDir}
        if ! cmp -s ${accounts} ${configDir}/accounts.conf; then
          cloud_write_conf ${accounts} ${configDir}/rclone.conf.new
          mv -f ${configDir}/rclone.conf.new ${configDir}/rclone.conf
          install -m 0600 ${accounts} ${configDir}/accounts.conf
        fi
      '';
      path = with pkgs; [ coreutils diffutils ];
    };

    systemd.mounts = map
      (disk: {
        what = "${disk}:";
        where = mountPoint disk;
        type = "rclone";
        options = "rw,_netdev,args2env,vfs-cache-mode=writes,daemon-wait=${daemonWait},config=${configDir}/rclone.conf,uid=${uid},gid=100,allow_other";
        requires = [ "${configService}.service" ];
        after = [ "${configService}.service" ];
        mountConfig.TimeoutSec = mountTimeout;
      })
      cfg.disks;

    systemd.automounts = map
      (disk: {
        where = mountPoint disk;
        wantedBy = [ "multi-user.target" ];
      })
      cfg.disks;
  };
}
