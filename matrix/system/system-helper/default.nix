# system-helper — read diagnostics on this machine and its allowed peers.
# Use it: imports = [ …/matrix/system/system-helper ]; the flake does this for every NixOS host.
# Open matrix shell system-helper and run system-helper hosts to see the allowed machines.
{ config, lib, pkgs, ... }:
let
  name = config.networking.hostName;
  net = (import ../../helpers/network-helper.nix { }).forHost name;
  cfg = config.services.openshell;
  root = "/var/lib/matrix-system-helper";
  socket = "matrix-system-helper.socket";
  storageGroup = "matrix-system-helper";
  home = config.users.users.${cfg.user}.home;
  # Only the host service gets the connection details. In particular, never
  # copy the network helper's complete records (which include keys).
  reachable = lib.mapAttrs (_: peer: {
    inherit (peer) ip user sshPort system;
  }) (lib.filterAttrs (_: peer: peer.nixos || peer.seraph) net.reachable);
  settings = pkgs.writeText "system-helper-hosts.json" (builtins.toJSON { inherit name reachable; });
  client = program: pkgs.writeScriptBin program
    ("#!${pkgs.python3}/bin/python3 -I\n" + builtins.readFile ./client.py);
in
{
  imports = [
    ../matrix ../../../modules/server/openshell
    (import ./storage.nix { inherit storageGroup home; })
  ];

  # Hosts without a configured model relay still get local diagnostics and
  # the skill. Never import another machine's account or grant it access.
  services.openshell = {
    user = lib.mkDefault net.self.user;
    address = lib.mkDefault "127.0.0.1";
    dnsName = lib.mkDefault name;
    proxyKey = lib.mkDefault (config.services.cliproxyapi.apiKey or null);
    shells = [ {
      name = "system-helper";
      packages = [ (client "system-helper") (client "matrix") pkgs.gnugrep pkgs.gnused ]
        ++ lib.optional (cfg.proxyKey != null) pkgs.codex;
      skills = [ ../../shell-skills/system-helper ];
      readOnlySkills = true;
      agentInstructions = ''
        Read /sandbox/skills/system-helper/SKILL.md before diagnosing a host.
        You can read the local host's Matrix configuration at /sandbox/Matrix.
        Use only system-helper and the two matrix --log commands for host checks.
        Suggest exact repair commands for the user to run outside this shell.
        Never execute repairs, builds or other changes.
      '';
      environment.LANG = "C.UTF-8";
      paths = [
        { source = root; target = "/sandbox/.system-helper"; readOnly = true; }
        { source = "~/Matrix"; target = "/sandbox/Matrix"; readOnly = true; }
      ];
    } ];
  };

  # The same socket handles local checks and requests from the fixed SSH
  # receiver. Replacing a socket leaves the directory mount usable.
  environment.systemPackages = [ (client "matrix-system-helper-local") ];
  systemd.tmpfiles.rules = [ "d ${root} 0711 root root -" ];
  systemd.sockets.matrix-system-helper = {
    wantedBy = [ "sockets.target" ];
    listenStreams = [ "${root}/check.sock" ];
    socketConfig = {
      Accept = true;
      SocketUser = cfg.user;
      SocketMode = "0600";
      DirectoryMode = "0711";
      MaxConnections = 4;
    };
  };
  systemd.services.matrix-openshell-shell-system-helper = {
    after = [ socket ];
    requires = [ socket ];
  };
  systemd.services."matrix-system-helper@" = {
    description = "Read diagnostics for one system-helper request";
    path = [
      pkgs.coreutils pkgs.procps pkgs.util-linux pkgs.gdu pkgs.openssh
      config.systemd.package config.services.matrix.package
    ];
    environment.HOME = home;
    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python3 -I ${./host.py} ${settings}";
      User = cfg.user;
      SupplementaryGroups = [ "systemd-journal" storageGroup ];
      StandardInput = "socket";
      StandardOutput = "socket";
      StandardError = "journal";
      RuntimeMaxSec = 75;
      Nice = 10;
      IOSchedulingClass = "idle";
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      ProtectSystem = "strict";
      ProtectHome = "read-only";
      PrivateDevices = true;
      ProtectKernelTunables = true;
      ProtectControlGroups = true;
      RestrictNamespaces = true;
      InaccessiblePaths = [ "-/run/matrix-vault" "-/var/lib/matrix-vault" "-/run/docker.sock" "-/nix/var/nix/daemon-socket" ];
      IPAddressDeny = "any";
      IPAddressAllow = lib.mapAttrsToList (_: peer: peer.ip) reachable;
    };
  };
}
