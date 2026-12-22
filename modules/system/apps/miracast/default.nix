# miracast — this machine's screen on a TV, or a phone's screen on this machine, over Miracast.
#
# How it works:
#   1. `miracast send` (or the app launcher's "Cast screen") opens GNOME
#      Network Displays: it finds TVs and Miracast dongles over Wi-Fi Direct
#      and casts this screen to the one picked. NetworkManager makes the
#      link, so Wi-Fi stays on.
#   2. `miracast receive` (or the launcher's "Show a phone's screen") makes
#      this machine a Miracast screen with MiracleCast: phones see it under its
#      hostname (Cast / Smart View / Screen mirroring) and their screen opens
#      in a window here, with its sound. MiracleCast needs the Wi-Fi card to
#      itself, so Wi-Fi is off until `quit` (./receive-script.nix); it runs
#      as root, the picture as the user who started it.
#   3. `miracast status`: the Wi-Fi card, whether it can do Wi-Fi Direct, and
#      what runs now. `matrix miracast <command>` is the same command.
#   4. The Wi-Fi Direct link (p2p-* cards) gets the ports Miracast uses
#      through the firewall: the picture's stream, its control (RTSP) and
#      the link's own addresses (DHCP). Nothing opens on the other cards.
#
# Use it:      import it in a host: imports = [ …/modules/system/apps/miracast ];
#              (needs NetworkManager, with its default wpa_supplicant Wi-Fi)
# Settings:    user (the machine's main user), in the host file; receive.* to
#              pick the card, sound or a password for receiving
{ config, pkgs, lib, ... }:
let
  cfg = config.programs.miracast;

  # The Wi-Fi Direct link's cards (p2p-wlan0-0, …): "+" is iptables' "any ending".
  p2pCards = "p2p-+";
  rtspPort = 7236;   # Miracast's control connection (RTSP), on the sending side

  # What miracle-sinkctl starts for the picture. sinkctl runs as root; the
  # player runs as the user whose desktop it is (miracast-receive found them),
  # on their Wayland session and with their sound.
  player = pkgs.writeShellApplication {
    name = "miracast-player";
    runtimeInputs = [ pkgs.util-linux ];   # runuser
    text = ''
      exec runuser -u "''${MIRACAST_VIEWER:?miracast-receive sets it}" -- \
        ${pkgs.coreutils}/bin/env XDG_RUNTIME_DIR="''${MIRACAST_RUNTIME:?}" WAYLAND_DISPLAY="''${MIRACAST_WAYLAND:?}" \
        ${cfg.receive.package}/bin/miracle-gst "$@"
    '';
  };

  receiver = pkgs.writeShellApplication {
    name = "miracast-receive";
    # miracle-wifid finds wpa_supplicant and miracle-dhcp on PATH.
    runtimeInputs = [
      cfg.receive.package
      pkgs.wpa_supplicant
      config.networking.networkmanager.package   # nmcli
      pkgs.systemd                                # udevadm, systemd-cat
      pkgs.procps                                 # pgrep, pkill
      pkgs.coreutils
      pkgs.gawk
    ];
    text = ''
      INTERFACE=${lib.escapeShellArg cfg.receive.interface}
      DEFAULT_USER=${lib.escapeShellArg cfg.user}
      PLAYER=${player}/bin/miracast-player
      WIFID_ARGS=(${lib.escapeShellArgs cfg.receive.wifidArgs})
      SINKCTL_ARGS=(${lib.escapeShellArgs sinkctlArgs})
    '' + import ./receive-script.nix { };
  };

  sinkctlArgs =
    [ "--port" (toString cfg.receive.port) ]
    ++ lib.optionals cfg.receive.audio [ "--audio" "1" ]
    ++ cfg.receive.extraArgs;

  cli = pkgs.writeShellApplication {
    name = "miracast";
    runtimeInputs = [
      config.networking.networkmanager.package   # nmcli
      pkgs.iw
      pkgs.procps                                 # pgrep
      pkgs.systemd                                # systemd-cat
      pkgs.util-linux                             # setsid
      pkgs.gawk
      pkgs.gnugrep
      pkgs.coreutils
    ];
    text = ''
      INTERFACE=${lib.escapeShellArg cfg.receive.interface}
      SEND_BIN=${lib.getExe cfg.send.package}
      RECEIVER=${receiver}/bin/miracast-receive
      SUDO=/run/wrappers/bin/sudo
      TERMINAL=(${lib.escapeShellArgs cfg.terminal})
      SELF="$0"
    '' + import ./miracast-script.nix { };
  };

  # The app launcher's two entries.
  launchers = [
    (pkgs.makeDesktopItem {
      name = "miracast-send";
      desktopName = "Cast screen";
      genericName = "Miracast";
      comment = "Show this screen on a TV or Miracast dongle";
      exec = "${cli}/bin/miracast send";
      icon = "video-display";
      categories = [ "AudioVideo" "Network" ];
      keywords = [ "miracast" "cast" "tv" "screen" "mirror" ];
    })
    (pkgs.makeDesktopItem {
      name = "miracast-receive";
      desktopName = "Show a phone's screen";
      genericName = "Miracast";
      comment = "Show a phone's or computer's screen here; Wi-Fi is off until it ends";
      exec = "${cli}/bin/miracast receive";
      icon = "smartphone";
      categories = [ "AudioVideo" "Network" ];
      keywords = [ "miracast" "cast" "phone" "screen" "mirror" "receive" ];
    })
  ];
