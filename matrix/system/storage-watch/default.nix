# storage-watch — logs how full every physical disk is, and warns when one
# runs low.
#
# How it works:
#   1. Every minute it reads the free space and free inodes of every mounted
#      filesystem on a real disk: nvme, sd, mmc, and LUKS, LVM or RAID on
#      them. Not tmpfs, loop, zram, network or FUSE mounts. A disk mounted in
#      several places (btrfs subvolumes, /nix/store) counts once, and a USB
#      disk is watched from the moment it is mounted. A drive mounted only
#      while used (drive-automount) is measured while it is mounted, never
#      mounted for it, and not logged as new each time it comes back.
#   2. 90% used is low (a warn record), 95% almost full (fail). A disk is
#      logged when it is first seen, when its level changes, every 6 hours
#      while it stays low, and once a day while it is fine, so the log is also
#      a history of how full each disk was.
#   3. Records are the shared log format, in the journal (-t
#      matrix-storage-watch) and in logPath: `matrix log storage` shows every
#      machine's, `--error` only the low ones. On a desktop, each new warning
#      from any machine also shows as a popup (notify).
#   4. `storage-watch status` shows every disk right now; `matrix health
#      check-system` lists them too.
#
# Use it:      import it in a host: imports = [ …/matrix/system/storage-watch ];
# Read it:     matrix log storage
{ config, pkgs, lib, ... }:

let
  net = (import ../../helpers/network-helper.nix { }).forHost config.networking.hostName;   # every machine's address; net.self is this one
  cfg = config.services.storage-watch;
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };

  hostName = config.networking.hostName;
  user = net.self.user;
  home = net.self.home;
  logDir = builtins.dirOf cfg.logPath;

  excludeFile = pkgs.writeText "storage-watch-exclude.json" (builtins.toJSON cfg.exclude);

  storageWatch = printer.mkApp {
    name = "storage-watch";
    description = "How full every physical disk is; a low one is logged as a warning.";
    usage = "storage-watch <command>";
    help = [
      {
        section = "Commands";
        items = [
          { action = "status"; desc = "Every physical disk now: used, free, size, and whether that is low"; }
          { action = "watch"; desc = "Check every disk and log what changes (the matrix-storage-watch service runs this)"; }
        ];
      }
      {
        section = "Options";
        items = [
          { action = "--json"; desc = "status as a JSON array"; }
          { action = "-h, --help"; desc = "Show this help"; }
        ];
      }
      {
        section = "Notes";
        items = [
          { action = "levels"; desc = "low (warn) at ${toString cfg.warnPercent}% used, almost full (fail) at ${toString cfg.failPercent}%; inodes count too"; }
          { action = "which disks"; desc = "Mounted filesystems on a real disk, once each; not tmpfs, loop, zram, network or FUSE"; }
          { action = "the log"; desc = "matrix log storage (every machine); --error for the low ones only"; }
        ];
      }
    ];
    paths = [
      { name = "log"; path = cfg.logPath; desc = "Every record, one JSON line each (the journal has them too)"; }
    ];
    # findmnt and lsblk (util-linux), stat and timeout (coreutils) and jq
    # come with mkApp; awk picks the disks out of lsblk.
    runtimeInputs = with pkgs; [ gawk ];
    # The _OVERRIDE forms let the script be tried against a scratch log and
    # a made-up mount table without a rebuild.
    preamble = ''
      WARN_PERCENT=${toString cfg.warnPercent}
      FAIL_PERCENT=${toString cfg.failPercent}
      INTERVAL=${toString cfg.intervalSeconds}
      REMIND_SECONDS=${toString (cfg.remindHours * 3600)}
      REPORT_SECONDS=${toString (cfg.reportHours * 3600)}
      EXCLUDE_FILE=${excludeFile}
      MATRIX_LOG_HOST="${hostName}"
      MATRIX_LOG_FILE="''${STORAGE_WATCH_LOG_OVERRIDE:-${cfg.logPath}}"
    '';
    text = import ./storage-watch-script.nix { };
  };
