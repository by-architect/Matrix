# test-vm — a pool of NixOS guests reserved on request by individual shells.
# Use it: imports = [ …/modules/system/services/test-vm ];
# Set services.test-vm.user to the developer who may become root in the guests.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.test-vm;
  access = "/var/lib/matrix-test-control";
  host = config.networking.hostName;
  routes = pkgs.writeText "test-vm-routes.json" (builtins.toJSON { inherit host; inherit (cfg) peers; });
  settings = pkgs.writeText "test-vm-images.json" (builtins.toJSON {
    inherit host;
    inherit (cfg) memorySize cores diskSize maxGuests;
    images = import ./images.nix { inherit lib pkgs cfg; };
  });
  restricted = {
    NoNewPrivileges = true;
    CapabilityBoundingSet = "";
    ProtectSystem = "strict";
    PrivateTmp = true;
    ProtectKernelTunables = true;
    ProtectControlGroups = true;
    InaccessiblePaths = [ "-/run/matrix-vault" "-/var/lib/matrix-vault" "-/run/docker.sock" "-/nix/var/nix/daemon-socket" ];
  };
in
{
  options.services.test-vm = {
    user = lib.mkOption {
      type = lib.types.str;
      description = "Local user with root access to the test guests.";
    };
    peers = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          ip = lib.mkOption { type = lib.types.str; description = "Trusted peer address."; };
          user = lib.mkOption { type = lib.types.str; description = "Peer login user."; };
          sshPort = lib.mkOption { type = lib.types.port; description = "Peer SSH port."; };
        };
      });
      default = { };
      description = "Other hosts that accept test reservations over SSH.";
    };
    maxGuests = lib.mkOption {
      type = lib.types.ints.positive;
      default = 4;
      description = "Maximum running VMs on this host, including both network nodes.";
    };
    cores = lib.mkOption {
      type = lib.types.ints.positive;
      default = 2;
      description = "Virtual CPU cores per guest.";
    };
    memorySize = lib.mkOption {
      type = lib.types.ints.positive;
      default = 4096;
      description = "Guest memory in MiB.";
    };
    diskSize = lib.mkOption {
      type = lib.types.ints.positive;
      default = 65536;
      description = "Maximum size of each sparse guest disk in MiB.";
    };
  };

  config = {
    users.groups.matrix-test = { };
    users.users.matrix-test = { isSystemUser = true; group = "matrix-test"; };
    systemd.tmpfiles.rules = [ "d ${access} 0711 root root -" ];
    # Only the first directory is mounted in OpenShell. The second socket
    # lets the host account attach to a desktop owned by another shell.
    systemd.sockets.matrix-test = {
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "${access}/control.sock" "/var/lib/matrix-test-view/control.sock" ];
      socketConfig = {
        Accept = true;
        SocketUser = cfg.user;
        SocketMode = "0600";
        DirectoryMode = "0711";
        MaxConnections = 64;
        TriggerLimitIntervalSec = 0;
      };
    };
    systemd.services."matrix-test@" = {
      description = "Route a Matrix test request";
      path = [ pkgs.socat pkgs.openssh ];
      environment.HOME = config.users.users.${cfg.user}.home;
      serviceConfig = restricted // {
        User = cfg.user;
        StandardInput = "socket";
        StandardOutput = "socket";
        StandardError = "journal";
        ExecStart = "${pkgs.python3}/bin/python3 -I ${./route.py} ${routes}";
        ProtectHome = "read-only";
        PrivateDevices = true;
        IPAddressDeny = "any";
        IPAddressAllow = lib.mapAttrsToList (_: peer: peer.ip) cfg.peers;
      };
    };

    environment.systemPackages = [
      (pkgs.writeShellScriptBin "matrix-test-local" ''
        exec ${pkgs.socat}/bin/socat STDIO UNIX-CONNECT:/run/matrixtest.sock
      '')
      (pkgs.writeShellScriptBin "matrix-test-view-local" ''
        exec ${pkgs.socat}/bin/socat STDIO UNIX-CONNECT:/run/matrixtest-view.sock
      '')
    ];
    systemd.sockets.matrix-test-vm = {
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "/run/matrixtest.sock" "/run/matrixtest-view.sock" ];
      socketConfig = { SocketUser = cfg.user; SocketMode = "0600"; };
    };
    systemd.services.matrix-test-vm = {
      description = "Manage reserved NixOS test guests";
      requires = [ "matrix-test-vm.socket" ];
      after = [ "matrix-test-vm.socket" ];
      path = [ pkgs.socat pkgs.qemu-utils pkgs.e2fsprogs pkgs.coreutils ];
      serviceConfig = restricted // {
        User = "matrix-test";
        SupplementaryGroups = [ "kvm" ];
        StateDirectory = "matrix-test";
        StateDirectoryMode = "0700";
        RuntimeDirectory = "matrixtest";
        RuntimeDirectoryMode = "0700";
        UMask = "0077";
        ExecStart = "${pkgs.python3}/bin/python3 -I ${./manager.py} ${settings}";
        ProtectHome = true;
        IPAddressDeny = [
          "localhost" "link-local" "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16"
          "100.64.0.0/10" "fc00::/7"
        ];
        DevicePolicy = "closed";
        DeviceAllow = [ "/dev/kvm rw" ];
        Nice = 10;
      };
    };
  };
}
