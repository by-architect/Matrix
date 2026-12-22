# tor — everything this machine sends to the internet goes through Tor, at the flip of a switch
# (`matrix security shield tor on | off`).
#
# How it works:
#   1. Tor runs only while the switch is on (the flag file stateDir/on; atBoot makes it at every start). Its
#      transparent port takes every TCP connection, and its DNS port every name lookup.
#   2. What does not go through Tor: the tailnet (tailscale0, and Tailscale's own connections), this machine
#      itself (127.0.0.0/8) and its local networks (the Wi-Fi's or cable's own network, containers, VMs:
#      localNetworks), which Tor could not reach anyway. Names under .ts.net are still answered by Tailscale.
#   3. Everything else that Tor cannot carry (UDP but DNS, ping, IPv6 to the internet) is refused, not sent
#      around Tor; so is a container's or a VM's traffic to the internet. One exception: the clock's NTP
#      (systemd-timesyncd), which Tor itself needs right.
#   4. With the VPN (matrix/system/openvpn) up, `order` decides which one comes first:
#        first  this machine → Tor → VPN → internet: the VPN connects through Tor (its TCP servers only), the
#               traffic it routes goes into it, and Tor's own connections leave by the Wi-Fi or cable, never
#               into the VPN.
#        last   this machine → VPN → Tor → internet: the VPN connects directly, everything else enters Tor, and
#               Tor's connections go through the VPN when it routes the internet.
#      `matrix security shield tor first | last` changes it (kept in stateDir/order); the option is the default.
#   5. /run/matrix/tor.json says it is on and in which order (the monitor and the VPN read it). The members of
#      the group matrix-vpn switch it without sudo (polkit), and may ask Tor for new circuits (`tor new`).
#
# Use it:      import it in a host: imports = [ …/matrix/system/tor ];   then `matrix security shield tor on`
{ config, lib, pkgs, ... }:

