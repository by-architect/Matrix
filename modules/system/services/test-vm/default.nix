# test-vm — an on-demand NixOS build machine with a private local SSH socket.
# Use it: imports = [ …/modules/system/services/test-vm ];
# Set services.test-vm.user to the local user who may become root in the guest.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.test-vm;
  access = "/var/lib/matrix-test-access";
  work = "/var/cache/matrix-test";
  # QEMU requires an absolute Unix socket path. Keep the forwarding rule's
  # '-' separator out of the path and let systemd clean it up on exit.
  runtime = "matrixtest";
  socket = "/run/${runtime}/ssh.sock";
  cleanup = "rm -f store.img matrix-test.qcow2";
  guest = import (pkgs.path + "/nixos/lib/eval-config.nix") {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      ./guest.nix
      { virtualisation = { inherit (cfg) cores memorySize diskSize; }; }
    ];
  };
  # Wait for the guest, not just QEMU's listening socket. The first SSH
  # connection stays queued in systemd while the image and guest start.
  ready = pkgs.writeShellScript "wait-for-test-vm" ''
    while [[ -n ''${MAINPID:-} ]] && kill -0 "$MAINPID" 2>/dev/null; do
      if ${pkgs.coreutils}/bin/timeout 3 ${pkgs.socat}/bin/socat -u UNIX-CONNECT:${socket},readbytes=4 - 2>/dev/null |
          ${pkgs.gnugrep}/bin/grep -qm1 '^SSH-'; then
        exit 0
      fi
      sleep 1
    done
    echo "The VM launcher exited before guest SSH was ready." >&2
    exit 1
  '';
in
{
  options.services.test-vm = {
    user = lib.mkOption {
      type = lib.types.str;
      description = "Local user with root access to the test guest.";
    };
    cores = lib.mkOption {
      type = lib.types.ints.positive;
      default = 2;
      description = "Virtual CPU cores.";
    };
    memorySize = lib.mkOption {
      type = lib.types.ints.positive;
      default = 4096;
      description = "Guest memory in MiB.";
    };
    diskSize = lib.mkOption {
      type = lib.types.ints.positive;
      default = 65536;
      description = "Maximum size of the disposable guest disk in MiB.";
    };
  };

  config = {
    users.groups.matrix-test = { };
    users.users.matrix-test = { isSystemUser = true; group = "matrix-test"; };

    # Only this directory is visible to the client. The owner can read the
    # identity but cannot replace the listener or the public key.
    systemd.tmpfiles.rules = [ "d ${access} 0711 root root -" ];
    systemd.services.matrix-test-key = {
      description = "Prepare the local test VM login";
      wantedBy = [ "multi-user.target" ];
      path = [ pkgs.openssh ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      script = ''
        cd ${access}
        if [ ! -f id ]; then
          ssh-keygen -q -t ed25519 -N "" -C test-vm -f id
        fi
        chmod 0644 id.pub
        chmod 0400 id
        chown -- ${lib.escapeShellArg cfg.user} id
      '';
    };

    systemd.sockets.matrix-test = {
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "${access}/ssh.sock" ];
      socketConfig = {
        Accept = true;
        SocketUser = cfg.user;
        SocketMode = "0600";
        DirectoryMode = "0711";
        MaxConnections = 16;
      };
    };
    systemd.services."matrix-test@" = {
      description = "Connect to the local NixOS test guest";
      requires = [ "matrix-test-vm.service" ];
      after = [ "matrix-test-vm.service" ];
      serviceConfig = {
        User = "matrix-test";
        StandardInput = "socket";
        StandardOutput = "socket";
        ExecStart = "${pkgs.socat}/bin/socat STDIO UNIX-CONNECT:${socket}";
        RestrictAddressFamilies = [ "AF_UNIX" ];
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
      };
    };

    systemd.services.matrix-test-vm = {
      description = "Disposable NixOS build VM";
      requires = [ "matrix-test-key.service" ];
      after = [ "matrix-test-key.service" ];
      environment = {
        TMPDIR = work;
        USE_TMPDIR = "1";
        QEMU_NET_OPTS = "ipv6=off,hostfwd=unix:${socket}-:22";
      };
      # Start from a clean disk on every boot. Keep it for the whole session,
      # including between SSH connections. Never reuse an old store overlay.
      preStart = cleanup;
      postStop = cleanup;
      serviceConfig = {
        User = "matrix-test";
        SupplementaryGroups = [ "kvm" ];
        CacheDirectory = "matrix-test";
        CacheDirectoryMode = "0700";
        RuntimeDirectory = runtime;
        RuntimeDirectoryMode = "0700";
        WorkingDirectory = work;
        UMask = "0077";
        ExecStart = lib.getExe guest.config.system.build.vm;
        ExecStartPost = ready;
        TimeoutStartSec = "5min";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        # QEMU's user network can otherwise reach host listeners via 10.0.2.2.
        IPAddressDeny = [
          "localhost" "link-local" "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16"
          "100.64.0.0/10" "fc00::/7"
        ];
        DevicePolicy = "closed";
        DeviceAllow = [ "/dev/kvm rw" ];
        CapabilityBoundingSet = "";
        Nice = 10;
      };
    };
  };
}
