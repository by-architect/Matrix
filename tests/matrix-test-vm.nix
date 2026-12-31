# pmc limited nix eval --impure --file tests/matrix-test-vm.nix
let
  pkgs = import <nixpkgs> { };
  inherit (pkgs) lib;
  evaluate = modules: (import (pkgs.path + "/nixos/lib/eval-config.nix") {
    inherit modules;
    system = pkgs.stdenv.hostPlatform.system;
  }).config;
  host = evaluate [
    ../matrix/system/matrix-test
    {
      users.users.builder.isNormalUser = true;
      services.test-vm.user = "builder";
      boot.isContainer = true;
      system.stateVersion = "26.11";
    }
  ];
  guest = evaluate [
    ../modules/system/services/test-vm/guest.nix
    { virtualisation = { cores = 2; memorySize = 4096; diskSize = 65536; }; }
  ];
  vm = guest.virtualisation;
  ssh = guest.services.openssh.settings;
  listener = host.systemd.sockets.matrix-test;
  proxy = host.systemd.services."matrix-test@";
  runner = host.systemd.services.matrix-test-vm;
  pool = host.systemd.sockets.matrix-test-vm;
  errors = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
in
assert lib.assertMsg (errors host == [ ]) (builtins.toJSON (errors host));
assert lib.elem "matrix-test" (map lib.getName host.environment.systemPackages);
assert listener.listenStreams == [ "/var/lib/matrix-test-control/control.sock" ];
assert listener.socketConfig.Accept && listener.socketConfig.SocketMode == "0600";
assert listener.socketConfig.SocketUser == "builder";
assert proxy.serviceConfig.IPAddressDeny == "any" && proxy.serviceConfig.IPAddressAllow == [ ];
assert pool.listenStreams == [ "/run/matrixtest.sock" ] && pool.socketConfig.SocketMode == "0600";
assert runner.requires == [ "matrix-test-vm.socket" ];
assert runner.wantedBy == [ ] && runner.serviceConfig.User == "matrix-test";
assert runner.serviceConfig.ProtectHome && runner.serviceConfig.ProtectSystem == "strict";
assert lib.elem "localhost" runner.serviceConfig.IPAddressDeny;
assert lib.hasInfix "manager.py" host.systemd.units."matrix-test-vm.service".text;
assert vm.sharedDirectories == { } && !vm.mountHostNixStore && !vm.useNixStoreImage;
assert !vm.graphics && !guest.services.xserver.enable;
assert vm.fileSystems."/nix/.ro-store".fsType == "erofs";
assert vm.writableStore && !vm.writableStoreUseTmpfs;
assert vm.forwardPorts == [ ] && lib.any (lib.hasInfix "$QEMU_NET_OPTS") vm.qemu.networkingOptions;
assert runner.serviceConfig.RuntimeDirectoryMode == "0700";
assert runner.serviceConfig.StateDirectoryMode == "0700";
assert guest.services.openssh.authorizedKeysFiles == [ "/run/matrix.pub" ];
assert ssh.AllowUsers == [ "root" ] && guest.services.qemuGuest.enable;
assert lib.any (lib.hasInfix "opt/matrix.pub") vm.qemu.options;
assert !ssh.PasswordAuthentication && !ssh.KbdInteractiveAuthentication;
assert ssh.PermitRootLogin == "prohibit-password" && ssh.DisableForwarding;
assert lib.elem "flakes" guest.nix.settings.experimental-features;
true
