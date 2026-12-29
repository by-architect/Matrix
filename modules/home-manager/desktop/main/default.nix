# desktop/main — Hyprland with Ctrl + Volume for the player and Shift + Volume for the phone.
#
# How it works:
#   1. Installs the desktop tools: screenshots, clipboard, Qt/GTK parts, fonts.
#   2. Writes ~/.config/hypr/hyprland.lua from the files in hyprland/.
#      Hyprland itself is installed by the system desktop module.
#   3. gtk/ sets the theme. The "open file" picker is its own import
#      (matrix/home/path-picker).
#   4. hypridle dims the screen after 50 s idle, then locks it and turns it off.
#   5. (A new file in ~/Downloads going onto the clipboard is the host file's inotify rule, with
#      matrix/home/inotify.)
#   6. Volume Up and Down change the computer's output. Hold Shift for Android
#      media volume or Ctrl for the player shown in the media panel.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/desktop/main ];
#              Also import modules/system/apps/desktop in the system configuration.
{ config, pkgs, lib, inputs, system, pkgs-unstable, ... }:
let
  quickshell = inputs.quickshell.packages."${system}".default;
  screen = action: ''hyprctl dispatch "hl.dsp.dpms({ action = '${action}' })"'';
in
{
  imports = [
    ./hyprland/general.nix
    ./hyprland/hardware.nix
    ./hyprland/decoration.nix
    ./hyprland/keybinds.nix
    ./gtk/default.nix
  ];

  options.programs.desktop = {
    monitors = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        # The laptop screen, scaled 1.6.
        "eDP-1,highres,0x0,1.6"
        # Second monitor (AOC 2270W), scale 1 — holds workspace 10.
        "DP-2,highres,auto,1"
        # Any other screen that gets plugged in.
        ",highres,auto,1.6"
      ];
      description = ''
        Screens, as Hyprland `monitor` lines: name,size,position,scale.

        Run `hyprctl monitors` to see the names. A line with an empty name is
        the fallback for any screen not listed.
      '';
    };

    workspaces = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "10, monitor:DP-2, default:true" ];
      description = "Which workspace opens on which screen (Hyprland rules).";
    };

    touchpadDevice = lib.mkOption {
      type = lib.types.str;
      default = "asue1209:00-04f3:319f-touchpad";
      description = ''
        The touchpad's device name, so it can be turned on and off.

        Find it with `hyprctl devices`. Only matters on a laptop.
      '';
    };
  };

  config = {
    # sudo rules needed

    home.packages = with pkgs; [
      grim
      slurp
      wlopm
      hyprpicker
      bluez
      playerctl
      wl-clipboard
      fuzzel
      rubyPackages_3_4.glib2
      imagemagick
      hyprutils
      hypridle
      hyprlock
      hyprpicker
      networkmanagerapplet
      translate-shell
      wlogout
      upower
      inotify-tools
      wireplumber
      jq
      awww
      dart-sass # CSS preprocessor
      gtk3 # GTK3 for widget support
      gtk4
      gtk-layer-shell # Wayland layer shell protocol
      gjs # JavaScript bindings for GNOME
      typescript # TypeScript support
      expect
      p7zip
      rar
      unzip
      xdg-utils

      clamav

      mpv
      go-task
      coreutils
      sshpass

      tesseract
      quickshell
      material-symbols
      dux-gop
      kdePackages.qwt
      kdePackages.qt6ct
      xkeyboard_config
      brightnessctl
      cava
      cliphist
      ddcutil
      file
      findutils
      libnotify
      matugen
      networkmanager
      wlsunset
      gpu-screen-recorder # optional
      # fonts
      roboto
      inter-nerdfont
      hyprland-qt-support
      nautilus
      rofi

      pkgs-unstable.signal-cli # pinned to unstable for newer signal-cli releases
    ];

    home.sessionVariables = {
      QML2_IMPORT_PATH = with pkgs; lib.concatStringsSep ":" [
        "${kdePackages.qtpositioning}/lib/qt-6/qml"
        "${kdePackages.qt5compat}/lib/qt-6/qml"
      ];
    };

    home.file.".config/hypr/walpapers" = {
      source = ./hyprland/walpapers;
      recursive = true;
    };

    wayland.windowManager.hyprland = {
      enable = true;
      # The system module installs Hyprland. Older home.stateVersion values
      # still default to hyprland.conf, which Hyprland 0.57 no longer reads.
      configType = "lua";
      package = null;
      portalPackage = null;
      systemd.enable = false;
    };

    services.hypridle = {
      enable = true;
      settings = {
        general = {
          lock_cmd = "${quickshell}/bin/qs ipc --any-display call lock activate";
          before_sleep_cmd = "loginctl lock-session";
          after_sleep_cmd = screen "on";
        };

        listener = [
          {
            timeout = 50;
            on-timeout = "brightnessctl -s set 10";
            on-resume = "brightnessctl -r";
          }
          {
            timeout = 60;
            on-timeout = "${quickshell}/bin/qs ipc --any-display call lock activate && ${screen "off"}";
            on-resume = screen "on";
          }
        ];
      };
    };
  };
}
