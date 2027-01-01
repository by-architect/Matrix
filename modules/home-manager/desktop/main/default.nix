# desktop/main — Hyprland, Niri and Umbriel with shared app and volume shortcuts.
#
# How it works:
#   1. Installs the desktop tools: screenshots, clipboard, Qt/GTK parts, fonts.
#   2. Writes each compositor's settings under ~/.config.
#      The system desktop module installs all three sessions.
#   3. gtk/ sets the theme. The "open file" picker is its own import
#      (matrix/home/path-picker).
#   4. swayidle dims the screen after 50 s idle, then locks it and turns it off.
#   5. (A new file in ~/Downloads going onto the clipboard is the host file's inotify rule, with
#      matrix/home/inotify.)
#   6. Volume Up and Down change the computer's output. Hold Shift for Android
#      media volume or Ctrl for the player shown in the media panel.
#   7. Super+Delete interrupts the busiest process. Add Shift for RAM.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/desktop/main ];
#              Also import modules/system/apps/desktop in the system configuration.
{ config, pkgs, lib, inputs, system, pkgs-unstable, ... }@args:
let
  quickshell = inputs.quickshell.packages."${system}".default;
  lock = if config.programs.dank-material-shell.enable or false
    then "${config.programs.dank-material-shell.package}/bin/dms ipc call lock lock"
    else "${pkgs.swaylock}/bin/swaylock -f";
  umbriel = args.osConfig.programs.umbriel.package or pkgs-unstable.umbriel;
  screen = action: toString (pkgs.writeShellScript "screen-${action}" ''
    case "''${XDG_CURRENT_DESKTOP,,}" in
      *hyprland*) exec ${pkgs.hyprland}/bin/hyprctl dispatch "hl.dsp.dpms({ action = '${action}' })" ;;
      *umbriel*) exec ${umbriel}/bin/umbriel msg dpms-${action} ;;
      *) exec ${pkgs.niri}/bin/niri msg action power-${action}-monitors ;;
    esac
  '');
  wake = screen "on";
in
{
  imports = [
    ./hyprland
    ./niri/general.nix
    ./niri/hardware.nix
    ./niri/decoration.nix
    ./niri/keybinds.nix
    ./umbriel
    ./gtk/default.nix
  ];

  options.programs.desktop = {
    monitors = lib.mkOption {
      type = lib.types.attrsOf lib.types.number;
      default = { };
      description = "Display scales by connector name, with * for other screens.";
    };
    primaryMonitor = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Screen to focus at login and place at the origin.";
    };
    workspaces = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Screen names for numbered workspaces, from 1 through 10.";
    };
  };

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

  config = {
    home.packages = with pkgs; [
      (callPackage ./emergency-interrupt.nix { })
      grim
      hyprland-qt-support
      hyprpicker
      hyprlock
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

    # Share the login environment with apps started by the desktop shell.
    home.sessionVariables = {
      EDITOR = "vim";
      GDK_BACKEND = "wayland,x11,*";
      QT_QPA_PLATFORM = "wayland;xcb";
      CLUTTER_BACKEND = "wayland";
      QT_AUTO_SCREEN_SCALE_FACTOR = "1";
      QT_WAYLAND_DISABLE_WINDOWDECORATION = "1";
      QT_QPA_PLATFORMTHEME = "qt6ct";
      QT_PLUGIN_PATH = "${pkgs.libsForQt5.qtwayland.bin}/${pkgs.libsForQt5.qtbase.qtPluginPrefix}";
      MOZ_ENABLE_WAYLAND = "1";
      ELECTRON_OZONE_PLATFORM_HINT = "auto";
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

    # The session launchers export the display and compositor socket before
    # starting graphical-session.target. swayidle has a minimal PATH.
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
          command = "${lock} && ${screen "off"}";
          resumeCommand = wake;
        }
      ];
    };
  };
}
