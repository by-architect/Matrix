# The login programs and window rules shared by all three desktops.
{ config, lib, options }:
{
  browser =
    if lib.attrByPath [ "programs" "qutebrowser" "defaultBrowser" ] false config then {
      command = "qutebrowser";
      appId = "^(org[.]qutebrowser[.])?qutebrowser$";
    } else if lib.hasAttrByPath [ "programs" "zen" "package" ] options then {
      command = "zen-beta";
      # Umbriel rejects the inline (?i) flag accepted by Niri.
      appId = "^(app[.]zen_browser[.])?[Zz][Ee][Nn](-[Bb][Ee][Tt][Aa])?$";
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

  autostart = [
    "nm-applet --indicator"
    "blueman-applet"
    "sleep 2 && bluetoothctl power off"
    "awww-daemon"
    "sleep 1 && awww img ${lib.escapeShellArg "${config.xdg.configHome}/niri/wallpapers/dark.jpg"}"
    "wl-paste --type text --watch cliphist store"
    "wl-paste --type image --watch cliphist store"
  ];
}