let
  cfg = config.programs.matrix-tor;
  me = ((import ../../helpers/network-helper.nix { }).forHost config.networking.hostName).self;
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };

  transPort = 9040;
  dnsPort = 9053;
  socksPort = 9050;
  # .onion names are answered with addresses from here, which go to the transparent port.
  onionNet = "10.192.0.0/10";
  runState = "/run/matrix/tor.json";
  flag = "${cfg.stateDir}/on";
  routeUnit = "matrix-tor-route.service";

  shared = ''
    TOR_UID="${toString config.ids.uids.tor}"
    TRANS_PORT="${toString transPort}"
    DNS_PORT="${toString dnsPort}"
    ONION_NET="${onionNet}"
    LOCAL_NETS="${lib.concatStringsSep " " cfg.localNetworks}"
    LOCAL_NETS6="${lib.concatStringsSep " " cfg.localNetworks6}"
    STATE_DIR=${lib.escapeShellArg cfg.stateDir}
    DEFAULT_ORDER="${cfg.order}"
    RUN_STATE="${runState}"
    TABLE="${toString cfg.table}"
    PRIORITY="${toString cfg.priority}"
    CARRIER_GROUP="matrix-openvpn"
  '';

  routeApp = printer.mkApp {
    name = "matrix-tor-route";
    description = "Put in and take out the rules that send this machine's traffic through Tor.";
    usage = "matrix-tor-route <up|down|refresh>";
    help = [{
      section = "Commands";
      items = [
        { action = "up"; desc = "Send everything through Tor (but the tailnet and the local networks)"; }
        { action = "down"; desc = "Take the rules out again"; }
        { action = "refresh"; desc = "Copy the way out again after a network change (Tor first)"; }
      ];
    }];
    runtimeInputs = with pkgs; [ iptables iproute2 gnugrep gnused gawk coreutils ];
    preamble = shared;
    text = import ./route-script.nix { };
  };

  torHelp = {
    description = "Tor for everything this machine sends to the internet but the tailnet and the local networks, before or after the VPN.";
    usage = "matrix security shield tor <command>";
    help = [
      {
        section = "Commands";
        items = [
          { action = "status"; desc = "On or off, the order, how far Tor has started, the way out"; }
          { action = "on"; desc = "Everything through Tor, now and at every start until off"; }
          { action = "off"; desc = "Back to the direct way"; }
          { action = "toggle"; desc = "Whichever of the two it is not"; }
          { action = "first"; desc = "this machine → Tor → VPN → internet (the VPN connects through Tor)"; }
          { action = "last"; desc = "this machine → VPN → Tor → internet (Tor connects through the VPN)"; }
          { action = "check"; desc = "Ask check.torproject.org whether this machine comes out of Tor"; }
          { action = "new"; desc = "New circuits: new exit addresses for new connections"; }
          { action = "log"; desc = "Tor's last log lines"; }
        ];
      }
      {
        section = "Options";
        items = [
          { action = "--json"; desc = "status: machine-readable"; }
          { action = "-h, --help"; desc = "Show this help"; }
        ];
      }
      {
        section = "Notes";
        items = [
          { action = "not through Tor"; desc = "the tailnet, this machine, its local networks (Wi-Fi's own network, containers, VMs)"; }
          { action = "refused"; desc = "UDP but DNS, ping and IPv6 to the internet, and containers' and VMs' internet; NTP is let out"; }
          { action = "the VPN"; desc = "matrix security shield vpn; with Tor first only its TCP servers work"; }
        ];
      }
    ];
    paths = [
      { name = "switch"; path = flag; desc = "Exists while Tor is on, at every start too"; }
      { name = "order"; path = "${cfg.stateDir}/order"; desc = "first or last, once changed here"; }
      { name = "state"; path = runState; desc = "On, and in which order, while the rules are in place"; }
    ];
  };

  torApp = printer.mkApp (torHelp // {
    name = "matrix-tor";
    displayName = "matrix security shield tor";
    runtimeInputs = with pkgs; [ systemd socat curl gnugrep gnused gawk coreutils ];
    preamble = shared + ''
      FLAG=${lib.escapeShellArg flag}
      ROUTE_UNIT="${routeUnit}"
      CONTROL="/run/tor/control"
    '';
    text = import ./tor-script.nix { };
  });
