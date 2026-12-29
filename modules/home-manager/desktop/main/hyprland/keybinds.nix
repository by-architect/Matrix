# hyprland/keybinds — window, app, laptop and mouse shortcuts.
{ lib, config, pkgs, ... }:
let
  inherit (config.programs.desktop) phone touchpadDevice;
  toLua = lib.generators.toLua { };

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

  config.wayland.windowManager.hyprland.extraConfig = ''
    do
      local function run(keys, command, flags)
        hl.bind(keys, hl.dsp.exec_cmd(command), flags)
      end

      -- Windows
      hl.bind("SUPER + Q", hl.dsp.window.close())
      hl.bind("SUPER + H", hl.dsp.window.pseudo())
      hl.bind("SUPER + G", hl.dsp.group.toggle())
      hl.bind("SUPER + F", hl.dsp.window.fullscreen())
      hl.bind("ALT + tab", hl.dsp.window.cycle_next())
      hl.bind("ALT + tab", hl.dsp.window.bring_to_top())
      hl.bind("SUPER + mouse:272", hl.dsp.window.drag(), { mouse = true })
      hl.bind("SUPER + mouse:273", hl.dsp.window.resize(), { mouse = true })

      -- Session
      hl.bind("CTRL + ALT + delete", hl.dsp.exit())
      run("CTRL + ALT + SHIFT + delete", "poweroff")
      run("SUPER + delete", "systemctl hibernate")

      -- Workspaces
      hl.bind("SUPER + CTRL + K", hl.dsp.focus({ workspace = "e+1" }))
      hl.bind("SUPER + CTRL + J", hl.dsp.focus({ workspace = "e-1" }))
      hl.bind("SUPER + CTRL + SHIFT + J", hl.dsp.window.move({ workspace = "-1" }))
      hl.bind("SUPER + CTRL + SHIFT + K", hl.dsp.window.move({ workspace = "+1" }))

      -- Use the physical number row on any layout. Code 10 is 1, code 19 is 0.
      for i = 1, 10 do
        local key = "code:" .. (i + 9)
        hl.bind("SUPER + " .. key, hl.dsp.focus({ workspace = i }))
        hl.bind("SUPER + SHIFT + " .. key, hl.dsp.window.move({ workspace = i }))
      end

      -- Apps
      run("SUPER + T", "ghostty")  -- Open a terminal
      run("SUPER + E", "matrix-path-opener")  -- Find a file and open it (the file picker)
      run("SUPER + SHIFT + E", "nautilus")  -- Open the file manager
      run("SUPER + CTRL + 1", "obsidian")  -- Open Obsidian
      run("SUPER + CTRL + 2", "virt-manager")  -- Open virt-manager
      run("SUPER + CTRL + 3", "signal-desktop")  -- Open Signal
      run("SUPER + CTRL + 4", "zapzap")  -- Open ZapZap

      -- Shell
      run("SUPER + SHIFT + K", "dms ipc call notificationLine recall")  -- Put the most recent hidden notification back on the stack
      run("SUPER + SHIFT + J", "dms ipc call notificationLine dismiss")  -- Dismiss the newest notification line
      run("SUPER + SHIFT + O", "dms ipc call notificationLine dismissOldest")  -- Dismiss the oldest notification line
      run("SUPER + SHIFT + C", "dms ipc call notificationLine clear")  -- Clear all notification lines (kept in the notification centre)
      run("SUPER + SHIFT + P", "dms ipc call notificationLine clearAll")  -- Clear all notification lines and the notification centre
      run("SUPER + N", "dms ipc call notificationPanel toggle")  -- Toggle the notification panel

      -- Apps
      run("SUPER + B", "ghostty -e matrix monitor")  -- Open matrix monitor, the live screen of every machine

      -- Shell
      run("SUPER + I", "dms ipc call mediaPanel toggle")  -- Toggle the media panel
      run("SUPER + M", "dms ipc call controlPanel toggle")  -- Toggle the control panel
      run("SUPER + W", "dms ipc call quickNotes toggle")  -- Toggle quick notes (the Nextcloud task list)
      run("SUPER + odiaeresis", "dms ipc call processPanel toggle")  -- Toggle the processPanel centre
      run("SUPER + ccedilla", "dms ipc call wallpaperSearch toggle")  -- Toggle wallpaper search
      run("SUPER + L", "dms ipc call lock lock")  -- Lock the screen
      run("SUPER + D", "dms ipc call dash toggle")  -- Toggle the dashboard
      run("SUPER + O", "dms ipc call launcher toggle")  -- Toggle the app launcher
      run("SUPER + P", "dms ipc call clipboard toggle")  -- Toggle the clipboard history
      run("SUPER + S", "dms ipc call settings toggle")  -- Toggle settings
      run("SUPER + A", "dms ipc call translate toggle")  -- Toggle the translator
      run("SUPER + tab", "dms ipc call chat next")  -- Next chat
      run("SUPER + SHIFT + tab", "dms ipc call chat previous")  -- Previous chat
      run("SUPER + Comma", "dms ipc call launcher openQuery \"cl \"")  -- Toggle Action Runner

      -- Screenshots
      run("Print", "dms ipc call screenCatcher toggle")  -- Start or stop screen capture
      run("SUPER + Print", "dms ipc call screenCatcher stop")  -- Stop screen capture
      run("SUPER + SHIFT + Print", "dms screenshot")  -- Take a screenshot

      -- Media
      run("SUPER + U", "playerctl play-pause")  -- Play or pause
      run("SUPER + idotless", "playerctl next")  -- Next track
      run("SUPER + Y", "playerctl previous")  -- Previous track
      run("SUPER + SHIFT + U", "ghostty -e rmpc")  -- Open the music player
      run("SUPER + SHIFT + Y", "playerctl position 5-")  -- Seek back 5 seconds
      run("SUPER + SHIFT + idotless", "playerctl position 5+")  -- Seek forward 5 seconds
      run("XF86AudioPlay", "playerctl play-pause")  -- Play or pause
      run("XF86AudioPause", "playerctl play-pause")  -- Play or pause
      run("XF86AudioNext", "playerctl next")  -- Next track
      run("XF86AudioPrev", "playerctl previous")  -- Previous track
      run("XF86AudioStop", "playerctl stop")  -- Stop playback

      -- Audio
      run("XF86AudioRaiseVolume", "wpctl set-volume -l 1.5 @DEFAULT_AUDIO_SINK@ 5%+")  -- Volume up
      run("XF86AudioLowerVolume", "wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-")  -- Volume down
      run("XF86AudioMute", "wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle")  -- Mute output
      run("XF86AudioMicMute", "wpctl set-mute @DEFAULT_AUDIO_SOURCE@ toggle")  -- Mute microphone
      run("SHIFT + XF86AudioRaiseVolume", ${toLua (phoneVolume "raise")})  -- Phone media volume up
      run("SHIFT + XF86AudioLowerVolume", ${toLua (phoneVolume "lower")})  -- Phone media volume down
      run("SHIFT + XF86AudioMute", ${toLua (phoneCommand "input keyevent 164")})  -- Mute the phone
      run("CTRL + XF86AudioRaiseVolume", "${playerVolume}/bin/player-volume up")  -- Active player volume up
      run("CTRL + XF86AudioLowerVolume", "${playerVolume}/bin/player-volume down")  -- Active player volume down

      -- Hardware
      run("XF86MonBrightnessUp", "brightnessctl set 5%+", { repeating = true })
      run("XF86MonBrightnessDown", "brightnessctl set 5%-", { repeating = true })
      run("XF86KbdBrightnessUp", "brightnessctl --device='*kbd_backlight' set 33%+", { repeating = true })
      run("XF86KbdBrightnessDown", "brightnessctl --device='*kbd_backlight' set 33%-", { repeating = true })
      run("XF86Launch1", "rog-control-center")
      run("XF86Launch3", "asusctl led-mode -n")
      run("XF86Launch4", "asusctl profile -n")
      run("XF86Display", "wdisplays")  -- Open display settings
      run("XF86WLAN", "nmcli radio wifi toggle")  -- Toggle Wi-Fi
      run("XF86Bluetooth", "rfkill toggle bluetooth")  -- Toggle Bluetooth
      run("XF86PowerOff", "systemctl poweroff")  -- Power off
      run("XF86Sleep", "systemctl hibernate")  -- Hibernate

      local touchpadEnabled = true
      hl.bind("XF86TouchpadToggle", function()
        touchpadEnabled = not touchpadEnabled
        hl.device({ name = ${toLua touchpadDevice}, enabled = touchpadEnabled })
      end)
    end
  '';
}
