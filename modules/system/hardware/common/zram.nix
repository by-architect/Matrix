# zram — compressed swap in RAM, used before any swap on the disk.
#
# How it works:
#   1. Part of RAM becomes a compressed swap area. Memory that is not in use
#      (a build's idle heap, a browser tab in the background) shrinks to
#      about a third there instead of going to the disk, so swapping no
#      longer freezes the desktop.
#   2. It sits above every disk swap (a machine's partition or swap file,
#      set in its own hardware-configuration.nix), so the kernel fills it
#      first and the disk is the last resort.
#   3. Swapping is cheap now, so the kernel is told to prefer it
#      (swappiness 100) and to read one page at a time from it.
#   4. Before hibernating, zram is emptied onto the disk swap and switched
#      off, and after waking it comes back. Hibernating has to free half of
#      RAM to make the image; with zram on, everything it frees just moves
#      into zram, which is still RAM, so a busy machine failed with "Image
#      allocation is … pages short". With zram off it frees to the disk.
#
# Use it:      import it in a host: imports = [ …/modules/system/hardware/common/zram.nix ];
{ config, lib, pkgs, ... }:

let
  cfg = config.hardware.zram;

  # Every way of sleeping that writes a hibernation image.
  hibernateTargets = [ "hibernate.target" "hybrid-sleep.target" "suspend-then-hibernate.target" ];
  hibernateServices = [ "systemd-hibernate.service" "systemd-hybrid-sleep.service" "systemd-suspend-then-hibernate.service" ];

  zramOn = "${pkgs.gnugrep}/bin/grep -q '^/dev/zram0 ' /proc/swaps";
in
{
  options.hardware.zram = {
    memoryPercent = lib.mkOption {
      type = lib.types.ints.between 1 150;
      default = 50;
      description = ''
        How big the zram area may grow, as a percent of RAM.

        It holds data compressed (about 3:1 for a build's memory), so 50
        stores roughly 1.5 times the RAM's size and never takes more than
        half of it. Empty zram takes nothing.
      '';
    };
  };

  config = {
    zramSwap = {
      enable = true;
      algorithm = "zstd";
      inherit (cfg) memoryPercent;
      # Above every disk swap (those are 0 or below), so it fills first.
      priority = 100;
    };

    boot.kernel.sysctl = {
      # Swapping to zram costs little, so move idle memory there sooner and
      # keep more RAM for what is in use.
      "vm.swappiness" = lib.mkDefault 100;
      # zram has no seek time: read the one page that is needed, not 8.
      "vm.page-cluster" = lib.mkDefault 0;
    };

    # Empty zram onto the disk swap before the hibernation image is made.
    # swapoff reads its pages back, and what no longer fits in RAM goes to
    # the disk; that takes a while when zram is full, hence the long timeout.
    systemd.services.zram-hibernate-off = {
      description = "Move zram onto the disk swap before hibernating";
      wantedBy = hibernateTargets;
      before = hibernateServices;
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "10min";
      };
      script = ''
        if ${zramOn}; then
          ${pkgs.util-linux}/bin/swapoff /dev/zram0
        fi
      '';
    };

    # Turn it back on after waking, or after a hibernation that failed.
    systemd.services.zram-hibernate-on = {
      description = "Turn zram back on after hibernating";
      wantedBy = hibernateTargets;
      after = hibernateServices;
      serviceConfig.Type = "oneshot";
      script = ''
        if ! ${zramOn}; then
          ${pkgs.util-linux}/bin/swapon --priority ${toString config.zramSwap.priority} /dev/zram0
        fi
      '';
    };
  };
}
