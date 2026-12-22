# tailscale — joins the private network between all machines (the tailnet).
#
# How it works:
#   1. Logs in with the key the host file gives (programs.tailscale.authKey:
#      the vault's matrix-key-tailscale item, the one key every machine of yours shares;
#      a guest machine its own item), under this machine's host name.
#   2. Trusts all traffic that comes in over the tailnet.
#   3. tailnetOnly (on by default): the tailnet is the only way in. The
#      firewall is switched on, every port other modules opened for all
#      network cards is closed again (they stay reachable over the tailnet),
#      and only Tailscale's own UDP port is left open on Wi-Fi and cable.
#      Docker's published ports bypass those rules, so a rule in Docker's
#      DOCKER-USER chain drops them too unless they come in over the
#      tailnet or from a container.
#   4. With tailnetOnly off, the firewall is off by default; a host can turn
#      it back on.
#   5. A phone (matrix.machine.system = "android" in its host file) takes
#      the same module through Seraph: the same login, key and name. It has
#      no firewall and no tailscale0 (Tailscale runs in userspace there), so
#      steps 2–4 and 7 are NixOS's only, and Seraph sends the key to the
#      phone as a file only root can read.
#   6. Access (matrix.machine.access in each host file): the machines reach
#      each other over the tailnet only. A machine that reaches every machine
#      ("all") logs in as you. Any other machine (samsung) is a guest: tagged
#      tag:<its name> (--advertise-tags), with a key of its own in a vault item
#      of its own, tagged so in the admin console: never a member's key, which
#      would let anything on it add a machine logged in as you. The tailnet's
#      access rules keep a guest to its access while the machines that reach
#      it get in; show-tailscale-policy.sh in the project's scripts folder
#      prints them, for the admin console.
#   7. A NixOS machine turns away new connections over the tailnet from the
#      machines of the Matrix that may not reach it (their access), before
#      tailscale0's trust lets them in, and from Docker's published ports
#      too: a second wall behind the tailnet's rules. Its own connections to
#      them, and their answers, pass.
#
# Use it:      import it in a host: imports = [ …/matrix/system/tailscale.nix ];
#              with its login key: programs.tailscale.authKey = vault."matrix-key-tailscale".key;
{ config, system, pkgs, lib, hostName, ... }:
let
  cfg = config.programs.tailscale;
  net = (import ../helpers/network-helper.nix { }).forHost hostName;

  # A guest (6. above): a machine that does not reach every machine. A public machine joins as before.
  guest = (net.self.tailscale or "member") == "guest" && !(net.self.public or false);
  # The login key the machines that join as members (logged in as you) share: the vault's matrix-key-tailscale item.
  memberKeys = lib.optional ((vault.items."matrix-key-tailscale" or { }) ? key) vault.items."matrix-key-tailscale".key;
  vault = import ../helpers/vault.nix { optional = true; };

  # The machines that may not reach this one (7. above), by their tailnet address.
  shutOut = map (h: h.ip) (lib.attrValues (lib.filterAttrs
    (name: _: name != hostName && !(net.reachedBy ? ${name}))
    net.hosts));
  shutOutRules = lib.concatMapStrings
    (ip: "iptables -I nixos-fw -i tailscale0 -s ${ip} -m conntrack --ctstate NEW -j nixos-fw-log-refuse\n")
    shutOut;
  # A phone configured by Seraph, not NixOS.
  android = net.self.machine.system == "android";
  # The login key as a file in the Nix store, readable by every local user.
  # A phone gets the key's text instead: Seraph sends it as a file only root
  # can read, and could never fetch a store file made here (it takes only
  # what cache.nixos.org has).
  authKeyFile = if android then cfg.authKey else pkgs.writeText "tailscale-key" cfg.authKey;

  docker = config.virtualisation.docker.enable;

  # Docker publishes a port by rewriting the destination (DNAT) and
  # forwarding the packet to the container, so it never meets the INPUT
  # rules NixOS writes: with `-p 8001:80` the port is open on every network
  # card whatever the firewall says. DOCKER-USER is the chain Docker keeps
  # for rules like this one and never touches. Only rewritten (published)
  # connections are looked at, so a container's own traffic out, and VMs
  # behind their own bridges, pass as before.
  dockerShield = ''
    ip46tables -N DOCKER-USER 2>/dev/null || true
    ip46tables -N matrix-tailnet-only 2>/dev/null || true
    ip46tables -F matrix-tailnet-only
    ${lib.concatMapStrings (ip: "iptables -A matrix-tailnet-only -i tailscale0 -s ${ip} -j DROP\n") shutOut}
    ip46tables -A matrix-tailnet-only -i tailscale0 -j RETURN
    ip46tables -A matrix-tailnet-only -i docker0 -j RETURN
    ip46tables -A matrix-tailnet-only -i br-+ -j RETURN
    ip46tables -A matrix-tailnet-only -j DROP
    ip46tables -D DOCKER-USER -m conntrack --ctstate DNAT -j matrix-tailnet-only 2>/dev/null || true
    ip46tables -I DOCKER-USER -m conntrack --ctstate DNAT -j matrix-tailnet-only
  '';

  dockerShieldStop = ''
    ip46tables -D DOCKER-USER -m conntrack --ctstate DNAT -j matrix-tailnet-only 2>/dev/null || true
    ip46tables -F matrix-tailnet-only 2>/dev/null || true
    ip46tables -X matrix-tailnet-only 2>/dev/null || true
  '';
