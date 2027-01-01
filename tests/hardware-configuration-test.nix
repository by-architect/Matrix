# Evaluate the hardware import on the pinned NixOS without a machine or vault.
# pmc limited nix eval --impure --file tests/hardware-configuration-test.nix
let
  nixpkgs = (builtins.getFlake (toString ../.)).inputs.nixpkgs;
  load = import ../matrix/helpers/hardware-configuration.nix;
  sample = extra: builtins.toFile "hardware-configuration.nix" ''
    { lib, modulesPath, pkgs, ... }: {
      imports = [
        ${extra}
        (modulesPath + "/installer/scan/not-detected.nix")
      ];
      boot.initrd.systemd.enable = lib.mkDefault true;
      boot.initrd.systemd.extraBin.shell = "''${pkgs.bash}/bin/bash";
      boot.initrd.availableKernelModules = [ "nvme" ];
      fileSystems."/" = { device = "/dev/disk/by-label/sample"; fsType = "ext4"; };
      boot.initrd.luks.devices.swap = {
        device = "/dev/disk/by-uuid/encrypted-swap";
        crypttabExtraOpts = [ "tpm2-device=auto" ];
      };
      swapDevices = [
        { device = "/dev/disk/by-uuid/unlocked-swap"; }
        { device = "/var/lib/swapfile"; size = 48 * 1024; }
      ];
      nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
    }
  '';
  systemWith = hardware: nixpkgs.lib.nixosSystem {
    modules = [
      # A previously migrated main/host may still import the generated file.
      (load hardware)
      (load hardware)
      { system.stateVersion = "25.05"; boot.loader.grub.devices = [ "/dev/sda" ]; }
    ];
  };
  system = systemWith (sample "");
  inherit (system) config options;

  host = import ../hosts/nebuchadnezzar {
    inherit (system) pkgs;
    inherit (nixpkgs) lib;
    config = { };
    inputs = { };
    system = "x86_64-linux";
    pkgs-unstable = system.pkgs;
    hostName = "nebuchadnezzar";
  };
  hibernation = ../scripts/hardware/hibernation.nix;
  zram = ../modules/system/hardware/common/zram.nix;
  laptopSystem = systemWith (sample "(\n${builtins.readFile hibernation}\n)");
  laptopWith = extra: (laptopSystem.extendModules {
    modules = [ zram { hardware.zram = host.hardware.zram; } extra ];
  }).config;
  laptop = laptopWith { };
  fileOnly = laptopWith { swapDevices = nixpkgs.lib.mkForce [ { device = "/var/lib/swapfile"; } ]; };
  twoPartitions = laptopWith { swapDevices = [ { device = "/dev/disk/by-uuid/another-swap"; } ]; };
in
assert !(options.boot.initrd.systemd.enable.isDefined or false);
assert config.boot.initrd.systemd.extraBin.shell == "${system.pkgs.bash}/bin/bash";
assert builtins.elem "nvme" config.boot.initrd.availableKernelModules;
assert config.fileSystems."/".device == "/dev/disk/by-label/sample";
assert builtins.all (check: check.assertion) config.assertions;
assert config.boot.resumeDevice == "" && builtins.all (s: s.priority == null) config.swapDevices;
assert !(builtins.elem hibernation host.imports) && builtins.elem zram host.imports;
assert laptop.boot.initrd.luks.devices.swap.crypttabExtraOpts == [ "tpm2-device=auto" ];
assert builtins.elem "resume=/dev/disk/by-uuid/unlocked-swap" laptop.boot.kernelParams;
assert laptop.zramSwap.priority == 100 && laptop.zramSwap.memoryPercent == 150;
assert map (s: s.priority) laptop.swapDevices == [ null 10 ];
assert (builtins.elemAt laptop.swapDevices 1).size == 48 * 1024;
assert nixpkgs.lib.hasInfix "/var/lib/swapfile none swap defaults,pri=10" laptop.environment.etc.fstab.text;
assert fileOnly.boot.resumeDevice == "" && twoPartitions.boot.resumeDevice == "";
assert builtins.all (check: check.assertion) laptop.assertions;
true
