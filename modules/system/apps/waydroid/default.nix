# waydroid — runs Android apps in a container (Waydroid).
#
# Use it:      import it in a host: imports = [ …/modules/system/apps/waydroid ];
{ lib, config, pkgs, ... }:

let
  cfg = config.programs.waydroid;
in
{

  config = {
    virtualisation.waydroid.enable = true;

    # Start waydroid-container service on boot
    # systemd.services.waydroid-container.wantedBy = [ "multi-user.target" ];
  };
}
