# btrfs — keeps every btrfs filesystem balanced on its own.
#
# How it works:
#   1. Finds the btrfs filesystems in fileSystems (hardware-configuration.nix
#      included), one entry per disk however many subvolumes it mounts. A
#      host with none gets nothing.
#   2. Once a week, a low-priority job balances each of them in small steps:
#      first the data block groups at most 5% full, then 10%, 20%... up to
#      dataUsage's last step, and the same for metadata. A step moves only
#      the nearly empty groups, so it is quick and frees whole chunks back
#      to the disk, which keeps btrfs from saying "no space left" while df
#      still shows free space.
#   3. Skips a filesystem that is already balancing, and on a laptop waits
#      for the charger. The log says what each step moved:
#      journalctl -u matrix-btrfs-balance
#
# Use it:      import it in a host: imports = [ …/modules/system/hardware/common/btrfs.nix ];
{ config, pkgs, lib, ... }:

let
  cfg = config.hardware.btrfs.autoBalance;

  # One mount point per btrfs device: balance works on the whole filesystem,
  # so /, /home and /nix on the same disk are balanced once. The shortest
  # mount point is used (/ before /home).
  btrfsMounts = lib.attrValues (lib.foldl'
    (picked: fs:
      if picked ? ${fs.device} then picked
      else picked // { ${fs.device} = fs.mountPoint; })
    { }
    (lib.sort (a: b: lib.stringLength a.mountPoint < lib.stringLength b.mountPoint)
      (lib.filter (fs: fs.fsType == "btrfs") (lib.attrValues config.fileSystems))));

  steps = values: lib.concatMapStringsSep " " toString values;
in
{
  options.hardware.btrfs.autoBalance = {
    interval = lib.mkOption {
      type = lib.types.str;
      default = "weekly";
      example = "monthly";
      description = ''
        When the balance runs, as a systemd calendar time.

        A run that was missed (the machine was off) happens at the next
        boot.
      '';
    };

    dataUsage = lib.mkOption {
      type = lib.types.listOf (lib.types.ints.between 0 100);
      default = [ 5 10 20 30 50 ];
      description = ''
        The steps for data block groups: each balances the groups at most
        this full (percent).

        Small steps first, so most of the space comes back from the cheap
        ones. The last step is the most it ever moves; past 50 a run takes
        long and gains little.
      '';
    };

    metadataUsage = lib.mkOption {
      type = lib.types.listOf (lib.types.ints.between 0 100);
      default = [ 5 10 ];
      description = ''
        The steps for metadata block groups, the same way.

        Kept low: metadata wants some room to grow into, and balancing it
        hard does more harm than good.
      '';
    };
  };

  config = lib.mkIf (btrfsMounts != [ ]) {
    systemd.services.matrix-btrfs-balance = {
      description = "Balance the btrfs filesystems in small steps";
      path = [ pkgs.btrfs-progs pkgs.gnugrep ];
      # A laptop waits for the charger; a balance moves a lot of data.
      unitConfig.ConditionACPower = true;
      serviceConfig = {
        Type = "oneshot";
        Nice = 19;
        IOSchedulingClass = "idle";
      };
      script = ''
        for mount in ${lib.escapeShellArgs btrfsMounts}; do
          if ! btrfs balance status "$mount" | grep -q "No balance found"; then
            echo "$mount: a balance is already running; skipped"
            continue
          fi
          for usage in ${steps cfg.dataUsage}; do
            echo "$mount: data block groups at most $usage% full"
            btrfs balance start -dusage="$usage" "$mount" || echo "$mount: data step $usage failed"
          done
          for usage in ${steps cfg.metadataUsage}; do
            echo "$mount: metadata block groups at most $usage% full"
            btrfs balance start -musage="$usage" "$mount" || echo "$mount: metadata step $usage failed"
          done
          btrfs filesystem usage "$mount" | grep -E "Device (size|allocated|unallocated)|Free"
        done
      '';
    };

    systemd.timers.matrix-btrfs-balance = {
      description = "Balance the btrfs filesystems in small steps";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.interval;
        Persistent = true;
        RandomizedDelaySec = "1h";
      };
    };
  };
}
