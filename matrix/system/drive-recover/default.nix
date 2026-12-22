# drive-recover — brings an external drive back when it stops answering.
#
# How it works:
#   1. A USB disk can stay mounted while every read and write fails with
#      "Input/output error": its connection dropped and came back. The sync
#      and backup runs (sync-backup-manager) probe their drive first and spot
#      the same error in rsync's and borg's output.
#   2. They run as the user and cannot remount it, so they start the root
#      helper matrix-drive-remount@<drive>.service. A polkit rule lets the
#      main user start it for the drives listed here, and for nothing else.
#   3. The helper unmounts the drive (lazily, if the failed run still holds
#      it), resets its USB connection when the disk does not answer reads,
#      waits for it to come back and mounts it again from its fstab entry,
#      after its file system check. The runs try this three times, then stop
#      with an error. On a drive mounted only while used (drive-automount)
#      it also starts the automount again when it had failed.
#   4. USB disks are kept out of autosuspend, the power saving that lets the
#      kernel switch the link off between runs — a common cause of the drop.
#
# Use it:      import it in a host: imports = [ …/matrix/system/drive-recover ];
#              with its drives: services.drive-recover.drives = [ "/mnt/local-storage" ];
# By hand:     sudo systemctl start 'matrix-drive-remount@mnt-local\x2dstorage.service'
#              (or `matrix sync drives --recover`, which needs no sudo)
{ config, pkgs, lib, utils, ... }:

let
  net = (import ../../helpers/network-helper.nix { }).forHost config.networking.hostName;   # every machine's address; net.self is this one
  cfg = config.services.drive-recover;
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };

  # "/mnt/local-storage" -> "matrix-drive-remount@mnt-local\x2dstorage.service",
  # the same name systemd-escape --path --template gives the runs.
  remountUnit = drive: "matrix-drive-remount@${utils.escapeSystemdPath drive}.service";

  helper = printer.mkApp {
    name = "matrix-drive-remount";
    description = "Unmount a drive that stopped answering and mount it again.";
    usage = "matrix-drive-remount <mount point> | --keep-awake";
    help = [
      {
        section = "Commands";
        items = [
          { action = "<mount point>"; desc = "Unmount, reset the USB link if the disk does not answer, mount again"; }
          { action = "--keep-awake"; desc = "Switch off USB autosuspend for every listed drive"; }
        ];
      }
      {
        section = "Notes";
        items = [
          { action = "drives"; desc = "Only ${lib.concatStringsSep ", " cfg.drives}; anything else is refused"; }
          { action = "runs as"; desc = "root, as matrix-drive-remount@<drive>.service; the user starts it through polkit"; }
        ];
      }
    ];
    # util-linux: findmnt, findfs, mount, umount, mountpoint; systemd:
    # systemctl, systemd-escape, udevadm.
    runtimeInputs = with pkgs; [ coreutils util-linux systemd ];
    # MATRIX_LOG_HOST: `hostname` is not on the tool's PATH, and the records
    # would say "unknown".
    preamble = ''
      MATRIX_LOG_HOST="${config.networking.hostName}"
      DRIVES=(${lib.escapeShellArgs cfg.drives})
      RESET_USB="${if cfg.resetUsb then "1" else "0"}"
      SETTLE_SECONDS="${toString cfg.settleSeconds}"
    '';
    text = import ./drive-recover-script.nix { };
  };
in
{
  options.services.drive-recover = {
    drives = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "/mnt/local-storage" ];
      description = ''
        Mount points the helper may unmount and mount again.

        Each must be a drive in fileSystems (usually from
        /etc/nixos/hardware-configuration.nix): it is mounted again from that
        entry. Sync pairs and backups whose requireMount names one of these
        are remounted when the drive stops answering; others only report it.
      '';
    };

    resetUsb = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Reset the drive's USB connection when the disk does not answer reads.

        Unplugging it in software (deauthorize, then authorize the USB
        device), which is what usually brings back a disk whose link got
        stuck. Only after it is unmounted.
      '';
    };

    settleSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60;
      description = ''
        How long to wait for the disk to show up again.

        After a USB reset, or when it is coming back by itself. A slow
        enclosure needs a while to spin up and announce itself.
      '';
    };

    usbAutosuspend = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Let the kernel power down idle USB disks.

        Off by default: autosuspend switches the link off between runs, and a
        slow external disk often comes back from it with I/O errors instead
        of its data. This applies to every USB disk on the machine.
      '';
    };
  };

  config = {
    assertions = map
      (drive: {
        assertion = config.fileSystems ? ${drive};
        message = ''
          services.drive-recover.drives lists ${drive}, but it is not
          in fileSystems, so there is no entry to mount it again from. Add it
          to /etc/nixos/hardware-configuration.nix (or fileSystems) first.
        '';
      })
      cfg.drives;

    environment.systemPackages = [ helper ];

    # What the runs read to know which drives can be remounted here, so they
    # do not ask for a remount polkit would refuse (drive-lib.nix).
    environment.etc."matrix/drive-recover.json".text = builtins.toJSON {
      inherit (cfg) drives;
    };

    # One instance per drive: %f is the instance turned back into its path.
    # Started on demand only — by a run that found its drive broken, or by
    # `matrix sync drives --recover`.
    systemd.services."matrix-drive-remount@" = {
      description = "Remount %f after it stopped answering";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${helper}/bin/matrix-drive-remount %f";
        SyslogIdentifier = "matrix-drive-remount";
        # Unmounting, a USB reset, the disk spinning up again, its file system
        # check (over three minutes on a 1 TB exFAT drive) and the mount:
        # minutes, never an hour. drive-lib.nix waits a little longer.
        TimeoutStartSec = "20min";
      };
    };

    # A drive that re-appears (a reset, or replugged by hand) is handled by
    # the udev rule below; this is for the boot, and for the first switch
    # after turning this on, when the disk is already there.
    systemd.services.matrix-drive-keep-awake = lib.mkIf (!cfg.usbAutosuspend) {
      description = "Keep the USB link of ${lib.concatStringsSep ", " cfg.drives} powered";
      wantedBy = [ "multi-user.target" ];
      after = [ "local-fs.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${helper}/bin/matrix-drive-remount --keep-awake";
        SyslogIdentifier = "matrix-drive-remount";
      };
    };

    # Every USB storage interface (class 08) keeps its device's link powered.
    # The power switch belongs to the USB device, the parent of the
    # interface, which a udev rule can only reach by path.
    services.udev.extraRules = lib.mkIf (!cfg.usbAutosuspend) ''
      ACTION=="add", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_interface", ATTR{bInterfaceClass}=="08", RUN+="${pkgs.bash}/bin/sh -c 'echo on > /sys%p/../power/control'"
    '';

    # The runs are the user's own units, so they reach the system manager
    # through polkit. Scoped to the main user and to these instances only:
    # starting them is all the runs need, and the helper refuses any path it
    # was not given anyway.
    security.polkit.enable = true;
    security.polkit.extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (action.id != "org.freedesktop.systemd1.manage-units") return undefined;
        if (subject.user != ${builtins.toJSON net.self.user}) return undefined;
        var units = ${builtins.toJSON (map remountUnit cfg.drives)};
        if (units.indexOf(action.lookup("unit")) < 0) return undefined;
        var verb = action.lookup("verb");
        if (verb == "start" || verb == "restart") return polkit.Result.YES;
        return undefined;
      });
    '';
  };
}
