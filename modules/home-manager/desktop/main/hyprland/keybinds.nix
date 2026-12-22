# hyprland/keybinds — Hyprland's key binds (`bind`) and mouse drag binds (`bindm`).
# Each line: modifiers, key, dispatcher (and its argument); the comment says what it does.
# SUPER + <number row> uses keycodes (code:10 is 1), because the layout in use does not
# put plain numbers on that row.
{ lib, config, ... }:
let
  phone = config.programs.desktop.phone;

  # Presses a key on the phone (logos): SSH to it, and there adb sends the
  # key to the phone itself.
  logosKey = code:
    "ssh -p ${toString phone.sshPort} ${phone.user}@${phone.address} "
    + ''"adb connect 127.0.0.1:5555 && adb -s 127.0.0.1:5555 shell input keyevent ${code}"'';
in
{
  # The phone the Shift + volume keys press keys on: how to reach it over SSH. Set in the host file (from the
  # vault).
  options.programs.desktop.phone = {
    user = lib.mkOption {
      type = lib.types.str;
      description = "The phone's login user, which the key presses log in as over SSH.";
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

  config = {
    wayland.windowManager.hyprland.settings.bind = [
      # Windows
      "SUPER, Q, killactive"  # Close the focused window
      "SUPER, H, pseudo"  # Toggle pseudo-tiling (dwindle)
      "SUPER, G, togglegroup"  # Group or ungroup the focused window
      "SUPER, F, fullscreen"  # Toggle fullscreen
      "ALT, tab, cyclenext"  # Cycle to the next window and raise it
      "ALT, tab, bringactivetotop"  # Cycle to the next window and raise it

      # Session
      "CTRL ALT, delete, exec, hyprctl dispatch exit"  # Exit Hyprland
      "CTRL ALT SHIFT, delete, exec, poweroff"  # Power off
      "SUPER, delete, exec, systemctl hibernate"  # Hibernate

      # Workspaces
      "SUPER CTRL, K, workspace, e+1"  # Next non-empty workspace
      "SUPER CTRL, J, workspace, e-1"  # Previous non-empty workspace
      "SUPER CTRL SHIFT, J, movetoworkspace, -1"  # Move window one workspace left
      "SUPER CTRL SHIFT, K, movetoworkspace, +1"  # Move window one workspace right

      # Apps
      "SUPER, T, exec, ghostty"  # Open a terminal
      "SUPER, E, exec, matrix-path-opener"  # Find a file and open it (the file picker)
      "SUPER SHIFT, E, exec, nautilus"  # Open the file manager
      "SUPER CTRL, 1, exec, obsidian"  # Open Obsidian
      "SUPER CTRL, 2, exec, virt-manager"  # Open virt-manager
      "SUPER CTRL, 3, exec, signal-desktop"  # Open Signal
      "SUPER CTRL, 4, exec, zapzap"  # Open ZapZap

      # Shell
      "SUPER SHIFT, K, exec, dms ipc call notificationLine recall"  # Put the most recent hidden notification back on the stack
      "SUPER SHIFT, J, exec, dms ipc call notificationLine dismiss"  # Dismiss the newest notification line
      "SUPER SHIFT, O, exec, dms ipc call notificationLine dismissOldest"  # Dismiss the oldest notification line
      "SUPER SHIFT, C, exec, dms ipc call notificationLine clear"  # Clear all notification lines (kept in the notification centre)
      "SUPER SHIFT, P, exec, dms ipc call notificationLine clearAll"  # Clear all notification lines and the notification centre
      "SUPER, N, exec, dms ipc call notificationPanel toggle"  # Toggle the notification panel

      # Apps
      "SUPER, B, exec, ghostty -e matrix monitor"  # Open matrix monitor, the live screen of every machine

      # Shell
      "SUPER, I, exec, dms ipc call mediaPanel toggle"  # Toggle the media panel
      "SUPER, M, exec, dms ipc call controlPanel toggle"  # Toggle the control panel
      "SUPER, W, exec, dms ipc call quickNotes toggle"  # Toggle quick notes (the Nextcloud task list)
      "SUPER, odiaeresis, exec, dms ipc call processPanel toggle"  # Toggle the processPanel centre
      "SUPER, ccedilla, exec, dms ipc call wallpaperSearch toggle"  # Toggle wallpaper search
      "SUPER, L, exec, dms ipc call lock lock"  # Lock the screen
      "SUPER, D, exec, dms ipc call dash toggle"  # Toggle the dashboard
      "SUPER, O, exec, dms ipc call launcher toggle"  # Toggle the app launcher
      "SUPER, P, exec, dms ipc call clipboard toggle"  # Toggle the clipboard history
      "SUPER, S, exec, dms ipc call settings toggle"  # Toggle settings
      "SUPER, A, exec, dms ipc call translate toggle"  # Toggle the translator
      "SUPER, tab, exec, dms ipc call chat next"  # Next chat
      "SUPER SHIFT, tab, exec, dms ipc call chat previous"  # Previous chat
      "SUPER, Comma, exec, dms ipc call launcher openQuery \"cl \""  # Toggle Action Runner

      # Screenshots
      ", Print, exec, dms ipc call screenCatcher toggle"  # Start or stop screen capture
      "SUPER, Print, exec, dms ipc call screenCatcher stop"  # Stop screen capture
      "SUPER SHIFT, Print, exec, dms screenshot"  # Take a screenshot

      # Media
      "SUPER, U, exec, playerctl play-pause"  # Play or pause
      "SUPER, idotless, exec, playerctl next"  # Next track
      "SUPER, Y, exec, playerctl previous"  # Previous track
      "SUPER SHIFT, U, exec, ghostty -e rmpc"  # Open the music player
      "SUPER SHIFT, Y, exec, playerctl position 5-"  # Seek back 5 seconds
      "SUPER SHIFT, idotless, exec, playerctl position 5+"  # Seek forward 5 seconds
      ", XF86AudioPlay, exec, playerctl play-pause"  # Play or pause
      ", XF86AudioPause, exec, playerctl play-pause"  # Play or pause
      ", XF86AudioNext, exec, playerctl next"  # Next track
      ", XF86AudioPrev, exec, playerctl previous"  # Previous track
      ", XF86AudioStop, exec, playerctl stop"  # Stop playback

      # Audio
      ", XF86AudioRaiseVolume, exec, wpctl set-volume -l 1.5 @DEFAULT_AUDIO_SINK@ 5%+"  # Volume up
      ", XF86AudioLowerVolume, exec, wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-"  # Volume down
      ", XF86AudioMute, exec, wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle"  # Mute output
      ", XF86AudioMicMute, exec, wpctl set-mute @DEFAULT_AUDIO_SOURCE@ toggle"  # Mute microphone
      "SHIFT, XF86AudioRaiseVolume, exec, ${logosKey "24"}"  # Volume up on logos (the phone)
      "SHIFT, XF86AudioLowerVolume, exec, ${logosKey "25"}"  # Volume down on logos (the phone)
      "SHIFT, XF86AudioMute, exec, ${logosKey "164"}"  # Mute logos (the phone)

      # Hardware
      ", XF86MonBrightnessUp, exec, brightnessctl set 5%+"  # Screen brightness up
      ", XF86MonBrightnessDown, exec, brightnessctl set 5%-"  # Screen brightness down
      ", XF86KbdBrightnessUp, exec, brightnessctl --device='*kbd_backlight' set 33%+"  # Keyboard backlight up
      ", XF86KbdBrightnessDown, exec, brightnessctl --device='*kbd_backlight' set 33%-"  # Keyboard backlight down
      ", XF86Display, exec, wdisplays"  # Open display settings
      ", XF86WLAN, exec, nmcli radio wifi toggle"  # Toggle Wi-Fi
      ", XF86Bluetooth, exec, rfkill toggle bluetooth"  # Toggle Bluetooth
      ", XF86PowerOff, exec, systemctl poweroff"  # Power off
      ", XF86Sleep, exec, systemctl hibernate"  # Hibernate
      ", XF86TouchpadToggle, exec, hyprctl keyword \"device:touchpad:enabled\" \"$(hyprctl devices -j | jq '.touchpads[0].enabled' | grep -q 'true' && echo 'false' || echo 'true')\""  # Toggle the touchpad

      # Workspaces
      "SUPER, code:10, workspace, 1"  # Switch to workspace 1
      "SUPER, code:11, workspace, 2"  # Switch to workspace 2
      "SUPER, code:12, workspace, 3"  # Switch to workspace 3
      "SUPER, code:13, workspace, 4"  # Switch to workspace 4
      "SUPER, code:14, workspace, 5"  # Switch to workspace 5
      "SUPER, code:15, workspace, 6"  # Switch to workspace 6
      "SUPER, code:16, workspace, 7"  # Switch to workspace 7
      "SUPER, code:17, workspace, 8"  # Switch to workspace 8
      "SUPER, code:18, workspace, 9"  # Switch to workspace 9
      "SUPER, code:19, workspace, 10"  # Switch to workspace 10
      "SUPER SHIFT, code:10, movetoworkspace, 1"  # Move window to workspace 1
      "SUPER SHIFT, code:11, movetoworkspace, 2"  # Move window to workspace 2
      "SUPER SHIFT, code:12, movetoworkspace, 3"  # Move window to workspace 3
      "SUPER SHIFT, code:13, movetoworkspace, 4"  # Move window to workspace 4
      "SUPER SHIFT, code:14, movetoworkspace, 5"  # Move window to workspace 5
      "SUPER SHIFT, code:15, movetoworkspace, 6"  # Move window to workspace 6
      "SUPER SHIFT, code:16, movetoworkspace, 7"  # Move window to workspace 7
      "SUPER SHIFT, code:17, movetoworkspace, 8"  # Move window to workspace 8
      "SUPER SHIFT, code:18, movetoworkspace, 9"  # Move window to workspace 9
      "SUPER SHIFT, code:19, movetoworkspace, 10"  # Move window to workspace 10
    ];

    wayland.windowManager.hyprland.settings.bindm = [
      # Mouse
      "SUPER, mouse:272, movewindow"  # Drag with left click to move a window
      "SUPER, mouse:273, resizewindow"  # Drag with right click to resize a window
    ];
  };
}
