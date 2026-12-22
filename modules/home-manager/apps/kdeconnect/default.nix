# kdeconnect — KDE Connect, the link between this machine and the phone.
#
# How it works:
#   1. Runs the KDE Connect service, with a tray icon.
#   2. On every rebuild, copies its identity and trusted devices (the
#      options below, from the vault), so the phone stays paired.
#   3. Opens ports 1714-1764 (TCP and UDP) through networking.firewall.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/kdeconnect ];
#              with its identity: programs.kdeconnect = { certificate = …; privateKey = …; configText = …; trustedDevices = …; };
# Settings:    certificate, privateKey, configText and trustedDevices, in the host file from the vault
{ config, pkgs, lib, ... }:
let
  cfg = config.programs.kdeconnect;
  # A text from the vault: one string, or a list of lines.
  text = lib.types.either lib.types.str (lib.types.listOf lib.types.str);
  # Such a text as file contents, ending in one newline.
  asText = value:
    if builtins.isList value then lib.concatStringsSep "\n" value + "\n"
    else if lib.hasSuffix "\n" value then value
    else value + "\n";

  certificate = pkgs.writeText "kdeconnect-certificate.pem" (asText cfg.certificate);
  privateKey = pkgs.writeText "kdeconnect-privateKey.pem" (asText cfg.privateKey);
  kdeconnectConfig = pkgs.writeText "kdeconnect-config" (asText cfg.configText);
  trustedDevices = pkgs.writeText "kdeconnect-trusted_devices" (asText cfg.trustedDevices);
in
{
  imports = [ ../../firewall.nix ];   # networking.firewall, opened by the system
  options.programs.kdeconnect = {
    certificate = lib.mkOption {
      type = text;
      description = "This machine's KDE Connect certificate (certificate.pem). Private: set it in the host file from the vault.";
    };

    privateKey = lib.mkOption {
      type = text;
      description = "This machine's KDE Connect private key (privateKey.pem). Private: set it in the host file from the vault.";
    };

    configText = lib.mkOption {
      type = text;
      description = "KDE Connect's own config file (this machine's name and settings). Private: set it in the host file from the vault.";
    };

    trustedDevices = lib.mkOption {
      type = text;
      description = "The devices this machine is paired with (KDE Connect's trusted_devices file). Private: set it in the host file from the vault.";
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Open ports 1714-1764 so the phone can find and reach this machine.

        KDE Connect uses this range over both TCP and UDP. Without it the
        phone only connects while the firewall is off.
      '';
    };
  };

  config = {
    services.kdeconnect = {
      enable = true;
      package = pkgs.kdePackages.kdeconnect-kde;
      indicator = true;
    };

    # Add KDE Connect and utilities to home packages
    home.packages = with pkgs; [
      kdePackages.kdeconnect-kde
      hyprland-qt-support  # QML style for Hyprland
      libnotify          # For notifications
      playerctl          # Media control integration
      wl-clipboard       # Clipboard sharing
      xdg-utils         # File sharing and opening
    ];

    # Add hyprland-qt-support QML path for org.hyprland.style module
    home.sessionVariables = {
      QML2_IMPORT_PATH = lib.mkForce (lib.concatStringsSep ":" [
        "${pkgs.kdePackages.qtpositioning}/lib/qt-6/qml"
        "${pkgs.kdePackages.qt5compat}/lib/qt-6/qml"
        "${pkgs.hyprland-qt-support}/lib/qt-6/qml"
      ]);
    };

    # The identity and trust files are secrets: the options above, from the vault.
    home.activation.kdeconnectSecrets = config.lib.dag.entryAfter [ "writeBoundary" ] ''
      install -d -m 700 $HOME/.config/kdeconnect
      install -m 600 ${privateKey} $HOME/.config/kdeconnect/privateKey.pem
      install -m 644 ${certificate} $HOME/.config/kdeconnect/certificate.pem
      install -m 644 ${kdeconnectConfig} $HOME/.config/kdeconnect/config
      install -m 644 ${trustedDevices} $HOME/.config/kdeconnect/trusted_devices
    '';

    # XDG configuration for file associations
    xdg = {
      enable = true;
      mimeApps = {
        enable = true;
        defaultApplications = {
          "x-scheme-handler/kdeconnect" = ["org.kde.kdeconnect.nonplasma.desktop"];
        };
      };
    };

    # KDE Connect's ports. A home-manager module cannot open the firewall
    # itself; the host file opens what is listed here.
    networking.firewall = lib.mkIf cfg.openFirewall {
      allowedTCPPortRanges = [{ from = 1714; to = 1764; }];
      allowedUDPPortRanges = [{ from = 1714; to = 1764; }];
    };
  };
}
