# openvpn — one OpenVPN connection at a time, from a .ovpn file (`matrix security shield vpn`).
#
# How it works:
#   1. `matrix security shield vpn up <file.ovpn>` keeps a copy of the file (and the files it names next to it:
#      ca, cert, key, tls-auth…) in stateDir under the file's name, and starts matrix-openvpn@<name>; `up <name>`
#      starts one kept before. A config that asks for a user name and password gets <name>.auth beside it, asked
#      for once. Starting one stops the one before.
#   2. The connection runs as root in the group matrix-openvpn, so the firewall can tell its own packets (the
#      tunnel to the server) from everything else: Tor's rules (matrix/system/tor) use it.
#   3. With Tor on and set to "first" (this machine → Tor → VPN → internet), the connection goes through Tor's
#      SOCKS port: only its TCP servers can be used then, as Tor carries no UDP. With Tor "last" (this machine →
#      VPN → Tor → internet) it goes straight out, and Tor's own connections go through the VPN.
#   4. Its interface is tunvpn0 (tapvpn0 for a tap config), and /run/matrix/vpn.json says which one is up, for
#      the monitor. Its log is the journal's matrix-openvpn (`matrix log vpn`).
#   5. The members of the group matrix-vpn start and stop it without sudo (polkit).
#
# Use it:      import it in a host: imports = [ …/matrix/system/openvpn ];
{ config, lib, pkgs, ... }:

let
  cfg = config.programs.matrix-vpn;
  me = ((import ../../helpers/network-helper.nix { }).forHost config.networking.hostName).self;
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };

  carrierGroup = "matrix-openvpn";
  stateFile = "/run/matrix/vpn.json";
  # Tor's switch (matrix/system/tor): its state while its rules are in place.
  torState = "/run/matrix/tor.json";
  torSocks = "127.0.0.1:9050";

  # The unit: reads the kept config, adds what this machine needs, and becomes openvpn.
  startScript = pkgs.writeShellScript "matrix-openvpn-start" ''
    set -eu
    PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gnugrep pkgs.jq ]}
    name="$1"
    dir=${lib.escapeShellArg cfg.stateDir}
    conf="$dir/$name.ovpn"
    [ -r "$conf" ] || { echo "no kept config $conf: matrix security shield vpn up <file.ovpn>" >&2; exit 1; }

    # A fixed interface name, which Tor's rules and the monitor know.
    dev=tunvpn0
    grep -qE '^[[:space:]]*dev[[:space:]]+tap' "$conf" && dev=tapvpn0
    args=(--config "$conf" --cd "$dir" --dev "$dev" --dev-type "''${dev%vpn0}")

    # A user name and password, when the config asks for them without naming a file.
    if grep -qE '^[[:space:]]*auth-user-pass[[:space:]]*$' "$conf" && [ -r "$dir/$name.auth" ]; then
      args+=(--auth-user-pass "$dir/$name.auth")
    fi

    # Tor first: through Tor's SOCKS port (TCP servers only).
    via=direct
    if [ -r ${torState} ] && [ "$(jq -r '.order // ""' ${torState} 2>/dev/null)" = first ]; then
      args+=(--socks-proxy ${lib.replaceStrings [ ":" ] [ " " ] torSocks})
      via=tor
    fi

    mkdir -p /run/matrix
    jq -n --arg name "$name" --arg dev "$dev" --arg via "$via" --argjson since "$(date +%s)" \
      '{ name: $name, interface: $dev, via: $via, since: $since }' > ${stateFile}
    exec ${pkgs.openvpn}/bin/openvpn "''${args[@]}"
  '';

  vpnHelp = {
    description = "OpenVPN: one connection at a time, from a .ovpn file. With Tor on, it goes before or after Tor (matrix security shield tor first | last).";
    usage = "matrix security shield vpn <command>";
    help = [
      {
        section = "Commands";
        items = [
          { action = "status"; desc = "Which connection is up, its address, and how it goes with Tor"; }
          { action = "up <file.ovpn>"; desc = "Keep this config (under its file name) and connect with it"; }
          { action = "up <name>"; desc = "Connect with a config kept before"; }
          { action = "up"; desc = "Pick one of the kept configs"; }
          { action = "down"; desc = "Disconnect"; }
          { action = "list"; desc = "The kept configs"; }
          { action = "forget <name>"; desc = "Delete a kept config and its password"; }
          { action = "check"; desc = "The address the internet sees now"; }
          { action = "log"; desc = "The connection's last log lines"; }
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
          { action = "tor first"; desc = "this machine → Tor → VPN: only the config's TCP servers work (Tor carries no UDP)"; }
          { action = "tor last"; desc = "this machine → VPN → Tor: the VPN connects directly, Tor's connections go through it"; }
        ];
      }
    ];
    paths = [
      { name = "configs"; path = cfg.stateDir; desc = "The kept .ovpn files, and <name>.auth for the ones that ask for a password"; }
      { name = "interface"; path = "tunvpn0"; desc = "The tunnel (tapvpn0 for a tap config)"; }
      { name = "state"; path = stateFile; desc = "Which connection is up, while it is"; }
    ];
  };

  vpnApp = printer.mkApp (vpnHelp // {
    name = "matrix-vpn";
    displayName = "matrix security shield vpn";
    runtimeInputs = with pkgs; [ systemd iproute2 gnugrep gnused gawk curl coreutils findutils ];
    preamble = ''
      STATE_DIR=${lib.escapeShellArg cfg.stateDir}
      STATE_FILE=${stateFile}
      TOR_STATE=${torState}
    '';
    text = import ./vpn-script.nix { };
  });
