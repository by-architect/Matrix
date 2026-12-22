# cli-network — network tools: arp-scan, aria2, and SMB share mounting.
# Use it:      import it in a host's home-manager.users.<user>: imports = [ ../../profiles/home/cli-network.nix ];
{ config, pkgs, lib, ... }:
{
  config = {
    home.packages = with pkgs; [
      arp-scan
      aria2
      # Mounts SMB/CIFS (Windows) network shares.
      cifs-utils
    ];
  };
}
