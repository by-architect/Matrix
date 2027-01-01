# Run with the fictional host records in test_system_helper.py.
{ nixpkgs ? <nixpkgs> }:
let
  pkgs = import nixpkgs { config.allowUnfree = true; };
  inherit (pkgs) lib;
  helper = ../matrix/system/system-helper;
  hardware = ../matrix/helpers/local-hardware.nix;
  projectsRoot = "/home/owner/Storage/Projects";
  proxy = "http://host.openshell.internal:3130";
  webBinaries = {
    matrix_tcp_curl = lib.getExe pkgs.curl;
    matrix_tcp_git = "${pkgs.git}/libexec/git-core/git-remote-http";
    matrix_tcp_glab = "${pkgs.glab}/bin/.glab-wrapped";
  };
  manager = import ../matrix/home/project-manager {
    inherit lib pkgs;
    config.services.project-manager.pmc.buildMemory = "25%";
  };
  testVM = ../matrix/system/matrix-test;
  hasVM = name: lib.elem name [ "nebuchadnezzar" "mjolnir" ];
  vmSettings = name: let net = (import ../matrix/helpers/network-helper.nix {}).forHost name; in {
    user = net.self.user;
    peers = lib.mapAttrs (_: peer: { inherit (peer) ip user sshPort; })
      (lib.filterAttrs (_: peer: peer.nixos) net.peers);
  };
  expectedPaths = withModel: [
    { source = "/var/lib/matrix-system-helper"; target = "/sandbox/.system-helper"; readOnly = true; }
    { source = "/home/owner/Matrix"; target = "/sandbox/Matrix"; readOnly = true; }
    {
      source = (if withModel then projectsRoot else "/home/owner/Projects") + "/Matrix";
      target = "/sandbox/Projects/Matrix";
      readOnly = false;
      optional = true;
    }
  ] ++ lib.optional withModel {
    source = "/var/lib/matrix-test-control";
    target = "/sandbox/.matrix-test";
    readOnly = true;
  };
  # Check the actual list of modules passed to nixosSystem, without loading
  # private hardware or evaluating the unrelated services on each machine.
  fleet = (import ../flake.nix).outputs {
    nixpkgs.lib = lib // { nixosSystem = args: args.modules; };
    nixpkgs-unstable = nixpkgs;
    home-manager.nixosModules.home-manager = { };
    nixup.lib.nixupSystem = args: args.modules;
  };
  evaluate = name: withModel: (import (nixpkgs + "/nixos/lib/eval-config.nix") {
    system = pkgs.stdenv.hostPlatform.system;
    specialArgs.pkgs-unstable = pkgs;
    modules = lib.optionals (hasVM name) [
      testVM
      { services.test-vm = vmSettings name; }
    ] ++ [
      helper
      ../matrix/system/nx-vault
      {
        options.home-manager = lib.mkOption {
          type = lib.types.attrs;
          default = lib.optionalAttrs withModel {
            users.owner.services.project-manager = {
              inherit projectsRoot;
              sandboxPackages = manager.options.services.project-manager.sandboxPackages.default;
            };
          };
        };
      }
      {
        boot.isContainer = true;
        system.stateVersion = "26.05";
        networking.hostName = name;
        matrix.systemHelper.androidUi = lib.optional withModel "logos";
        users.users.owner = { isNormalUser = true; uid = 1001; };
        services.matrix.monitor.enable = false;
        services.openshell = lib.mkIf withModel {
          proxyKey = "unused";
          proxyPort = 8017;
          selfCheck = false;
        };
        nixpkgs.overlays = [ (final: prev: {
          writeTextDir = file: text:
            assert file != ".curlrc" || text == "proxy = ${proxy}\n";
            prev.writeTextDir file text;
          writeShellScriptBin = file: text:
            assert file != "glab" || (lib.hasInfix "export HTTP_PROXY=${proxy} HTTPS_PROXY=${proxy} GLAB_GIT_PROTOCOL=https" text
              && lib.hasInfix ''exec ${builtins.unsafeDiscardStringContext (lib.getExe pkgs.glab)} "$@"'' text);
            prev.writeShellScriptBin file text;
          writeText = file: text:
            let
              count = lib.length (expectedPaths withModel);
              data = builtins.fromJSON (builtins.unsafeDiscardStringContext text);
            in
            assert file != "matrix-public-web.json" || (
              data.inbounds == [ { type = "http"; listen = "127.0.0.1"; listen_port = 3130; } ]
              && data.route.rules == [
                { port = [ 80 443 ]; invert = true; action = "reject"; }
                { action = "resolve"; }
                { ip_is_private = true; action = "reject"; }
                { ip_cidr = [ "100.64.0.0/10" "169.254.0.0/16" "fe80::/10" ]; action = "reject"; }
              ]
            );
            assert file != "system-helper-hosts.json" || (
              data.name == name && data.reachable == (if withModel then {
                logos = {
                  ip = "192.0.2.1"; sshPort = 2222; user = "phone"; system = "android";
                  adbPort = 5557; androidUi = true;
                  adbSerialHash = builtins.hashString "sha256" "example-usb";
                };
                mjolnir = { ip = "192.0.2.3"; sshPort = 2222; user = "server"; system = "nixos"; };
              } else { })
            );
            assert file != "openshell-config.json" || (
              lib.take count data.paths == expectedPaths withModel
              && lib.length data.paths == count + 2
              && (builtins.elemAt data.paths count).target == "/sandbox/skills/matrix"
              && !(builtins.elemAt data.paths count).readOnly
              && (lib.last data.paths).target == "/sandbox/skills/system-helper"
              && (lib.last data.paths).readOnly
              && lib.hasPrefix "/nix/store/" (lib.last data.paths).source
            );
            assert file != "openshell-config-skills.json" || (
              map (seed: baseNameOf seed.target) data == [ "matrix" ]
            );
            assert file != "openshell-config-policy.yaml" || (
              data.network_policies == lib.mapAttrs (_: path: {
                binaries = [ { inherit path; } ];
                endpoints = [ { host = "host.openshell.internal"; port = 3130; protocol = "tcp"; tls = "skip"; } ];
              }) webBinaries
              && lib.elem "/sandbox/skills/matrix" data.filesystem_policy.read_write
              && lib.elem "/sandbox/skills/system-helper" data.filesystem_policy.read_only
              && !lib.elem "/sandbox/skills/system-helper" data.filesystem_policy.read_write
              && !lib.elem "/sandbox/Matrix" data.filesystem_policy.read_write
            );
            prev.writeText file text;
        }) ];
      }
    ];
  }).config;
  check = name: withModel:
    let
      cfg = evaluate name withModel;
      shell = lib.findFirst (s: s.name == "config") null cfg.services.openshell.shells;
      units = cfg.systemd.services;
      sandbox = units.matrix-openshell-shell-config;
      socket = cfg.systemd.sockets.matrix-system-helper.socketConfig;
      service = units."matrix-system-helper@".serviceConfig;
      fileSocket = cfg.systemd.sockets.matrix-system-helper-read;
      reader = units."matrix-system-helper-read@".serviceConfig;
      group = "matrix-system-helper";
      checkWorker = kind: capabilities: let
        unit = "matrix-system-helper-${kind}";
        listener = cfg.systemd.sockets.${unit};
        access = listener.socketConfig;
        worker = units."${unit}@".serviceConfig;
        hidden = worker.InaccessiblePaths;
        text = cfg.systemd.units."${unit}@.service".text;
      in
        assert listener.listenStreams == [ "/run/${unit}.sock" ];
        assert access.Accept && access.SocketMode == "0660" && access.SocketGroup == group;
        assert access.SocketUser == "root" && access.MaxConnections == 2;
        assert worker.User == "root" && worker.NoNewPrivileges && worker.ProtectSystem == "strict";
        assert worker.PrivateNetwork && worker.RestrictAddressFamilies == [ "AF_UNIX" ];
        assert worker.PrivateDevices && worker.CapabilityBoundingSet == capabilities;
        assert worker.PrivateTmp == lib.elem kind [ "docker" "nix" ];
        assert lib.elem "-/run/matrix-vault" hidden && lib.elem "-/var/lib/matrix-vault" hidden;
        assert lib.elem "-/run/docker.sock" hidden == (kind != "docker");
        assert lib.elem "-/nix/var/nix/daemon-socket" hidden == (kind != "nix");
        assert lib.hasInfix "-host.py --storage ${kind}" text;
        assert lib.hasInfix "SocketGroup=${group}" cfg.systemd.units."${unit}.socket".text;
        true;
      errors = map (c: c.message) (lib.filter (c: !c.assertion) cfg.assertions);
    in
    assert lib.assertMsg (errors == [ ]) (builtins.toJSON errors);
    assert cfg.matrix.systemHelper.androidUi == lib.optional withModel "logos";
    assert !(units ? matrix-openshell-shell-system-helper);
    assert map (s: s.name) cfg.services.openshell.shells == [ "config" ];
    assert shell.skills == [ ../matrix/skills/matrix ../matrix/shell-skills/system-helper ];
    assert shell.providers == lib.optionals withModel [ "claude" "codex" ];
    assert !shell.network && !shell.autoCredentials && cfg.services.openshell.projectCredentials == { };
    assert builtins.attrNames shell.tcp == [ "curl" "git" "glab" ];
    assert lib.hasPrefix "/nix/store/" shell.environment.CURL_HOME;
    assert shell.environment.GIT_CONFIG_SYSTEM == "/etc/gitconfig";
    assert shell.environment.GIT_CONFIG_COUNT == "1" && shell.environment.GIT_CONFIG_KEY_0 == "http.proxy";
    assert shell.environment.GIT_CONFIG_VALUE_0 == proxy && !(shell.environment ? HTTPS_PROXY);
    assert lib.elem "matrix-public-web.service" sandbox.wants && lib.elem "matrix-public-web.service" sandbox.after;
    assert lib.hasInfix "matrix-public-web.json" units.matrix-public-web.serviceConfig.ExecStart;
    assert lib.all (pkg: lib.elem pkg (map lib.getName shell.packages))
      ([ "system-helper" "matrix" "gnugrep" "gnused" "neovim" "git" "curl" "glab" "nix" "ripgrep" ]
        ++ lib.optionals withModel [ "pm" "pmc" "codex" "claude-code" ]);
    assert shell.environment.EDITOR == "nvim" && lib.hasPrefix "nixpkgs=" shell.environment.NIX_PATH;
    assert shell.paths == expectedPaths withModel;
    assert lib.elem "matrix-test" (map lib.getName shell.packages) == withModel;
    assert lib.elem "matrix-test.socket" sandbox.requires == withModel;
    assert lib.hasInfix "matrix-test --help" shell.agentInstructions == withModel;
    assert lib.hasInfix "only at the user's request" shell.agentInstructions == withModel;
    assert lib.hasInfix "Default to minimal" shell.agentInstructions == withModel;
    assert withModel -> (lib.attrNames cfg.services.test-vm.peers == [ "mjolnir" ]
      && cfg.services.test-vm.peers.mjolnir == { ip = "192.0.2.3"; sshPort = 2222; user = "server"; }
      && cfg.systemd.sockets.matrix-test.socketConfig.SocketUser == "owner"
      && cfg.systemd.sockets.matrix-test.socketConfig.SocketMode == "0600"
      && lib.elem "matrix-test-vm.socket" sandbox.after);
    assert lib.hasInfix "openshell-config.json" sandbox.serviceConfig.ExecStart;
    assert lib.hasInfix "shell_skills.py" sandbox.preStart;
    assert lib.elem "matrix-system-helper.socket" sandbox.requires;
    assert socket.Accept && socket.SocketMode == "0600" && socket.SocketUser == "owner";
    assert lib.hasInfix "system-helper read /absolute/path" shell.agentInstructions;
    assert lib.elem "matrix-system-helper-read.socket" sandbox.requires;
    assert lib.elem "matrix-system-helper-read.socket" sandbox.after;
    assert fileSocket.listenStreams == [ "/var/lib/matrix-system-helper/read.sock" ];
    assert fileSocket.socketConfig.Accept && fileSocket.socketConfig.SocketMode == "0600";
    assert fileSocket.socketConfig.SocketUser == "owner";
    assert reader.User == "owner" && reader.NoNewPrivileges && reader.CapabilityBoundingSet == "";
    assert (reader.SupplementaryGroups or [ ]) == [ ];
    assert reader.ProtectSystem == "strict" && reader.ProtectHome == "read-only";
    assert reader.PrivateDevices && reader.PrivateNetwork && reader.RestrictAddressFamilies == [ "AF_UNIX" ];
    assert lib.elem "-/run/matrix-vault" reader.InaccessiblePaths;
    assert lib.elem "-/var/lib/matrix-vault" reader.InaccessiblePaths;
    assert lib.hasInfix "-read_file.py" cfg.systemd.units."matrix-system-helper-read@.service".text;
    assert service.User == "owner" && service.NoNewPrivileges && service.ProtectSystem == "strict";
    assert service.ProtectHome == "read-only" && service.IPAddressDeny == "any";
    assert lib.elem "127.0.0.1/32" service.IPAddressAllow == withModel;
    assert service.PrivateDevices && !(lib.elem "android-tools" (map lib.getName shell.packages));
    assert service.CapabilityBoundingSet == "" && service.SupplementaryGroups == [ "systemd-journal" group ];
    assert lib.elem "-/run/docker.sock" service.InaccessiblePaths;
    assert lib.elem "-/nix/var/nix/daemon-socket" service.InaccessiblePaths;
    assert cfg.users.groups.${group}.members == [ ];
    assert !(lib.elem group cfg.users.users.owner.extraGroups);
    assert checkWorker "du" [ "CAP_DAC_READ_SEARCH" ];
    assert units."matrix-system-helper-du@".environment.HOME == "/home/owner";
    assert checkWorker "docker" "";
    assert checkWorker "btrfs" [ "CAP_SYS_ADMIN" ];
    assert checkWorker "nix" "";
    assert checkWorker "lsof" [ "CAP_DAC_READ_SEARCH" "CAP_SYS_PTRACE" ];
    assert lib.hasInfix "system-helper-hosts.json" cfg.systemd.units."matrix-system-helper@.service".text;
    assert withModel || (
      !(units.matrix-server-openshell-setup.environment ? CLIPROXYAPI_API_KEY)
      && cfg.virtualisation.oci-containers.containers.matrix-server-openshell.ports == [ "127.0.0.1:8016:8016" ]
    );
    true;
in
assert lib.attrNames fleet.nixosConfigurations == [ "mjolnir" "nebuchadnezzar" "osiris" ];
assert lib.attrNames fleet.nixupConfigurations == [ "logos" ];
assert lib.all (modules: lib.elem helper modules) (lib.attrValues fleet.nixosConfigurations);
assert lib.all (modules: !(lib.elem helper modules)) (lib.attrValues fleet.nixupConfigurations);
assert lib.all (modules: lib.elem hardware modules) (lib.attrValues fleet.nixosConfigurations);
assert lib.all (modules: !(lib.elem hardware modules)) (lib.attrValues fleet.nixupConfigurations);
assert hasVM "mjolnir" && (vmSettings "mjolnir").user == "server";
assert lib.attrNames (vmSettings "mjolnir").peers == [ "nebuchadnezzar" ];
assert hasVM "nebuchadnezzar" && !(hasVM "osiris");
assert check "nebuchadnezzar" true;
assert check "osiris" false;
true