in
{
  options.programs.matrix-vpn = {
    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      internal = true;
      description = "The built VPN command, which `matrix security shield vpn` runs.";
    };

    help = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = vpnHelp;
      readOnly = true;
      internal = true;
      description = "The VPN command's help, which `matrix security` shows as its `shield vpn` topic.";
    };

    users = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ me.user ];
      defaultText = lib.literalExpression "[ <the main user, from its vault note matrix-host-<name>> ]";
      description = "Users who may connect and disconnect without sudo (the group matrix-vpn).";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/matrix/openvpn";
      description = ''
        Where the kept configs are. The group matrix-vpn may write to it, so
        `vpn up <file>` needs no sudo; their passwords (<name>.auth) are
        readable by their owner and root only.
      '';
    };
  };

  config = {
    programs.matrix-vpn.package = vpnApp;

    environment.systemPackages = [ vpnApp pkgs.openvpn ];

    users.groups.matrix-vpn = { };
    users.groups.${carrierGroup} = { };
    users.users = lib.genAttrs cfg.users (_: { extraGroups = [ "matrix-vpn" ]; });

    systemd.tmpfiles.rules = [
      "d /var/lib/matrix 0755 root root -"
      "d ${cfg.stateDir} 2770 root matrix-vpn -"
      "d /run/matrix 0755 root root -"
    ];

    systemd.services."matrix-openvpn@" = {
      description = "OpenVPN: %i";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" "matrix-tor-route.service" ];
      serviceConfig = {
        Type = "simple";
        ExecStart = "${startScript} %i";
        ExecStopPost = "${pkgs.coreutils}/bin/rm -f ${stateFile}";
        # Root, in a group of its own: the firewall knows the tunnel's own packets by it (2. above).
        Group = carrierGroup;
        SyslogIdentifier = "matrix-openvpn";
        # A wrong password or a server that refuses should not loop; openvpn reconnects by itself otherwise.
        Restart = "no";
      };
    };

    # `vpn up` and `down` without sudo: these units, for the group matrix-vpn.
    security.polkit.extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (action.id != "org.freedesktop.systemd1.manage-units") return undefined;
        if (!subject.isInGroup("matrix-vpn")) return undefined;
        var unit = action.lookup("unit") || "";
        if (!/^matrix-openvpn@[A-Za-z0-9_-]+\.service$/.test(unit)) return undefined;
        var verb = action.lookup("verb");
        if (verb == "start" || verb == "stop" || verb == "restart") return polkit.Result.YES;
        return undefined;
      });
    '';
  };
}
