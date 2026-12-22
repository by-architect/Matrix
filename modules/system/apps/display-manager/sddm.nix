# sddm — the SDDM graphical login screen.
#
# Use it:      import it in a host: imports = [ …/modules/system/apps/display-manager/sddm.nix ];
{ config, system, pkgs, lib, ... }:

let
  cfg = config.programs.sddm;
in
{

  config = {
    services.displayManager.sddm.enable = true;
  };
}
