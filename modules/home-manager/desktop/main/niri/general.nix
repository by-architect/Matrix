# Niri session apps and floating windows.
{ config, lib, options, ... }:
let
  inherit (import ../session.nix { inherit config lib options; }) browser floatingApps autostart;
in
{
  wayland.windowManager.niri = {
    settings = {
      hotkey-overlay.skip-at-startup = { };
      cursor = { xcursor-theme = "Bibata-Modern-Ice"; xcursor-size = 24; };
    };

    # The session starts graphical services through systemd. These commands
    # only run at login, including when a touchpad change reloads the config.
    extraConfig = ''
      ${lib.concatMapStringsSep "\n" (cmd: "spawn-sh-at-startup ${builtins.toJSON cmd}") autostart}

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