in
{
  options.programs.matrix-tor = {
    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      internal = true;
      description = "The built Tor command, which `matrix security shield tor` runs.";
    };

    help = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = torHelp;
      readOnly = true;
      internal = true;
      description = "The Tor command's help, which `matrix security` shows as its `shield tor` topic.";
    };

    order = lib.mkOption {
      type = lib.types.enum [ "first" "last" ];
      default = "first";
      description = ''
        Where Tor goes when the VPN is up too: "first" (this machine → Tor →
        VPN → internet) or "last" (this machine → VPN → Tor → internet).

        The default until `matrix security shield tor first | last` sets it.
        With Tor first the VPN can only use its TCP servers: Tor carries no
        UDP.
      '';
    };

    atBoot = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Turn Tor on at every start. Off: it stays as `tor on` / `tor off`
        left it.
      '';
    };

    localNetworks = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16" "169.254.0.0/16" "100.64.0.0/10" "224.0.0.0/4" "255.255.255.255/32" ];
      description = ''
        IPv4 networks that never go through Tor (Tor could not reach them):
        the private ranges (a Wi-Fi's own network, containers, VMs), the
        tailnet's and link-local addresses, multicast and broadcast.
      '';
    };

    localNetworks6 = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "fe80::/10" "fc00::/7" "ff00::/8" ];
      description = "The same for IPv6: link-local, local (the tailnet's too) and multicast.";
    };

    users = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ me.user ];
      defaultText = lib.literalExpression "[ <the main user, from its vault note matrix-host-<name>> ]";
      description = "Users who may switch Tor without sudo (the group matrix-vpn) and talk to it (the group tor).";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/matrix/tor";
      description = "Where the switch and the order are kept; the group matrix-vpn may write to it.";
    };

    table = lib.mkOption {
      type = lib.types.int;
      default = 9040;
      description = "Routing table that holds the Wi-Fi's or cable's way out for Tor's own connections (Tor first).";
    };

    priority = lib.mkOption {
      type = lib.types.int;
      default = 5150;
      description = "Priority of the rule that sends Tor's own connections to that table; before Tailscale's (5210).";
    };
  };

  config = {
    assertions = [{
      assertion = !config.networking.nftables.enable;
      message = "programs.matrix-tor writes iptables rules, and this host uses nftables.";
    }];

    programs.matrix-tor.package = torApp;
    environment.systemPackages = [ torApp routeApp ];

    services.tor = {
      enable = true;
      client = {
        enable = true;
        transparentProxy.enable = true;
        dns.enable = true;
      };
      controlSocket.enable = true;
      settings = {
        VirtualAddrNetworkIPv4 = onionNet;
        AutomapHostsSuffixes = [ ".onion" ".exit" ];
      };
    };
    # Only while the switch is on: the route unit starts it.
    systemd.services.tor.wantedBy = lib.mkForce [ ];

    systemd.services.matrix-tor-route = {
      description = "Everything through Tor (matrix security shield tor)";
      wantedBy = [ "multi-user.target" ];
      # Tor is started from here, not wanted: a unit skipped by its condition still pulls in what it wants,
      # which started Tor at every boot with the switch off. Not required either: Tor stopping or failing
      # leaves the rules in, so nothing goes around it.
      after = [ "tor.service" "network.target" "firewall.service" "docker.service" ];
      unitConfig.ConditionPathExists = flag;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStartPre = "${pkgs.systemd}/bin/systemctl start --no-block tor.service";
        ExecStart = "${routeApp}/bin/matrix-tor-route up";
        ExecStop = "${routeApp}/bin/matrix-tor-route down";
        # Also after a start that failed: no rule of a half-done start stays behind.
        ExecStopPost = "${routeApp}/bin/matrix-tor-route down";
        SyslogIdentifier = "matrix-tor";
      };
    };

    # While Tor is on, keep its answer rule first in INPUT (Tailscale puts its own back on top when it sets
    # up again) and its way out current; does nothing while it is off.
    systemd.services.matrix-tor-check = {
      description = "Keep Tor's rules in order while it is on";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${routeApp}/bin/matrix-tor-route refresh";
        SyslogIdentifier = "matrix-tor";
      };
    };
    systemd.timers.matrix-tor-check = {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnBootSec = "1min"; OnUnitActiveSec = "15s"; AccuracySec = "5s"; };
    };

    # A new network: Tor's own way out (Tor first) follows it.
    networking.networkmanager.dispatcherScripts = lib.mkIf config.networking.networkmanager.enable [{
      type = "basic";
      source = pkgs.writeShellScript "matrix-tor-dispatch" ''
        case "$2" in
          up|down|dhcp4-change|connectivity-change) [ -e ${runState} ] && exec ${routeApp}/bin/matrix-tor-route refresh ;;
        esac
        exit 0
      '';
    }];

    users.groups.matrix-vpn = { };
    users.groups.matrix-openvpn = { };
    users.users = lib.genAttrs cfg.users (_: { extraGroups = [ "matrix-vpn" "tor" ]; });

    systemd.tmpfiles.rules = [
      "d /var/lib/matrix 0755 root root -"
      "d ${cfg.stateDir} 2775 root matrix-vpn -"
      "d /run/matrix 0755 root root -"
    ] ++ lib.optional cfg.atBoot "f ${flag} 0664 root matrix-vpn - 1";

    security.polkit.extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (action.id != "org.freedesktop.systemd1.manage-units") return undefined;
        if (!subject.isInGroup("matrix-vpn")) return undefined;
        var unit = action.lookup("unit");
        if (unit != "tor.service" && unit != "${routeUnit}") return undefined;
        var verb = action.lookup("verb");
        if (verb == "start" || verb == "stop" || verb == "restart") return polkit.Result.YES;
        return undefined;
      });
    '';
  };
}
