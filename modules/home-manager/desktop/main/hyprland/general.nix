# hyprland/general — what Hyprland starts at login, its environment
# variables, and which windows float.
{ pkgs, config, lib, options, ... }:
let
  # Start the default browser on workspace 10 when its module is imported.
  browser =
    if lib.attrByPath [ "programs" "qutebrowser" "defaultBrowser" ] false config then "qutebrowser"
    else if lib.hasAttrByPath [ "programs" "zen" "vpn" ] options then "zen-beta"
    else null;
in
{
  config.wayland.windowManager.hyprland = {
    # hyprland.start runs once per session. A config reload must not launch
    # another copy of the applets, browser or clipboard watchers.
    extraConfig = ''
      hl.on("hyprland.start", function()
        -- Import the display before starting the services. This session
        -- runs without Home Manager's hyprland-session.target.
        local vars = "WAYLAND_DISPLAY XDG_CURRENT_DESKTOP HYPRLAND_INSTANCE_SIGNATURE"
        hl.exec_cmd("dbus-update-activation-environment --systemd " .. vars ..
                    " || systemctl --user import-environment " .. vars ..
                    " ; systemctl --user start hypridle.service dms.service")

        hl.exec_cmd("nm-applet --indicator")
        hl.exec_cmd("blueman-applet")
        hl.exec_cmd("sleep 2 && bluetoothctl power off")
        hl.exec_cmd("awww-daemon")
        hl.exec_cmd("sleep 1 && awww img ~/.config/hypr/walpapers/dark.jpg")
        hl.exec_cmd("wl-paste --type text --watch cliphist store")
        hl.exec_cmd("wl-paste --type image --watch cliphist store")
        ${lib.optionalString (browser != null) ''
          -- Apply the workspace rule to the browser after the delay.
          hl.timer(function()
            hl.exec_cmd("${browser}", { workspace = "10 silent" })
          end, { timeout = 6000, type = "oneshot" })
        ''}
      end)
    '';

    settings = {
      env = lib.mapAttrsToList (name: value: { _args = [ name value ]; }) {
        XCURSOR_SIZE = "24";
        HYPRCURSOR_SIZE = "24";
        HYPRCURSOR_THEME = "Bibata-Modern-Ice";
        EDITOR = "vim";
        GDK_BACKEND = "wayland,x11,*";
        QT_QPA_PLATFORM = "wayland;xcb"; # handles Android emulator crash
        CLUTTER_BACKEND = "wayland";
        XDG_CURRENT_DESKTOP = "Hyprland";
        XDG_SESSION_DESKTOP = "Hyprland";
        XDG_SESSION_TYPE = "wayland";
        QT_AUTO_SCREEN_SCALE_FACTOR = "1";
        QT_WAYLAND_DISABLE_WINDOWDECORATION = "1";
        QT_QPA_PLATFORMTHEME = "qt6ct";
        QT_QUICK_CONTROLS_STYLE = "org.hyprland.style";

        # Leave GDK_SCALE and QT_SCALE_FACTOR unset for fractional scaling.
        # Supply Qt5's Wayland plugin to apps that would fall back to XWayland.
        QT_PLUGIN_PATH = "${pkgs.libsForQt5.qtwayland.bin}/${pkgs.libsForQt5.qtbase.qtPluginPrefix}";
        MOZ_ENABLE_WAYLAND = "1";
        ELECTRON_OZONE_PLATFORM_HINT = "auto";
      };

      window_rule = map (class: {
        match.class = "^(${lib.escapeRegex class})$";
        float = true;
      }) [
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

      config.misc = {
        disable_hyprland_logo = true;
        disable_splash_rendering = true;
      };
    };
  };
}
