# autologin — logs the main user straight into Hyprland at boot.
#
# How it works:
#   1. greetd starts Hyprland for the main user once, at boot, with no password.
#   2. After logout, F3 in tuigreet lists the installed Wayland sessions.
#
# Use it:      import it in a host: imports = [ …/modules/system/apps/display-manager/autologin.nix ];
# Settings:    user (the machine's main user), in the host file
{ config, system, pkgs, lib, ... }:
let
  cfg = config.programs.autologin;
  userName = cfg.user;
  sessions = "${config.services.displayManager.sessionData.desktops}/share/wayland-sessions";
  session = "${config.programs.hyprland.package}/bin/start-hyprland";
in
{
  options.programs.autologin.user = lib.mkOption {
    type = lib.types.str;
    description = "The user logged straight into Hyprland at boot: the machine's main user.";
  };

  config = {
    # greetd is the display manager here; keep LightDM off.
    services.xserver.displayManager.lightdm.enable = lib.mkDefault false;

    services.greetd = {
      enable = true;
      settings = {
        default_session = {
          command = "${pkgs.tuigreet}/bin/tuigreet --time --remember --sessions ${sessions} --cmd ${session}";
          user = "greeter";
        };
        initial_session = {
          command = session;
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
