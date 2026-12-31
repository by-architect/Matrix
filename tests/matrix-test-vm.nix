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
  errors = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
in
assert lib.assertMsg (errors host == [ ]) (builtins.toJSON (errors host));
assert lib.elem "matrix-test" (map lib.getName host.environment.systemPackages);
assert listener.listenStreams == [ "/var/lib/matrix-test-access/ssh.sock" ];
assert listener.socketConfig.Accept && listener.socketConfig.SocketMode == "0600";
assert listener.socketConfig.SocketUser == "builder";
assert proxy.requires == [ "matrix-test-vm.service" ] && proxy.after == proxy.requires;
assert proxy.serviceConfig.RestrictAddressFamilies == [ "AF_UNIX" ];
assert runner.wantedBy == [ ] && runner.serviceConfig.User == "matrix-test";
assert runner.serviceConfig.ProtectHome && runner.serviceConfig.ProtectSystem == "strict";
assert lib.elem "localhost" runner.serviceConfig.IPAddressDeny;
assert runner.serviceConfig.ExecStart == lib.getExe guest.system.build.vm;
assert lib.hasInfix "run-matrix-test-vm" host.systemd.units."matrix-test-vm.service".text;
assert vm.sharedDirectories == { } && !vm.mountHostNixStore && vm.useNixStoreImage;
assert vm.writableStore && !vm.writableStoreUseTmpfs;
assert vm.forwardPorts == [ ] && lib.any (lib.hasInfix "hostfwd=unix:ssh.sock-:22") vm.qemu.networkingOptions;
assert vm.credentials."ssh.authorized_keys.root".source == "/var/lib/matrix-test-access/id.pub";
assert !ssh.PasswordAuthentication && !ssh.KbdInteractiveAuthentication;
assert ssh.PermitRootLogin == "prohibit-password" && ssh.DisableForwarding;
assert lib.elem "flakes" guest.nix.settings.experimental-features;
true
