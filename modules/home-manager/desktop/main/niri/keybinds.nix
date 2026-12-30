# niri/keybinds — window, app, laptop and mouse shortcuts.
{ lib, config, pkgs, ... }:
let
  inherit (config.programs.desktop) phone;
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

  # Nixup's SSH user can run Android commands with su. Stream 3 is media,
  # even while the phone is idle or a call is in progress.
  phoneCommand = command: lib.escapeShellArgs [
    "ssh" "-n" "-o" "BatchMode=yes" "-o" "ConnectTimeout=3"
    "-p" (toString phone.sshPort) "--" "${phone.user}@${phone.address}"
    "su -c '${command}'"
  ];
  phoneVolume = direction:
    phoneCommand "cmd media_session volume --stream 3 --adj ${direction} --show";

  playerVolume = pkgs.writeShellApplication {
    name = "player-volume";
    runtimeInputs = with pkgs; [ jq pipewire playerctl wireplumber ]
      ++ lib.optional (config.programs.dank-material-shell.enable or false)
        config.programs.dank-material-shell.package;
    text = builtins.readFile ./player-volume.sh;
  };
in
{
  # Set in the host file from the vault.
  options.programs.desktop.phone = {
    user = lib.mkOption {
      type = lib.types.str;
      description = "Phone login for Shift + Volume over SSH. This user needs access to su.";
    };
    address = lib.mkOption {
      type = lib.types.str;
      example = "100.64.0.2";
      description = "The phone's Tailscale address.";
    };
    sshPort = lib.mkOption {
      type = lib.types.port;
      example = 2422;
      description = "The port the phone's SSH server listens on.";
    };
  };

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

      // Apps
      Mod+T repeat=false { spawn-sh "ghostty"; }
      Mod+E repeat=false { spawn-sh "matrix-path-opener"; }
      Mod+Shift+E repeat=false { spawn-sh "nautilus"; }
      Mod+Ctrl+1 repeat=false { spawn-sh "obsidian"; }
      Mod+Ctrl+2 repeat=false { spawn-sh "virt-manager"; }
      Mod+Ctrl+3 repeat=false { spawn-sh "signal-desktop"; }
      Mod+Ctrl+4 repeat=false { spawn-sh "zapzap"; }

      // Shell
      Mod+Shift+K repeat=false { spawn-sh "dms ipc call notificationLine recall"; }
      Mod+Shift+J repeat=false { spawn-sh "dms ipc call notificationLine dismiss"; }
      Mod+Shift+O repeat=false { spawn-sh "dms ipc call notificationLine dismissOldest"; }
      Mod+Shift+C repeat=false { spawn-sh "dms ipc call notificationLine clear"; }
      Mod+Shift+P repeat=false { spawn-sh "dms ipc call notificationLine clearAll"; }
      Mod+N repeat=false { spawn-sh "dms ipc call notificationPanel toggle"; }

      // Apps
      Mod+B repeat=false { spawn-sh "ghostty -e matrix monitor"; }

      // Shell
      Mod+I repeat=false { spawn-sh "dms ipc call mediaPanel toggle"; }
      Mod+M repeat=false { spawn-sh "dms ipc call controlPanel toggle"; }
      Mod+W repeat=false { spawn-sh "dms ipc call quickNotes toggle"; }
      Mod+odiaeresis repeat=false { spawn-sh "dms ipc call processPanel toggle"; }
      Mod+ccedilla repeat=false { spawn-sh "dms ipc call wallpaperSearch toggle"; }
      Mod+L repeat=false { spawn-sh "dms ipc call lock lock"; }
      Mod+D repeat=false { spawn-sh "dms ipc call dash toggle"; }
      Mod+O repeat=false { spawn-sh "dms ipc call launcher toggle"; }
      Mod+P repeat=false { spawn-sh "dms ipc call clipboard toggle"; }
      Mod+S repeat=false { spawn-sh "dms ipc call settings toggle"; }
      Mod+A repeat=false { spawn-sh "dms ipc call translate toggle"; }
      Mod+tab repeat=false { spawn-sh "dms ipc call chat next"; }
      Mod+Shift+tab repeat=false { spawn-sh "dms ipc call chat previous"; }
      Mod+Comma repeat=false { spawn-sh "dms ipc call launcher openQuery \"cl \""; }

      // Screenshots
      Print repeat=false { spawn-sh "dms ipc call screenCatcher toggle"; }
      Mod+Print repeat=false { spawn-sh "dms ipc call screenCatcher stop"; }
      Mod+Shift+Print repeat=false { spawn-sh "dms screenshot"; }

      // Media
      Mod+U repeat=false { spawn-sh "playerctl play-pause"; }
      Mod+idotless repeat=false { spawn-sh "playerctl next"; }
      Mod+Y repeat=false { spawn-sh "playerctl previous"; }
      Mod+Shift+U repeat=false { spawn-sh "ghostty -e rmpc"; }
      Mod+Shift+Y repeat=false { spawn-sh "playerctl position 5-"; }
      Mod+Shift+idotless repeat=false { spawn-sh "playerctl position 5+"; }
      XF86AudioPlay repeat=false { spawn-sh "playerctl play-pause"; }
      XF86AudioPause repeat=false { spawn-sh "playerctl play-pause"; }
      XF86AudioNext repeat=false { spawn-sh "playerctl next"; }
      XF86AudioPrev repeat=false { spawn-sh "playerctl previous"; }
      XF86AudioStop repeat=false { spawn-sh "playerctl stop"; }

      // Audio
      XF86AudioRaiseVolume repeat=false { spawn-sh "wpctl set-volume -l 1.5 @DEFAULT_AUDIO_SINK@ 5%+"; }
      XF86AudioLowerVolume repeat=false { spawn-sh "wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-"; }
      XF86AudioMute repeat=false { spawn-sh "wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle"; }
      XF86AudioMicMute repeat=false { spawn-sh "wpctl set-mute @DEFAULT_AUDIO_SOURCE@ toggle"; }
      Shift+XF86AudioRaiseVolume repeat=false { spawn-sh ${builtins.toJSON (phoneVolume "raise")}; }
      Shift+XF86AudioLowerVolume repeat=false { spawn-sh ${builtins.toJSON (phoneVolume "lower")}; }
      Shift+XF86AudioMute repeat=false { spawn-sh ${builtins.toJSON (phoneCommand "input keyevent 164")}; }
      Ctrl+XF86AudioRaiseVolume repeat=false { spawn-sh "${playerVolume}/bin/player-volume up"; }
      Ctrl+XF86AudioLowerVolume repeat=false { spawn-sh "${playerVolume}/bin/player-volume down"; }

      // Hardware
      XF86MonBrightnessUp { spawn-sh "brightnessctl set 5%+"; }
      XF86MonBrightnessDown { spawn-sh "brightnessctl set 5%-"; }
      XF86KbdBrightnessUp { spawn-sh "brightnessctl --device='*kbd_backlight' set 33%+"; }
      XF86KbdBrightnessDown { spawn-sh "brightnessctl --device='*kbd_backlight' set 33%-"; }
      XF86Launch1 repeat=false { spawn-sh "rog-control-center"; }
      XF86Launch3 repeat=false { spawn-sh "asusctl led-mode -n"; }
      XF86Launch4 repeat=false { spawn-sh "asusctl profile -n"; }
      XF86Display repeat=false { spawn "dms" "ipc" "call" "settings" "openWith" "display_config"; }
      XF86WLAN repeat=false { spawn-sh "if LC_ALL=C nmcli radio wifi | grep -qx enabled; then nmcli radio wifi off; else nmcli radio wifi on; fi"; }
      XF86Bluetooth repeat=false { spawn-sh "rfkill toggle bluetooth"; }
      XF86PowerOff repeat=false { spawn-sh "systemctl poweroff"; }
      XF86Sleep repeat=false { spawn-sh "systemctl hibernate"; }
      XF86TouchpadToggle repeat=false { spawn "${toggleTouchpad}"; }
    }
  '';
}