in
{
  options.services.storage-watch = {
    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      internal = true;
      description = "The built storage-watch command.";
    };

    warnPercent = lib.mkOption {
      type = lib.types.ints.between 1 100;
      default = 90;
      description = ''
        How full a disk is, in percent used, when it counts as low.

        Its records then say `warn`. Inodes count the same way: a disk out of
        inodes cannot take a new file however much space it has left.
      '';
    };

    failPercent = lib.mkOption {
      type = lib.types.ints.between 1 100;
      default = 95;
      description = ''
        How full a disk is, in percent used, when it counts as almost full.

        Its records then say `fail`, and `matrix health check-system` fails
        on it.
      '';
    };

    intervalSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60;
      description = ''
        Seconds between two looks at every disk.

        A look reads a few numbers per disk and writes nothing unless
        something changed, so it is cheap; a disk filling fast is still
        caught within a minute.
      '';
    };

    remindHours = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 6;
      description = ''
        Hours between two records about a disk that stays low.

        So a warning missed once comes back, as a popup too. 0 logs a low
        disk only when its level changes.
      '';
    };

    reportHours = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 24;
      description = ''
        Hours between two records about a disk that is fine.

        They keep a history of how full each disk was. 0 logs a disk that is
        fine only when it is first seen and when it has room again.
      '';
    };

    exclude = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "/mnt/archive" "/dev/sdc1" ];
      description = ''
        Disks to leave alone, by mount point or by device.

        For a disk that is meant to be full, like an archive drive. A disk
        is skipped when any of its mount points is listed.
      '';
    };

    logPath = lib.mkOption {
      type = lib.types.str;
      default = "${home}/.local/share/matrix/${hostName}-storage_watch.json";
      defaultText = lib.literalExpression
        ''"''${homeDirectory}/.local/share/matrix/''${hostName}-storage_watch.json"'';
      description = ''
        Where every record is also written, one JSON line each.

        The journal has the same records, and is what `matrix log storage`
        reads. This file outlives the journal's retention, and is what
        log-reporter can follow to send the warnings to a Matrix room.
      '';
    };

    notify = lib.mkOption {
      type = lib.types.bool;
      default = config.programs ? desktop;
      defaultText = lib.literalExpression "true where the host imports the desktop (modules/system/apps/desktop)";
      description = ''
        Show a desktop popup for each new low-disk record, from any machine.

        A user service follows `matrix log storage --watch --error --notify`.
        Needs a desktop and the matrix module.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = cfg.warnPercent <= cfg.failPercent;
        message = ''
          services.storage-watch: warnPercent (${toString cfg.warnPercent}) must not be
          above failPercent (${toString cfg.failPercent}).
        '';
      }
    ];

    services.storage-watch.package = storageWatch;
    environment.systemPackages = [ storageWatch ];

    systemd.tmpfiles.rules = [
      "d ${logDir} 0755 ${user} users -"
    ];

    systemd.services.matrix-storage-watch = {
      description = "storage-watch: log how full every physical disk is";
      wantedBy = [ "multi-user.target" ];
      after = [ "local-fs.target" "systemd-tmpfiles-setup.service" ];
      unitConfig.RequiresMountsFor = [ logDir ];
      serviceConfig = {
        Type = "simple";
        ExecStart = "${storageWatch}/bin/storage-watch watch";
        SyslogIdentifier = "matrix-storage-watch";   # journalctl -t matrix-storage-watch
        # Asking how full a disk is needs no privileges, and the log is the
        # user's, like every log under ~/.local/share/matrix. No private
        # mount namespace either (ProtectSystem and the like): it would add
        # mounts of its own to the table this reads.
        User = user;
        Group = "users";
        NoNewPrivileges = true;
        Restart = "always";
        RestartSec = "30s";
      };
    };

    # The popups (notify). `matrix log` reads every machine over SSH, so a
    # disk running low on mjolnir shows here too. Started with the user's
    # manager and only ordered after the desktop: graphical-session.target
    # never activates here (see desktop/main/hyprland/general.nix).
    systemd.user.services.matrix-storage-notify = lib.mkIf (cfg.notify && config.services ? matrix) {
      description = "Desktop popups when a disk on any machine runs low";
      after = [ "graphical-session.target" ];
      wantedBy = [ "default.target" ];
      unitConfig.ConditionUser = user;
      serviceConfig = {
        # --watch: a live tail, else it would print the history and exit.
        # --error: only the low disks, not the daily reports.
        ExecStart = "/run/current-system/sw/bin/matrix log storage --watch --error --notify";
        Restart = "always";
        RestartSec = 30;
      };
    };
  };
}
