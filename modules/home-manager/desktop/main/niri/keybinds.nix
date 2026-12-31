# niri/keybinds — window, app, laptop and mouse shortcuts.
{ lib, config, pkgs, ... }:
let
  # Niri 26.04 watches optional includes, even when the file is absent.
  touchpadFile = "${config.xdg.configHome}/niri/touchpad-off.kdl";
  toggleTouchpad = pkgs.writeShellScript "toggle-touchpad" ''
    file=${lib.escapeShellArg touchpadFile}
    if [ -e "$file" ]; then
      ${pkgs.coreutils}/bin/rm -- "$file"
    else
      echo 'input { touchpad { off; }; }' > "$file"
    fi
  '';

  commands = import ../commands.nix { inherit config pkgs lib; };
  bind = key: binding:
    "${key}${lib.optionalString (!binding.repeat) " repeat=false"} { spawn-sh ${builtins.toJSON binding.command}; }";
in
{
  config.wayland.windowManager.niri.extraConfig = ''
    include optional=true ${builtins.toJSON touchpadFile}

    // Reserve Mod+Tab for chat. Mod+left/right drag moves/resizes by default.
    recent-windows {
        binds {
            Alt+Tab { next-window; }
            Alt+Shift+Tab { previous-window; }
        }
    }
    binds {
      Mod+Q repeat=false { close-window; }
      Mod+H repeat=false { toggle-window-floating; }
      Mod+G repeat=false { toggle-column-tabbed-display; }
      Mod+F repeat=false { fullscreen-window; }

      Ctrl+Alt+Delete { quit skip-confirmation=true; }
      Ctrl+Alt+Shift+Delete { spawn "poweroff"; }
      Mod+Delete { spawn "systemctl" "hibernate"; }

      // J/K navigate columns. H/L navigate workspaces. Shift moves the selection.
      Mod+Ctrl+J { focus-column-right; }
      Mod+Ctrl+K { focus-column-left; }
      Mod+Ctrl+H { focus-workspace-up; }
      Mod+Ctrl+L { focus-workspace-down; }
      Mod+Ctrl+Shift+J { move-column-right; }
      Mod+Ctrl+Shift+K { move-column-left; }
      Mod+Ctrl+Shift+H { move-window-to-workspace-up; }
      Mod+Ctrl+Shift+L { move-window-to-workspace-down; }

      ${lib.concatMapStringsSep "\n" (i: let
        key = if i == 10 then "0" else toString i;
      in ''
        Mod+${key} { focus-workspace "${toString i}"; }
        Mod+Shift+${key} { move-window-to-workspace "${toString i}"; }
      '') (lib.range 1 10)}

      ${lib.concatStringsSep "\n      " (lib.mapAttrsToList bind commands)}
      XF86TouchpadToggle repeat=false { spawn "${toggleTouchpad}"; }
    }
  '';
}
