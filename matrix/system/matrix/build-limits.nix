# The Nix client runs in pmc.slice. Local builders inherit the system
# daemon's cgroup, even when the client runs as root via nixos-rebuild.
{ lib, ... }:
{
  nix.settings = {
    max-jobs = lib.mkDefault 2;
    cores = lib.mkDefault 4;
  };
  nix.daemonIOSchedPriority = lib.mkDefault 7;
  systemd.services.nix-daemon.serviceConfig = {
    # Some builders ignore NIX_BUILD_CORES. Limit their combined CPU time.
    CPUQuota = lib.mkDefault "800%";
    Nice = lib.mkDefault 10;
    CPUWeight = lib.mkDefault 25;
    IOWeight = lib.mkDefault 25;
    MemoryHigh = lib.mkDefault "25%";
    MemoryMax = lib.mkDefault "40%";
    MemorySwapMax = lib.mkDefault "4G";
  };
}
