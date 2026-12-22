# drive-automount-vm-test — the drive-automount module on a real systemd and
# kernel: a NixOS VM with an exFAT disk that the test unplugs and plugs back
# in, the way the USB backup drive drops off and comes back.
#
# What it checks:
#   1. Switching a host whose drive is mounted the usual way (as mjolnir's
#      is before this module) hands it over to the automount, which waits
#      with the strictexpire option on its placeholder, and nothing fails.
#   2. The first use mounts it, and it unmounts once idleTimeout passes.
#   3. storage-watch and a stat -f every 0.3 s do not keep it mounted, and
#      storage-watch logs it once, not at every mount.
#   4. A run's drive check (drive-lib.nix, as the sync and backup runners use
#      it) keeps it mounted until the run ends; without that, a quiet
#      stretch of the run lets it unmount.
#   5. With another process waiting for the unplugged disk, Syncthing folder
#      setup skips it and the backup check reports it missing immediately.
#      After it mounts, setup writes the marker and ignores on the disk.
#   6. Unplugged in the middle of a run, the remount helper (drive-recover),
#      started by the user through polkit, clears what is left; the
#      automount survives, and the helper mounts the disk once it is back.
#   7. The helper starts a stopped automount again.
#
# The VM test framework replaces fileSystems with its own list
# (mkVMOverride), which drops what modules add to it. So the disk is declared
# there with the options the module adds, and the check below makes sure the
# module really adds them.
#
# Run it:      tests/drive-automount-vm-test.sh   (needs KVM; a few minutes)
{ lib, hostPkgs, ... }:

let
  idleTimeout = "10s";
  automountOptions = [ "x-systemd.automount" "x-systemd.idle-timeout=${idleTimeout}" ];

  # What the module adds to a drive's options, outside a test VM.
  moduleOptions = (hostPkgs.nixos {
    imports = [ ../matrix/system/drive-automount ];
    boot.loader.grub.enable = false;
    fileSystems."/" = { device = "/dev/vda"; fsType = "ext4"; };
    fileSystems."/mnt/backup" = { device = "/dev/disk/by-label/BACKUPTEST"; fsType = "exfat"; };
    services.drive-automount = { drives = [ "/mnt/backup" ]; inherit idleTimeout; };
    system.stateVersion = "25.11";
  }).config.fileSystems."/mnt/backup".options;
  moduleChecked = lib.assertMsg (lib.all (o: lib.elem o moduleOptions) automountOptions)
    "drive-automount gives ${builtins.toJSON moduleOptions}, not ${builtins.toJSON automountOptions}";
