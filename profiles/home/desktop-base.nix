# desktop-base — everyday desktop apps: files, browser, office, remote desktop.
# Use it:      import it in a host's home-manager.users.<user>: imports = [ ../../profiles/home/desktop-base.nix ];
{ config, pkgs, lib, ... }:
{
  config = {
    home.packages = with pkgs; [
      nautilus
      brave
      onlyoffice-desktopeditors
      # Used without a window (soffice) to turn documents into PDF.
      libreoffice
      teamviewer
    ];
  };
}
