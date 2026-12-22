# desktop — the system half of the Hyprland desktop.
#
# How it works:
#   1. Turns on Hyprland (with XWayland for older X11 apps) and the display
#      server settings it needs.
#   2. Registers the terminal file picker as the "open file" dialog, with
#      the GTK dialog as a fallback if the picker cannot start.
#   3. Turns on gvfs, which file managers use for trash and network places.
#   4. Its user half (Hyprland settings, key binds, theme, tools) is
#      modules/home-manager/desktop/main, which the host imports in its user's
#      home-manager.users.
#
# Use it:      import it in a host: imports = [ …/modules/system/apps/desktop ];
#              the "open file" picker itself is the user's own import
#              (matrix/home/path-picker).
{ config, pkgs, lib, ... }:

let
  cfg = config.programs.desktop;
in
{
  options.programs.desktop = {
    filePicker = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Use the terminal file picker for "open file" dialogs.

        The user half is the path picker, matrix/home/path-picker (a host imports it).
        Off leaves the plain GTK dialog.
      '';
    };
  };

  config = {
    programs.hyprland = {
      enable = true;
      xwayland.enable = true;
    };
    services.xserver.enable = true;
    services.gvfs.enable = true;

    # xdg-desktop-portal picks a backend per dialog type from these lists, in
    # order, skipping any that is not running — so gtk after termfilechooser
    # is a real fallback. `common` and `hyprland` are set alike: the first
    # matching config file wins entirely, and which one is read depends on
    # XDG_CURRENT_DESKTOP (Hyprland sets "hyprland").
    xdg.portal = lib.mkIf cfg.filePicker {
      extraPortals = [ pkgs.xdg-desktop-portal-termfilechooser ];
      config =
        let
          routing = {
            default = [ "hyprland" "gtk" ];
            "org.freedesktop.impl.portal.FileChooser" = [ "termfilechooser" "gtk" ];
          };
        in
        {
          common = routing;
          hyprland = routing;
        };
    };
  };
}
