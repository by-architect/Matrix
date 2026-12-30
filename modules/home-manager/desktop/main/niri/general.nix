# Niri session apps and floating windows.
{ pkgs, config, lib, options, ... }:
let
  browser =
    if lib.attrByPath [ "programs" "qutebrowser" "defaultBrowser" ] false config then {
      command = "qutebrowser";
      appId = "^(org[.]qutebrowser[.])?qutebrowser$";
    } else if lib.hasAttrByPath [ "programs" "zen" "vpn" ] options then {
      command = "zen-beta";
      appId = "(?i)^(zen(-beta)?|app[.]zen_browser[.]zen)$";
    } else null;

  floatingApps = [
    "qt5ct"
    "nwg-look"
    "org.kde.ark"
    "Signal"
    "com.github.rafostar.Clapper"
    "app.drey.Warp"
    "net.davidotek.pupgui2"
    "yad"
    "eog"
    "io.gitlab.theevilskeleton.Upscaler"
    "pavucontrol"
    "blueman-manager"
    "nm-applet"
    "nm-connection-editor"
    "org.kde.polkit-kde-authentication-agent-1"
  ];
in
{
  # niri-session imports the login environment for services too, including
  # apps launched by DankMaterialShell. Leave fractional scaling to Wayland.
  home.sessionVariables = {
    EDITOR = "vim";
    GDK_BACKEND = "wayland,x11,*";
    QT_QPA_PLATFORM = "wayland;xcb";
    CLUTTER_BACKEND = "wayland";
    QT_AUTO_SCREEN_SCALE_FACTOR = "1";
    QT_WAYLAND_DISABLE_WINDOWDECORATION = "1";
    QT_QPA_PLATFORMTHEME = "qt6ct";
    QT_PLUGIN_PATH = "${pkgs.libsForQt5.qtwayland.bin}/${pkgs.libsForQt5.qtbase.qtPluginPrefix}";
    MOZ_ENABLE_WAYLAND = "1";
    ELECTRON_OZONE_PLATFORM_HINT = "auto";
  };

  wayland.windowManager.niri = {
    settings = {
      hotkey-overlay.skip-at-startup = { };
      cursor = { xcursor-theme = "Bibata-Modern-Ice"; xcursor-size = 24; };
    };

    # The session starts graphical services through systemd. These commands
    # only run at login, including when a touchpad change reloads the config.
    extraConfig = ''
      spawn-at-startup "nm-applet" "--indicator"
      spawn-at-startup "blueman-applet"
      spawn-sh-at-startup "sleep 2 && bluetoothctl power off"
      spawn-at-startup "awww-daemon"
      spawn-sh-at-startup "sleep 1 && awww img '${config.xdg.configHome}/niri/wallpapers/dark.jpg'"
      spawn-at-startup "wl-paste" "--type" "text" "--watch" "cliphist" "store"
      spawn-at-startup "wl-paste" "--type" "image" "--watch" "cliphist" "store"

      window-rule {
          ${lib.concatMapStringsSep "\n    " (app: ''match app-id=${builtins.toJSON ("^" + lib.escapeRegex app + "$")}'') floatingApps}
          open-floating true
      }
      ${lib.optionalString (browser != null) ''
        spawn-sh-at-startup "sleep 6 && ${browser.command}"
        window-rule {
            match at-startup=true app-id="${browser.appId}"
            open-on-workspace "10"
            open-focused false
        }
      ''}
    '';
  };
}
