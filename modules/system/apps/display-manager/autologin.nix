# autologin — logs the main user straight into Niri at boot.
#
# How it works:
#   1. greetd starts Niri for the main user once, at boot, with no password.
#   2. After a logout, the text login screen (tuigreet) asks who to log in.
#
# Use it:      import it in a host: imports = [ …/modules/system/apps/display-manager/autologin.nix ];
# Settings:    user (the machine's main user), in the host file
{ config, system, pkgs, lib, ... }:
let
  cfg = config.programs.autologin;
  userName = cfg.user;
in
{
  options.programs.autologin.user = lib.mkOption {
    type = lib.types.str;
    description = "The user logged straight into Niri at boot: the machine's main user.";
  };

  config = {
    # greetd is the display manager here; keep LightDM off.
    services.xserver.displayManager.lightdm.enable = lib.mkDefault false;

    services.greetd = {
      enable = true;
      settings = {
        default_session = {
          command = "${pkgs.tuigreet}/bin/tuigreet --time --remember --cmd ${pkgs.niri}/bin/niri-session";
          user = "greeter";
        };
        initial_session = {
          command = "${pkgs.niri}/bin/niri-session";
          user = userName;
        };
      };
    };

    # Configure greetd service
    systemd.services.greetd.serviceConfig = {
      Type = "idle";
      StandardInput = "tty";
      StandardOutput = "tty";
      StandardError = "journal";
      TTYReset = true;
      TTYVHangup = true;
      TTYVTDisallocate = true;
    };
  };
}
