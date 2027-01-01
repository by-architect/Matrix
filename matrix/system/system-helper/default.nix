# system-helper — edit the Matrix project and read diagnostics in the config shell.
# Use it: imports = [ …/matrix/system/system-helper ]; the flake does this for every NixOS host.
# Open matrix shell config from a checkout and run system-helper hosts to see the allowed machines.
{ config, lib, pkgs, ... }:
let
  name = config.networking.hostName;
  net = (import ../../helpers/network-helper.nix { }).forHost name;
  cfg = config.services.openshell;
  testVM = config.services ? test-vm && config.services.test-vm.user == cfg.user;
  testAccess = "/sandbox/.matrix-test";
  root = "/var/lib/matrix-system-helper";
  socket = "matrix-system-helper.socket";
  storageGroup = "matrix-system-helper";
  home = config.users.users.${cfg.user}.home;
  profile = config.home-manager.users.${cfg.user} or { };
  manager = profile.services.project-manager or { };
  projects = manager.projectsRoot or (profile.home.projectsDirectory or "${home}/Projects");
  # Use a private Nix store for local checks, just as in a project shell.
  nixConf = pkgs.writeTextDir "nix.conf" (lib.replaceStrings [ "@dataPath@" ] [ "/sandbox/.local" ]
    (builtins.readFile ../../../modules/server/t3code/project-nix.conf));
  # Only the host service gets the connection details. In particular, never
  # copy the network helper's complete records (which include keys).
  vault = import ../../helpers/vault.nix { };
  reachable = lib.mapAttrs (host: peer: {
    inherit (peer) ip user sshPort system;
  } // lib.optionalAttrs peer.seraph (
    let note = vault."host-${host}";
    in {
      adbPort = note.adbPort or 5555;
      androidUi = lib.elem host config.matrix.systemHelper.androidUi;
    }
      // lib.optionalAttrs ((note.adbSerial or null) != null) {
        adbSerialHash = builtins.hashString "sha256" note.adbSerial;
      }
  )) (lib.filterAttrs (_: peer: peer.nixos || peer.seraph) net.reachable);
  hasPhone = lib.any (peer: peer.system == "android") (lib.attrValues reachable);
  settings = pkgs.writeText "system-helper-hosts.json" (builtins.toJSON { inherit name reachable; });
  client = program: pkgs.writeScriptBin program
    ("#!${pkgs.python3}/bin/python3 -I\n" + builtins.readFile ./client.py);
in
{
  imports = [
    ../matrix ../../../modules/server/openshell
    (import ./storage.nix { inherit storageGroup home; })
  ];

  # The module editor reads options from the module selected with matrix config.
  options.matrix.systemHelper.androidUi = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    example = [ "phone" ];
    description = ''
      Reachable Android phones whose screen and launcher the config shell may inspect.
      A screenshot includes the visible display, which can contain private information.
    '';
  };

  # Hosts without a model relay still get a terminal and all diagnostics.
  config.services.openshell = {
    user = lib.mkDefault net.self.user;
    address = lib.mkDefault "127.0.0.1";
    dnsName = lib.mkDefault name;
    proxyKey = lib.mkDefault (config.services.cliproxyapi.apiKey or null);
    shells = [ {
      name = "config";
      packages = [ (client "system-helper") (client "matrix") ] ++ (with pkgs; [
        dockerTools.usrBinEnv git neovim ripgrep findutils gnugrep gnused gawk diffutils
        jq python3 nix nixfmt shellcheck
      ]) ++ (manager.sandboxPackages or [ ])
        ++ lib.optional testVM (import ../matrix-test/client.nix { inherit pkgs lib; access = testAccess; })
        ++ lib.optionals (cfg.proxyKey != null) [ pkgs.codex cfg.claudePackage ];
      skills = [ ../../skills/matrix ../../shell-skills/system-helper ];
      readOnlySkills = [ "system-helper" ];
      agentInstructions = ''
        Read /sandbox/skills/matrix/SKILL.md for Matrix development.
        The whole Matrix project is writable at /sandbox/Projects/Matrix. Edit the selected checkout under branches/.
        Use pmc limited for local checks. Leave host builds and activation to the user.
        Read /sandbox/skills/system-helper/SKILL.md before diagnosing a host.
        The local host's checkout at /sandbox/Matrix is read-only and may differ.
        Use only system-helper and the two matrix --log commands for host checks.
        Give the user commands for live repairs to run outside this shell.
      '' + lib.optionalString testVM ''
        Start test guests only at the user's request. Use matrix-test for guest root access.
        Default to minimal for builds and CLI work. Only request graphical profiles for UI tests.
        For a live desktop, give the user matrix-test view ID from status or matrix-test view --pick on the host.
        Keep guests until the owning shell exits or the user asks to stop them. Stop preserves disks and snapshots.
        Run matrix-test --help for builds, checkout copies, commands and logs.
        Keep host secrets out of the guest. Leave host activation to the user.
      '';
      environment = {
        LANG = "C.UTF-8";
        NIX_PATH = "nixpkgs=${pkgs.path}";
        NIX_CONF_DIR = "${nixConf}";
        NIX_CONFIG = "experimental-features = nix-command flakes";
      };
      paths = [
        { source = root; target = "/sandbox/.system-helper"; readOnly = true; }
        { source = "~/Matrix"; target = "/sandbox/Matrix"; readOnly = true; }
        # Share the same project root as pm shell, even when opened in a branch.
        # A machine may have only the deployed checkout.
        {
          source = "${projects}/Matrix";
          target = "/sandbox/Projects/Matrix";
          readOnly = false;
          optional = true;
        }
      ] ++ lib.optional testVM {
        source = "/var/lib/matrix-test-control";
        target = testAccess;
        readOnly = true;
      };
    } ];
  };

  # The same socket handles local checks and requests from the fixed SSH
  # receiver. Replacing a socket leaves the directory mount usable.
  config.environment.systemPackages = [ (client "matrix-system-helper-local") ];
  config.systemd.tmpfiles.rules = [ "d ${root} 0711 root root -" ];
  config.systemd.sockets.matrix-system-helper = {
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
  config.systemd.services.matrix-openshell-shell-config = {
    after = [ socket ] ++ lib.optionals testVM [ "matrix-test.socket" "matrix-test-vm.socket" ];
    requires = [ socket ] ++ lib.optionals testVM [ "matrix-test.socket" "matrix-test-vm.socket" ];
  };
  config.systemd.services."matrix-system-helper@" = {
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
      # Only the request service talks to the host's existing ADB server.
      IPAddressAllow = lib.mapAttrsToList (_: peer: peer.ip) reachable
        ++ lib.optional hasPhone "127.0.0.1/32";
    };
  };
}
