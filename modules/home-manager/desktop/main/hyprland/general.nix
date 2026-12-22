# hyprland/general — what Hyprland starts at login, its environment
# variables, and which windows float.
{ pkgs, config, lib, options, ... }:
let
  # The browser started on workspace 10 at login: qutebrowser when it is the
  # default browser (apps/qutebrowser), else Zen when its module is imported,
  # else none. Each is asked by an option of its own module, which a host may
  # not import.
  browser =
    if lib.attrByPath [ "programs" "qutebrowser" "defaultBrowser" ] false config then "qutebrowser"
    else if lib.hasAttrByPath [ "programs" "zen" "vpn" ] options then "zen-beta"
    else null;
in
{
  config = {
    wayland.windowManager.hyprland.settings = {
      "exec-once" = [
        "dbus-update-activation-environment --systemd WAYLAND_DISPLAY XDG_CURRENT_DESKTOP"
        "systemctl --user import-environment WAYLAND_DISPLAY XDG_CURRENT_DESKTOP"

        # Start these two directly: graphical-session.target, which would start
        # them, never activates here (Hyprland's systemd integration is off, and
        # systemd will not start that target by hand).
        "systemctl --user start hypridle.service"
        "systemctl --user start dms.service"

        # startup apps
        "nm-applet --indicator &"
        "blueman-applet &"
        "sleep 2 && bluetoothctl power off"
        "awww-daemon &" # wallpaper daemon
        "sleep 1 && awww img ~/.config/hypr/walpapers/dark.jpg"
        # "kdeconnectd &"   # KDE Connect: off, not used for now

        # clipboard manager
        "wl-paste --type text --watch cliphist store"
        "wl-paste --type image --watch cliphist store"
      ]
      # Auto-start applications on specific workspaces
      ++ lib.optional (browser != null) "[workspace 10 silent] sleep 6 && ${browser}";

      env = [
        "XCURSOR_SIZE,24"
        "HYPRCURSOR_SIZE,24"
        "HYPRCURSOR_THEME,Bibata-Modern-Ice"

        "EDITOR,vim" # default editor

        "GDK_BACKEND,wayland,x11,*"
        "QT_QPA_PLATFORM,wayland;xcb" # handles android emulator crash
        "CLUTTER_BACKEND,wayland"
        "XDG_CURRENT_DESKTOP,Hyprland"
        "XDG_SESSION_DESKTOP,Hyprland"
        "XDG_SESSION_TYPE,wayland"
        "QT_AUTO_SCREEN_SCALE_FACTOR,1"
        "QT_WAYLAND_DISABLE_WINDOWDECORATION,1"
        # qt6ct, because that is the one installed (desktop/main/default.nix).
        # Qt5 apps cannot use it and simply keep their default style.
        "QT_QPA_PLATFORMTHEME,qt6ct"
        "QT_QUICK_CONTROLS_STYLE,org.hyprland.style"

        # No GDK_SCALE or QT_SCALE_FACTOR, on purpose: GDK_SCALE=1 makes GTK
        # blurry at the laptop's 1.6 scale, and QT_SCALE_FACTOR=1 does nothing.

        # The Qt5 Wayland plugin for every app. Some nixpkgs Qt5 apps lack it
        # and fall back to blurry XWayland; this one path fixes them all.
        # (VLC stays blurry: it picks X11 whenever DISPLAY is set.)
        "QT_PLUGIN_PATH,${pkgs.libsForQt5.qtwayland.bin}/${pkgs.libsForQt5.qtbase.qtPluginPrefix}"

        # App Support
        "MOZ_ENABLE_WAYLAND,1" # auto
        "ELECTRON_OZONE_PLATFORM_HINT,auto" # auto selects Wayland if possible, X11 otherwise

        # Run SDL2 applications on Wayland.
        # Remove or set to x11 if games that provide older versions of SDL cause compatibility issues
        # "SDL_VIDEODRIVER,wayland"
      ];

      windowrule = [
        "match:class ^(qt5ct)$, float 1"
        "match:class ^(nwg-look)$, float 1"
        "match:class ^(org.kde.ark)$, float 1"
        "match:class ^(Signal)$, float 1" # Signal-Gtk
        "match:class ^(com.github.rafostar.Clapper)$, float 1" # Clapper-Gtk
        "match:class ^(app.drey.Warp)$, float 1" # Warp-Gtk
        "match:class ^(net.davidotek.pupgui2)$, float 1" # ProtonUp-Qt
        "match:class ^(yad)$, float 1" # Protontricks-Gtk
        "match:class ^(eog)$, float 1" # Imageviewer-Gtk
        "match:class ^(io.gitlab.theevilskeleton.Upscaler)$, float 1" # Upscaler-Gtk
        "match:class ^(pavucontrol)$, float 1"
        "match:class ^(blueman-manager)$, float 1"
        "match:class ^(nm-applet)$, float 1"
        "match:class ^(nm-connection-editor)$, float 1"
        "match:class ^(org.kde.polkit-kde-authentication-agent-1)$, float 1"
      ];

      misc = {
        disable_hyprland_logo = true;
        disable_splash_rendering = true;
      };
    };
  };
}
