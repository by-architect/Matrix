# Commands shared by all three desktops. Window management stays with each compositor.
{ config, pkgs, lib }:
let
  inherit (config.programs.desktop) phone;
  interrupt = lib.getExe (pkgs.callPackage ./emergency-interrupt.nix { });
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
    text = builtins.readFile ./niri/player-volume.sh;
  };
  run = command: { inherit command; repeat = false; };
  repeating = command: { inherit command; repeat = true; };
in
{
  # Apps
  "Mod+B" = run "ghostty -e matrix monitor";
  "Mod+T" = run "ghostty";
  "Mod+E" = run "matrix-path-opener";
  "Mod+Shift+E" = run "nautilus";
  "Mod+Ctrl+1" = run "obsidian";
  "Mod+Ctrl+2" = run "virt-manager";
  "Mod+Ctrl+3" = run "signal-desktop";
  "Mod+Ctrl+4" = run "zapzap";

  # One press targets one process. Never repeat while Delete is held.
  "Mod+Delete" = run "${interrupt} cpu";
  "Mod+Shift+Delete" = run "${interrupt} memory";

  # Shell
  "Mod+Shift+K" = run "dms ipc call notificationLine recall";
  "Mod+Shift+J" = run "dms ipc call notificationLine dismiss";
  "Mod+Shift+O" = run "dms ipc call notificationLine dismissOldest";
  "Mod+Shift+C" = run "dms ipc call notificationLine clear";
  "Mod+Shift+P" = run "dms ipc call notificationLine clearAll";
  "Mod+N" = run "dms ipc call notificationPanel toggle";

  "Mod+I" = run "dms ipc call mediaPanel toggle";
  "Mod+M" = run "dms ipc call controlPanel toggle";
  "Mod+W" = run "dms ipc call quickNotes toggle";
  "Mod+odiaeresis" = run "dms ipc call processPanel toggle";
  "Mod+ccedilla" = run "dms ipc call wallpaperSearch toggle";
  "Mod+L" = run "dms ipc call lock lock";
  "Mod+D" = run "dms ipc call dash toggle";
  "Mod+O" = run "dms ipc call launcher toggle";
  "Mod+P" = run "dms ipc call clipboard toggle";
  "Mod+S" = run "dms ipc call settings toggle";
  "Mod+A" = run "dms ipc call translate toggle";
  "Mod+tab" = run "dms ipc call chat next";
  "Mod+Shift+tab" = run "dms ipc call chat previous";
  "Mod+Comma" = run "dms ipc call launcher openQuery \"cl \"";

  # Screenshots
  "Print" = run "dms ipc call screenCatcher toggle";
  "Mod+Print" = run "dms ipc call screenCatcher stop";
  "Mod+Shift+Print" = run "dms screenshot";

  # Media
  "Mod+U" = run "playerctl play-pause";
  "Mod+idotless" = run "playerctl next";
  "Mod+Y" = run "playerctl previous";
  "Mod+Shift+U" = run (if config ? programs.rmpc.host then "ghostty -e rmpc"
    else "dms ipc call mediaPanel toggle");
  "Mod+Shift+Y" = run "playerctl position 5-";
  "Mod+Shift+idotless" = run "playerctl position 5+";
  "XF86AudioPlay" = run "playerctl play-pause";
  "XF86AudioPause" = run "playerctl play-pause";
  "XF86AudioNext" = run "playerctl next";
  "XF86AudioPrev" = run "playerctl previous";
  "XF86AudioStop" = run "playerctl stop";

  # Audio
  "XF86AudioRaiseVolume" = run "wpctl set-volume -l 1.5 @DEFAULT_AUDIO_SINK@ 5%+";
  "XF86AudioLowerVolume" = run "wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-";
  "XF86AudioMute" = run "wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle";
  "XF86AudioMicMute" = run "wpctl set-mute @DEFAULT_AUDIO_SOURCE@ toggle";
  "Shift+XF86AudioRaiseVolume" = run (phoneVolume "raise");
  "Shift+XF86AudioLowerVolume" = run (phoneVolume "lower");
  "Shift+XF86AudioMute" = run (phoneCommand "input keyevent 164");
  "Ctrl+XF86AudioRaiseVolume" = run "${playerVolume}/bin/player-volume up";
  "Ctrl+XF86AudioLowerVolume" = run "${playerVolume}/bin/player-volume down";

  # Hardware
  "XF86MonBrightnessUp" = repeating "brightnessctl set 5%+";
  "XF86MonBrightnessDown" = repeating "brightnessctl set 5%-";
  "XF86KbdBrightnessUp" = repeating "brightnessctl --device='*kbd_backlight' set 33%+";
  "XF86KbdBrightnessDown" = repeating "brightnessctl --device='*kbd_backlight' set 33%-";
  "XF86Launch1" = run "rog-control-center";
  "XF86Launch3" = run "asusctl led-mode -n";
  "XF86Launch4" = run "asusctl profile -n";
  "XF86Display" = run "dms ipc call settings openWith display_config";
  "XF86WLAN" = run "if LC_ALL=C nmcli radio wifi | grep -qx enabled; then nmcli radio wifi off; else nmcli radio wifi on; fi";
  "XF86Bluetooth" = run "rfkill toggle bluetooth";
  "XF86PowerOff" = run "systemctl poweroff";
  "XF86Sleep" = run "systemctl hibernate";
}
