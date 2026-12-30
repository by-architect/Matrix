# desktop — the system half of the Niri desktop.
#
# How it works:
#   1. Turns on Niri and the display server settings it needs.
#   2. Registers the terminal file picker as the "open file" dialog, with
#      the GTK dialog as a fallback if the picker cannot start.
#   3. Turns on gvfs, which file managers use for trash and network places.
#   4. Its user half (Niri settings, key binds, theme, tools) is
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
    programs.niri.enable = true;
    services.xserver.enable = true;
    services.gvfs.enable = true;

    # Keep Niri's GNOME screen sharing and GTK fallback. Only file dialogs
    # need a different backend.
    xdg.portal = lib.mkIf cfg.filePicker {
      extraPortals = [ pkgs.xdg-desktop-portal-termfilechooser ];
      config.niri."org.freedesktop.impl.portal.FileChooser" = [ "termfilechooser" "gtk" ];
    };
  };
}
