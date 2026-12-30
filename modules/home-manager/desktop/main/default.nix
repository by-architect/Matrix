# desktop/main — Niri with Ctrl + Volume for the player and Shift + Volume for the phone.
#
# How it works:
#   1. Installs the desktop tools: screenshots, clipboard, Qt/GTK parts, fonts.
#   2. Writes ~/.config/niri/config.kdl from the files in niri/.
#      Niri itself is installed by the system desktop module.
#   3. gtk/ sets the theme. The "open file" picker is its own import
#      (matrix/home/path-picker).
#   4. swayidle dims the screen after 50 s idle, then locks it and turns it off.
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
  lock = if config.programs.dank-material-shell.enable or false
    then "${config.programs.dank-material-shell.package}/bin/dms ipc call lock lock"
    else "${pkgs.swaylock}/bin/swaylock -f";
  wake = "${pkgs.niri}/bin/niri msg action power-on-monitors";
in
{
  imports = [
    ./niri/general.nix
    ./niri/hardware.nix
    ./niri/decoration.nix
    ./niri/keybinds.nix
    ./gtk/default.nix
  ];

  config = {
    home.packages = with pkgs; [
      grim
      bibata-cursors
      slurp
      wlopm
      bluez
      playerctl
      wl-clipboard
      fuzzel
      rubyPackages_3_4.glib2
      imagemagick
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

    xdg.configFile."niri/wallpapers" = {
      source = ./niri/wallpapers;
      recursive = true;
    };

    # NixOS supplies niri-session, systemd units and desktop portals.
    # Use the same stable package to validate the config at build time.
    wayland.windowManager.niri = {
      enable = true;
      package = pkgs.niri;
      portalPackage = null;
      systemd.enable = false;
      xwaylandSatellitePackage = pkgs.xwayland-satellite;
    };

    # niri-session starts graphical-session.target with the display and
    # NIRI_SOCKET set. swayidle runs its commands with a minimal PATH.
    services.swayidle = {
      enable = true;
      events = {
        inherit lock;
        before-sleep = lock;
        after-resume = wake;
      };
      timeouts = [
        {
          timeout = 50;
          command = "${pkgs.brightnessctl}/bin/brightnessctl -s set 10";
          resumeCommand = "${pkgs.brightnessctl}/bin/brightnessctl -r";
        }
        {
          timeout = 60;
          command = "${lock} && ${pkgs.niri}/bin/niri msg action power-off-monitors";
          resumeCommand = wake;
        }
      ];
    };
  };
}