in
{
  options.programs.miracast = {
    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        The machine's main user: whose desktop shows a received screen when sudo
        does not say, and who may start receiving with no password
        (receive.passwordless). Set it in the host file.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = cli;
      readOnly = true;
      description = "The built `miracast` command, which `matrix miracast` hands its line to.";
    };

    terminal = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "ghostty" "-e" ];
      example = [ "wezterm" "start" "--" ];
      description = ''
        The terminal `miracast receive` opens when it has none (the app
        launcher's entry), with what comes before the command it runs.
      '';
    };

    launcher = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Add \"Cast screen\" and \"Show a phone's screen\" to the app launcher.";
    };

    send.package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.gnome-network-displays;
      defaultText = lib.literalExpression "pkgs.gnome-network-displays";
      description = "The app that casts this screen (GNOME Network Displays).";
    };

    receive = {
      package = lib.mkOption {
        type = lib.types.package;
        default = pkgs.miraclecast;
        defaultText = lib.literalExpression "pkgs.miraclecast";
        description = "MiracleCast, which makes this machine a Miracast screen.";
      };

      interface = lib.mkOption {
        type = lib.types.str;
        default = "";
        example = "wlp2s0";
        description = ''
          The Wi-Fi card to receive on. Empty: the first Wi-Fi card
          NetworkManager lists.
        '';
      };

      audio = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Play the sender's sound here too, not only its picture.";
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 7236;
        description = "UDP port the picture's stream arrives on (MiracleCast's default).";
      };

      passwordless = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Let `user` start receiving with no sudo password, so the app
          launcher's entry starts at once. It runs one fixed command, which
          takes no options.
        '';
      };

      wifidArgs = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "--use-dev" ];
        description = ''
          More options for miracle-wifid. "--use-dev" helps cards whose
          Wi-Fi Direct fails with "no ifname".
        '';
      };

      extraArgs = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "--scale" "1280x720" ];
        description = "More options for miracle-sinkctl (miracle-sinkctl --help lists them).";
      };
    };
  };

  config = {
    assertions = [
      {
        assertion = config.networking.networkmanager.enable;
        message = "modules/system/apps/miracast needs NetworkManager (networking.networkmanager.enable): both sides find the Wi-Fi card through it.";
      }
      {
        assertion = config.networking.networkmanager.wifi.backend == "wpa_supplicant";
        message = "modules/system/apps/miracast needs NetworkManager's wpa_supplicant Wi-Fi (networking.networkmanager.wifi.backend): iwd makes no Wi-Fi Direct link for GNOME Network Displays.";
      }
      {
        assertion = !config.networking.nftables.enable;
        message = "modules/system/apps/miracast opens ports on the ${p2pCards} cards, which is iptables' way of naming them, and this host uses nftables.";
      }
    ];

    environment.systemPackages = [ cli cfg.send.package cfg.receive.package ]
      ++ lib.optionals cfg.launcher launchers;

    # MiracleCast's D-Bus names (org.freedesktop.miracle.*): only root may own and use them.
    services.dbus.packages = [ cfg.receive.package ];

    # MiracleCast manages only cards tagged "miracle", and only while it runs.
    services.udev.extraRules =
      let card = if cfg.receive.interface != "" then cfg.receive.interface else "wl*";
      in ''
        SUBSYSTEM=="net", KERNEL=="${card}", TAG+="miracle"
      '';

    # Only on the Wi-Fi Direct link, which reaches the one TV or phone it is
    # made with. Per card, so it stays open with the tailnet-only firewall too.
    networking.firewall.interfaces.${p2pCards} = {
      allowedTCPPorts = [ rtspPort ];                     # the TV connects to this machine's control port
      allowedUDPPorts = [ 67 68 cfg.receive.port ];       # the link's addresses (DHCP), and a received picture
    };

    security.sudo.extraRules = lib.optional cfg.receive.passwordless {
      users = [ cfg.user ];
      commands = [{ command = "${receiver}/bin/miracast-receive"; options = [ "NOPASSWD" ]; }];
    };
  };
}