in
{
  options.programs.tailscale = {
    authKey = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        The auth key this machine logs in to the tailnet with.

        A member machine takes the vault's matrix-key-tailscale item, the key every
        machine of yours shares; a guest (a machine that does not reach all) a
        key of its own. Private: set it in the host file from the vault.
      '';
    };

    tailnetOnly = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Take connections from the tailnet only.

        Turns the firewall on and closes, on every network card but
        tailscale0, the ports other modules opened (they stay reachable over
        the tailnet). Docker's published ports are closed there too. Left
        open: Tailscale's own UDP port, which it needs for direct links.
        Programs that find each other on the local network (KDE Connect,
        Syncthing's local discovery, printers over mDNS) then only work over
        the tailnet. One card can still be opened on purpose with
        networking.firewall.interfaces.<card>.allowedTCPPorts.

        NixOS only: a phone has no firewall, and nothing listens there but
        on 127.0.0.1, which Tailscale passes the tailnet's connections to.
      '';
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = cfg.authKey != "";
          message = if guest then ''
            ${hostName} does not reach every machine (matrix.machine.access in its host file), so it
            joins the tailnet as a guest, and its host file sets no programs.tailscale.authKey yet.
            Put the access rules in first (show-tailscale-policy.sh, in the admin console's Access
            controls), then make a key of its own there (Settings, Keys, Generate auth key, Tags:
            ${net.self.tag}), store it in a vault item of its own (nx-vault set
            matrix-key-tailscale-${hostName} key) and set programs.tailscale.authKey = vault."matrix-key-tailscale-${hostName}".key;
          '' else ''
            The host file sets no programs.tailscale.authKey: programs.tailscale.authKey =
            vault."matrix-key-tailscale".key; (an auth key from https://login.tailscale.com/admin/settings/keys).
          '';
        }
        {
          assertion = !guest || !(lib.elem cfg.authKey memberKeys);
          message = ''
            ${hostName} does not reach every machine (matrix.machine.access in its host file), so it
            joins the tailnet as a guest, but its host file gives it the vault's matrix-key-tailscale key, which
            the machines that join as you share. Make it a key of its own in the admin console
            (Settings, Keys: tagged ${net.self.tag}), in a vault item of its own.
          '';
        }
      ];

      environment.systemPackages = with pkgs; [
        tailscale
      ];
      services.tailscale = {
        enable = true;
        useRoutingFeatures = "client";
        authKeyFile = authKeyFile;
        # Seraph names the phone itself (--hostname, from networking.hostName);
        # a second --hostname makes `tailscale up` refuse to run. A guest
        # (6. above) is tagged with its name.
        extraUpFlags = lib.optionals (!android) [
          "--hostname=${config.networking.hostName}"
        ] ++ lib.optional guest "--advertise-tags=${net.self.tag}";
      };
    }

    # NixOS's: a phone has no firewall, no tailscale0 and no nginx for
    # tailscaleAuth. optionalAttrs, not mkIf: the phone has no such options.
    (lib.optionalAttrs (!android) {
      networking.firewall.allowedUDPPorts = [ config.services.tailscale.port ];
      services.tailscaleAuth.enable = true;
      networking.firewall.trustedInterfaces = [ "tailscale0" ];
      # 7. above: inserted before tailscale0's trust, which comes first in the firewall's rules.
      networking.firewall.extraCommands = shutOutRules;
    })

    (lib.optionalAttrs (!android) (lib.mkIf (!cfg.tailnetOnly) {
      # Default, not a hard override — a host that wants the firewall on for
      # everything outside the tailnet can set this back to true.
      networking.firewall.enable = lib.mkDefault false;
    }))

    (lib.optionalAttrs (!android) (lib.mkIf cfg.tailnetOnly {
      assertions = [
        {
          assertion = !config.networking.nftables.enable;
          message = ''
            programs.tailscale.tailnetOnly writes iptables rules
            (Docker's DOCKER-USER chain, br-+ bridges), and this host uses
            nftables. Turn tailnetOnly off here, or networking.nftables off.
          '';
        }
      ];

      networking.firewall = {
        enable = true;
        # Everything opened "on every card" is closed again: over the tailnet
        # it stays reachable, because tailscale0 is trusted. Ports opened
        # for one card (networking.firewall.interfaces) are left alone.
        allowedTCPPorts = lib.mkForce [ ];
        allowedTCPPortRanges = lib.mkForce [ ];
        allowedUDPPorts = lib.mkForce [ config.services.tailscale.port ];
        allowedUDPPortRanges = lib.mkForce [ ];
        # Containers reach this machine's own services (Ollama, the SMS
        # bridge, the agent tools) from Docker's bridges: docker0, and one
        # br-<id> per network a module creates. "br-+" is iptables' way of
        # saying every interface whose name starts with br-.
        trustedInterfaces = lib.optionals docker [ "docker0" "br-+" ];
        extraCommands = lib.optionalString docker dockerShield;
        extraStopCommands = lib.optionalString docker dockerShieldStop;
      };

      # Services that listen on the tailnet address (the SMS bridge), which
      # tailscale0 gets after they start at boot, may bind it before it is up.
      boot.kernel.sysctl."net.ipv4.ip_nonlocal_bind" = 1;
    }))
  ];
}
