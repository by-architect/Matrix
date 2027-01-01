# NetworkManager must have a packet filter before it activates any Wi-Fi.
# The dispatcher closes the previous connection's exception synchronously.
{ config, pkgs, lib, ... }:
let
  cfg = config.services.security-manager;
  vault = import ../../helpers/vault.nix { optional = true; };
  hostKey = "key-wireguard-proton-${config.networking.hostName}";
  nm = config.networking.networkmanager;
  worker = pkgs.writeShellScript "matrix-proton" ''
    export PATH=${lib.makeBinPath [
      pkgs.coreutils pkgs.gnugrep pkgs.gnused pkgs.gawk pkgs.findutils pkgs.iproute2 pkgs.nftables
      pkgs.wireguard-tools pkgs.procps nm.package config.networking.resolvconf.package
    ]}
    export LC_ALL=C.UTF-8
    export MATRIX_PROTON_AUTOCONNECT=${if cfg.protonAutoConnect then "on" else "off"}
    exec ${pkgs.python3}/bin/python3 -I ${./proton.py} "$1" ${lib.escapeShellArgs (
      [ cfg.proton-key-vault cfg.stateDir "-network_trusted_wifi.json" ]
      ++ builtins.attrNames (import ../../helpers/machines.nix { })
    )}
  '';
  service = action: {
    description = "Matrix Proton VPN (${action})";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${worker} ${action}";
      UMask = "0077";
      TimeoutStartSec = "45s";
    };
  };
  dispatcher = pkgs.writeShellScript "matrix-proton-dispatch" ''
    case "$2" in
      pre-up|pre-down|down)
        [ -e "/sys/class/net/$1/phy80211" ] || exit 0
        ${worker} reset || exit 1
        ;;
      up) [ -e "/sys/class/net/$1/phy80211" ] || exit 0 ;;
      *) exit 0 ;;
    esac
    case "$2" in
      pre-up) exec ${worker} check ;;
      pre-down) exit 0 ;;
      *) exec ${pkgs.systemd}/bin/systemctl --no-block start matrix-proton-check.service ;;
    esac
  '';
in
{
  imports = [
    (lib.mkRenamedOptionModule [ "services" "security-manager" "protonProfile" ]
      [ "services" "security-manager" "proton-key-vault" ])
  ];

  options.services.security-manager.protonAutoConnect = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = ''
      Connect Proton VPN on untrusted Wi-Fi by default.
      A local choice in Monitor overrides this until vpn autoconnect default.
      When off, Wi-Fi can go directly to the internet without Proton.
    '';
  };

  options.services.security-manager.proton-key-vault = lib.mkOption {
    type = lib.types.nullOr (lib.types.strMatching "[a-zA-Z0-9_.-]+");
    default = if !nm.enable then null
      else if vault.items ? ${hostKey} then hostKey
      else if config.programs ? matrix-vpn then "key-wireguard-proton-main_free"
      else null;
    defaultText = lib.literalExpression "host key with NetworkManager, then key-wireguard-proton-main_free on Matrix VPN clients";
    description = ''
      Vault key for automatic Proton WireGuard on untrusted Wi-Fi.
      Use the item name. Only the running service reads its private key.
    '';
  };

  config = lib.mkIf (cfg.proton-key-vault != null) {
    assertions = [{
      assertion = nm.enable;
      message = "Automatic Proton VPN needs NetworkManager.";
    }];
    networking.networkmanager.unmanaged = [ "interface-name:wg-proton" ];
    networking.networkmanager.dispatcherScripts = map (type: { inherit type; source = dispatcher; })
      [ "pre-up" "pre-down" "basic" ];

    systemd.tmpfiles.rules = [
      "d /var/lib/matrix-proton 0700 root root -"
      "d /run/matrix-proton 0700 root root -"
      "d /run/matrix 0755 root root -"
    ];
    systemd.services.matrix-proton-guard = lib.recursiveUpdate (service "guard") {
      # Keep the table across switches. Clean it up if the policy is removed.
      stopIfChanged = false;
      serviceConfig.ExecStop = "${worker} remove";
      before = [ "NetworkManager.service" ];
      requiredBy = [ "NetworkManager.service" ];
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-tmpfiles-setup.service" "firewall.service" ];
      serviceConfig.RemainAfterExit = true;
    };
    systemd.services.matrix-proton-refresh = service "refresh" // {
      wantedBy = [ "multi-user.target" ];
      after = [ "NetworkManager.service" ];
    };
    systemd.paths.matrix-proton-refresh = {
      wantedBy = [ "multi-user.target" ];
      pathConfig.PathChanged = "/run/matrix-vault/vault.json";
    };
    systemd.services.matrix-proton-check = service "check" // {
      unitConfig.ConditionPathExists = "!/run/matrix-proton/direct";
    };
    systemd.timers.matrix-proton-check = {
      wantedBy = [ "timers.target" ];
      # A skipped check in direct mode must not prevent the next check after re-enabling.
      timerConfig = { OnCalendar = "*-*-* *:*:00/8"; AccuracySec = "1s"; };
    };
    systemd.services.matrix-proton-connect = service "connect";
    systemd.services.matrix-proton-disconnect = service "disconnect";
    systemd.services.matrix-proton-autoconnect-on = service "autoconnect-on";
    systemd.services.matrix-proton-autoconnect-off = service "autoconnect-off";
    systemd.services.matrix-proton-autoconnect-default = service "autoconnect-default";
    security.polkit.extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (action.id == "org.freedesktop.systemd1.manage-units" &&
            action.lookup("verb") == "start" && subject.user == ${builtins.toJSON cfg.user} &&
            /^matrix-proton-(connect|disconnect|autoconnect-(on|off|default))\.service$/.test(action.lookup("unit")))
          return polkit.Result.YES;
      });
    '';
  };
}