in
{
  name = "drive-automount";

  nodes.machine = { pkgs, lib, ... }:
    let
      printer = import ../matrix/helpers/printer-helper.nix { inherit pkgs lib; };

      # The same activation step that runs during a Home Manager switch.
      setupFolders = pkgs.writeShellScriptBin "setup-folders" (''
        set -eu
        DRY_RUN_CMD=""
      '' + import ../matrix/home/syncthing/folders.nix {
        inherit pkgs lib;
        folders = [
          { name = "music"; path = "/mnt/backup/Music"; requireMount = "/mnt/backup"; ignore = [ "/incoming" ]; }
          { name = "local"; path = "/home/riley/Documents"; requireMount = ""; ignore = [ ]; }
        ];
      });

      # The sync and backup runners' drive checks, built the way they build
      # them (mkApp, extraLibs), with a command for each step the test takes.
      driveTest = printer.mkApp {
        name = "drive-test";
        description = "Run drive-lib.nix's checks by hand.";
        runtimeInputs = with pkgs; [ systemd ];
        extraLibs = [ (import ../matrix/home/sync-backup-manager/drive-lib.nix { }) ];
        text = ''
          drive_log() { printf 'LOG %s: %s\n' "$1" "$2"; }
          cmd="$1" mnt="$2"
          case "$cmd" in
            probe) rc=0; drive_probe "$mnt" || rc=$?; printf 'rc=%s fault=%s\n' "$rc" "$DRIVE_FAULT" ;;
            probe-and-sleep) drive_probe "$mnt" || true; echo probed; sleep "$3"; echo finished ;;
            guard-and-sleep) drive_guard "$mnt"; echo guarded; sleep "$3"; echo finished ;;
            flags) drive_rsync_flags "$mnt"; echo "''${DRIVE_RSYNC_FLAGS[*]}" ;;
          esac
        '';
      };
    in
    {
      # The host as it is before this module: the drive mounted the usual
      # way. The test switches to the specialisation below, the way
      # nixos-rebuild switch does on the real host.
      imports = [
        ../matrix/system/drive-recover
        ../matrix/system/storage-watch
      ];

      # The modules read the main user from the vault note matrix-host-<hostName>
      # (matrix/helpers/network-helper.nix), so the run needs the vault's copy.
      networking.hostName = "mjolnir";
      users.users.riley = { isNormalUser = true; uid = 1001; };

      # An id, so the test can unplug it (device_del) and plug it back in.
      virtualisation.emptyDiskImages = [{ size = 256; driveConfig.deviceExtraOpts.id = "usbdisk"; }];
      virtualisation.fileSystems."/mnt/backup" = {
        device = "/dev/disk/by-label/BACKUPTEST";
        fsType = "exfat";
        options = [ "nofail" "x-systemd.device-timeout=30" "uid=1001" "gid=100" "umask=022" ];
      };

      services.drive-recover = { drives = [ "/mnt/backup" ]; settleSeconds = 10; };
      services.storage-watch.intervalSeconds = 2;

      environment.systemPackages = [ pkgs.exfatprogs pkgs.jq driveTest setupFolders ];

      specialisation.automount.configuration = {
        imports = [ ../matrix/system/drive-automount ];
        services.drive-automount = { drives = [ "/mnt/backup" ]; inherit idleTimeout; };
        virtualisation.fileSystems."/mnt/backup".options = automountOptions;
      };
    };

  # The module check inside a value: at the top of the file it would ask for
  # hostPkgs before the test framework can give it.
  testScript = assert moduleChecked; ''
    import time

    MNT = "/mnt/backup"
    LINK = "/dev/disk/by-label/BACKUPTEST"
    HELPER = "matrix-drive-remount@mnt-backup.service"


    def user(cmd):
        return f"runuser -u riley -- {cmd}"


    def wait_unmounted(timeout=60):
        machine.wait_until_fails(f"findmnt --nocanonicalize -rn -t noautofs -M {MNT}", timeout=timeout)


    def unplug(dev_id):
        print(machine.send_monitor_command(f"device_del {dev_id}"))
        machine.wait_until_fails(f"test -e {LINK}", timeout=60)


    def plug_in(drive_id, dev_id):
        img = machine.state_dir / "empty0.qcow2"
        assert img.exists(), img
        print(machine.send_monitor_command(
            f"drive_add 0 if=none,id={drive_id},file={img},format=qcow2,werror=report"))
        # QEMU finishes an unplug only once the guest let go of the device.
        for _ in range(30):
            out = machine.send_monitor_command(
                f"device_add virtio-blk-pci,drive={drive_id},id={dev_id}")
            print(out)
            if "rror" not in out:
                break
            time.sleep(1)
        machine.wait_for_file(LINK)


    start_all()
    machine.wait_for_unit("multi-user.target")

    with subtest("switching a host whose drive is mounted the usual way"):
        machine.succeed("mkfs.exfat -L BACKUPTEST /dev/vdb")
        machine.succeed("udevadm trigger --action=change --settle /dev/vdb")
        machine.wait_for_file(LINK)
        machine.succeed("systemctl start mnt-backup.mount")
        machine.succeed(f"findmnt -rn -t exfat -M {MNT}")
        machine.fail(f"findmnt -rn -t autofs -M {MNT}")
        # Fails (exit 4) when a unit failed to start, like the automount
        # would over a drive still mounted.
        print(machine.succeed(
            "/run/current-system/specialisation/automount/bin/switch-to-configuration test 2>&1"))
        print(machine.succeed("journalctl -u 'matrix-drive-automount@*' -o cat"))
        machine.succeed("systemctl is-active mnt-backup.automount")
        machine.succeed(f"grep -E ' {MNT} autofs .*strictexpire' /proc/mounts")
        machine.fail(f"findmnt -rn -t noautofs -M {MNT}")

    with subtest("the first use mounts it, and it unmounts once idle"):
        machine.succeed(user(f"ls -A {MNT}"))
        machine.succeed(f"findmnt -rn -t exfat -M {MNT}")
        machine.succeed(user(f"touch {MNT}/hello"))
        flags = machine.succeed(user(f"drive-test flags {MNT}"))
        assert "--modify-window=1" in flags, flags
        t0 = time.monotonic()
        wait_unmounted(60)
        took = time.monotonic() - t0
        print(f"unmounted {took:.1f}s after the last use")
        assert 5 <= took <= 30, took

    with subtest("storage-watch and a stat -f loop do not keep it mounted"):
        # Like storage-watch, only while it is mounted: asking an idle one
        # would mount it.
        machine.succeed(
            "printf '%s\\n' 'while true; do findmnt --nocanonicalize -rn -t noautofs -M /mnt/backup >/dev/null"
            " && stat -f /mnt/backup >/dev/null; sleep 0.3 || exit 1; done' > /tmp/poller.sh"
        )
        machine.succeed(user(f"ls -A {MNT}"))
        machine.succeed("systemd-run --unit=poller --setenv=PATH=/run/current-system/sw/bin sh /tmp/poller.sh")
        wait_unmounted(60)
        machine.succeed("systemctl is-active poller")
        machine.succeed("systemctl stop poller")

    with subtest("storage-watch logs it once, not at every mount"):
        for _ in range(2):
            machine.succeed(user(f"ls -A {MNT}"))
            machine.sleep(5)
            wait_unmounted(60)
        # From the journal: its log file is in a folder under the user's home
        # that only a real host has.
        records = machine.succeed(
            f"journalctl -t matrix-storage-watch -o cat | grep -F '[name: {MNT}]' || true").strip()
        assert len(records.splitlines()) == 1, f"records for {MNT}:\n{records}"
        status = machine.succeed("storage-watch status")
        assert MNT in status, status

    with subtest("a run keeps it mounted until it ends"):
        machine.succeed(f"systemd-run --uid=riley --unit=run1 drive-test guard-and-sleep {MNT} 30")
        machine.wait_until_succeeds("journalctl -u run1 -o cat | grep -qx guarded", timeout=60)
        machine.sleep(20)
        machine.succeed(f"findmnt -rn -t exfat -M {MNT}")
        machine.wait_until_succeeds("journalctl -u run1 -o cat | grep -qx finished", timeout=60)
        wait_unmounted(60)

    with subtest("without the hold, a quiet stretch lets it unmount"):
        machine.succeed(f"systemd-run --uid=riley --unit=run0 drive-test probe-and-sleep {MNT} 40")
        machine.wait_until_succeeds("journalctl -u run0 -o cat | grep -qx probed", timeout=60)
        wait_unmounted(30)
        machine.succeed("systemctl stop run0 || true")

    with subtest("folder setup and backup checks do not wait for a pending mount"):
        unplug("usbdisk")
        # Make autofs block path lookups, as it does while fsck is running.
        machine.succeed(f"systemd-run --unit=waiting-for-disk /run/current-system/sw/bin/ls -A {MNT}")
        pending = "systemctl list-jobs --no-legend | grep -F mnt-backup.mount"
        machine.wait_until_succeeds(pending, timeout=5)
        machine.succeed(user("setup-folders"), timeout=5)
        machine.succeed("test -d /home/riley/Documents/.stfolder")
        t0 = time.monotonic()
        out = machine.succeed(user(f"drive-test probe {MNT}"))
        took = time.monotonic() - t0
        print(out)
        assert "rc=1" in out and "not plugged in" in out, out
        assert took < 5, took
        machine.succeed(pending)
        machine.succeed("systemctl is-active mnt-backup.automount")

    with subtest("plugged back in, setup writes to the mounted disk"):
        plug_in("usbdrive1", "usbdisk1")
        machine.wait_for_unit("mnt-backup.mount", timeout=35)
        machine.succeed(f"test ! -e {MNT}/Music")
        machine.succeed(user("setup-folders"))
        machine.succeed(f"test -d {MNT}/Music/.stfolder && grep -Fx /incoming {MNT}/Music/.stignore")
        wait_unmounted(60)

    with subtest("the next backup check mounts the idle drive"):
        out = machine.succeed(user(f"drive-test probe {MNT}"))
        assert "rc=0" in out, out
        machine.succeed(f"test -f {MNT}/hello")
        wait_unmounted(60)

    with subtest("unplugged mid-run: the helper clears it, and mounts it once it is back"):
        machine.succeed(f"systemd-run --uid=riley --unit=run2 drive-test guard-and-sleep {MNT} 300")
        machine.wait_until_succeeds("journalctl -u run2 -o cat | grep -qx guarded", timeout=60)
        unplug("usbdisk1")
        machine.fail(user(f"systemctl start {HELPER}"))
        print(machine.succeed(f"journalctl -u {HELPER} -o cat"))
        machine.fail(f"findmnt -rn -t noautofs -M {MNT}")
        machine.succeed("systemctl is-active mnt-backup.automount")
        plug_in("usbdrive2", "usbdisk2")
        machine.succeed(user(f"systemctl start {HELPER}"))
        machine.succeed(f"findmnt -rn -t exfat -M {MNT}")
        machine.succeed(f"test -f {MNT}/hello")
        machine.succeed("systemctl stop run2")
        wait_unmounted(60)

    with subtest("the helper starts a stopped automount again"):
        machine.succeed("systemctl stop mnt-backup.automount")
        machine.fail(f"findmnt -rn -M {MNT}")
        machine.succeed("setup-folders")
        machine.succeed(f"test ! -e {MNT}/Music")
        out = machine.succeed(user(f"drive-test probe {MNT}"))
        assert "rc=1" in out and "is not running" in out, out
        machine.succeed(user(f"systemctl start {HELPER}"))
        machine.succeed("systemctl is-active mnt-backup.automount")
        machine.succeed(f"findmnt -rn -t exfat -M {MNT}")
        wait_unmounted(60)
        machine.succeed(user(f"ls -A {MNT}"))
        machine.succeed(f"findmnt -rn -t exfat -M {MNT}")
  '';
}
