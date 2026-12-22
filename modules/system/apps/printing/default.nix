# printing — printing with CUPS, and finding printers on the local network.
#
# Adds drivers for many printers (gutenprint, hplip, splix) and the
# system-config-printer app to set printers up.
#
# Use it:      import it in a host: imports = [ …/modules/system/apps/printing ];
{ config, lib, pkgs, ... }:

let
  cfg = config.programs.printing;
in
{

  config = {
    services.printing = {
      enable = true;
      drivers = with pkgs; [
        gutenprint
        hplip
        splix
      ];
    };

    # Network/mDNS printer discovery (auto-detect printers on the LAN)
    services.avahi = {
      enable = true;
      nssmdns4 = true;
      openFirewall = true;
    };

    environment.systemPackages = with pkgs; [
      system-config-printer
    ];
  };
}
