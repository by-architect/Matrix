# drive-automount — mounts an external drive only while something uses it.
#
# How it works:
#   1. The drive is not mounted at boot. Its folder holds a placeholder
#      (systemd automount): the first program that looks inside mounts the
#      drive, and waits while that happens.
#   2. Once nothing has used it for idleTimeout, it is unmounted again. Only
#      open files and folders count as use (the autofs "strictexpire"
#      option), so a monitor reading how full it is every minute does not
#      keep it mounted.
#   3. Syncs and backups (sync-backup-manager) keep it mounted for their
#      whole run, and check that its disk is connected before they touch it,
#      so an unplugged drive is reported at once instead of hanging the run.
#   4. While the placeholder is there, a write into the folder mounts the
#      drive or fails: it never lands on the root disk in its place.
#   5. The first mount after the disk is plugged in (or after a boot) waits
#      for its file system check, which on a big drive takes minutes. Later
#      mounts take a second.
#   6. Switching a host to this while the drive is mounted the usual way:
#      systemd will not start an automount over a mounted drive, so a small
#      step before it (matrix-drive-automount@) unmounts the drive first —
#      only when nothing uses it. If something does (a backup is running),
#      the drive stays as it is until the next boot or the next switch.
#
# Why: the drive is mounted only for the minutes a run needs it. A USB drop
# between runs then finds nothing mounted, and an exFAT drive is left clean.
#
# Use it:      import it in a host: imports = [ …/matrix/system/drive-automount ];
#              with its drives: services.drive-automount.drives = [ "/mnt/local-storage" ];
# Check it:    `matrix sync drives`, or systemctl status 'mnt-local\x2dstorage.automount'
{ config, pkgs, lib, utils, ... }:

let
  cfg = config.services.drive-automount;
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };

  # "/mnt/local-storage" -> "mnt-local\x2dstorage.automount", the unit
  # systemd-fstab-generator makes from the drive's fstab entry.
  automountUnit = drive: "${utils.escapeSystemdPath drive}.automount";

  # The step that makes way for it, one instance per drive.
  takeoverUnit = drive: "matrix-drive-automount@${utils.escapeSystemdPath drive}.service";

  optionsOf = drive: config.fileSystems.${drive}.options or [ ];

  takeover = printer.mkApp {
    name = "matrix-drive-automount";
    description = "Unmount a drive mounted the usual way, so its automount can take over.";
    usage = "matrix-drive-automount <mount point>";
    help = [{
      section = "Notes";
      items = [
        { action = "runs"; desc = "Before the drive's automount starts, as matrix-drive-automount@<drive>.service"; }
        { action = "in use"; desc = "A drive something uses is left mounted; its automount then waits for the next boot"; }
      ];
    }];
    # `hostname` is not on the tool's PATH, and the records would say "unknown".
    preamble = ''
      MATRIX_LOG_HOST="${config.networking.hostName}"
    '';
    text = ''
      say() {
        log_output --journal --tag matrix-drive-automount \
          --service drive-automount --command takeover --status "$1" --name "$MNT" --log "$2"
      }

      if help_wanted "$@"; then help_output "$@"; exit 0; fi
      MNT="''${1:-}"
      case "$MNT" in
        /*) : ;;
        *) help_output >&2; exit 2 ;;
      esac

      # Its automount is already there (the drive may be mounted on top of
      # it, which is how it should be), or nothing is mounted: nothing to do.
      if findmnt --nocanonicalize -rn -t autofs --mountpoint "$MNT" >/dev/null 2>&1 \
        || ! findmnt --nocanonicalize -rn --mountpoint "$MNT" >/dev/null 2>&1; then
        exit 0
      fi

      # Not lazily: an unmount that has to wait means something is using the
      # drive, and that is left alone.
      if umount "$MNT" 2>/dev/null; then
        say success "unmounted $MNT, which was mounted the usual way, so its automount can take over"
      else
        say warn "$MNT is in use, so it stays mounted the usual way; its automount takes over at the next boot (or switch)"
      fi
    '';
  };
in
{
  options.services.drive-automount = {
    drives = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "/mnt/local-storage" ];
      description = ''
        Mount points to mount only while they are used.

        Each must be a drive in fileSystems (usually from
        /etc/nixos/hardware-configuration.nix). Not for a drive a service
        keeps open all day (a Nextcloud data drive): it would never be idle,
        and every restart of that service would wait for it to mount.
      '';
    };

    idleTimeout = lib.mkOption {
      type = lib.types.str;
      default = "2min";
      example = "30s";
      description = ''
        How long a drive stays mounted after the last file on it is closed.

        A systemd time span. systemd looks every third of it, so the drive
        is unmounted between one and one and a third of this after the last
        use. A sync or backup keeps its drive mounted until it ends, however
        long that is.
      '';
    };
  };

  config = {
    # The drive must already be in fileSystems; otherwise NixOS stops with
    # "fileSystems.<drive>.fsType ... has no value defined" before these.
    assertions = lib.concatMap
      (drive: [
        {
          assertion = config.fileSystems ? ${drive};
          message = ''
            services.drive-automount.drives lists ${drive}, but it is not in
            fileSystems. Add it to /etc/nixos/hardware-configuration.nix (or
            fileSystems) first.
          '';
        }
        {
          # With noauto, systemd sets up neither the mount nor the automount
          # at boot, so the drive would never mount at all.
          assertion = !(builtins.elem "noauto" (optionsOf drive));
          message = ''
            services.drive-automount: ${drive} has the "noauto" mount option,
            which also keeps its automount from starting. Remove it.
          '';
        }
        {
          assertion = !(config.fileSystems.${drive}.neededForBoot or false);
          message = ''
            services.drive-automount: ${drive} is needed for boot, so it has
            to be mounted all the time.
          '';
        }
      ])
      cfg.drives;

    # What makes systemd-fstab-generator write a .automount unit next to the
    # .mount one, with the idle timeout in it. Added to the options from
    # hardware-configuration.nix, which stay as they are.
    fileSystems = lib.genAttrs cfg.drives (_: {
      options = [ "x-systemd.automount" "x-systemd.idle-timeout=${cfg.idleTimeout}" ];
    });

    # strictexpire: by default every lookup through the placeholder counts
    # as use, so anything that asks how full the drive is more often than
    # idleTimeout (storage-watch every minute, netdata every second) keeps it
    # mounted for good. With it, only open files and folders do. fstab has
    # no option for this, so it goes in a drop-in for the generated unit;
    # "asDropin" is what makes a file in /etc apply to a generated unit. The
    # takeover step comes with it, and runs first.
    systemd.units = lib.listToAttrs (map
      (drive: lib.nameValuePair (automountUnit drive) {
        overrideStrategy = "asDropin";
        text = ''
          [Unit]
          Wants=${takeoverUnit drive}
          After=${takeoverUnit drive}

          [Automount]
          ExtraOptions=strictexpire
        '';
      })
      cfg.drives);

    # %f is the instance turned back into its path. No default dependencies:
    # it runs before the automount, which comes before local-fs.target. At
    # boot nothing is mounted yet, and it ends at once.
    systemd.services."matrix-drive-automount@" = {
      description = "Make way for the automount of %f";
      unitConfig.DefaultDependencies = false;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${takeover}/bin/matrix-drive-automount %f";
        SyslogIdentifier = "matrix-drive-automount";
      };
    };
  };
}
