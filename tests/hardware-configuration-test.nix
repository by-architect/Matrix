# Evaluate the hardware import on the pinned NixOS without a machine or vault.
# pmc limited nix eval --impure --file tests/hardware-configuration-test.nix
let
  nixpkgs = (builtins.getFlake (toString ../.)).inputs.nixpkgs;
  load = import ../matrix/helpers/hardware-configuration.nix;
  sample = builtins.toFile "hardware-configuration.nix" ''
    { lib, modulesPath, pkgs, ... }: {
      imports = [ (modulesPath + "/installer/scan/not-detected.nix") ];
      boot.initrd.systemd.enable = lib.mkDefault true;
      boot.initrd.systemd.extraBin.shell = "''${pkgs.bash}/bin/bash";
      boot.initrd.availableKernelModules = [ "nvme" ];
      fileSystems."/" = { device = "/dev/disk/by-label/sample"; fsType = "ext4"; };
      nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
    }
  '';
  system = nixpkgs.lib.nixosSystem {
    modules = [
      (load sample)
      { system.stateVersion = "25.05"; boot.loader.grub.devices = [ "/dev/sda" ]; }
    ];
  };
  inherit (system) config options;
in
assert !(options.boot.initrd.systemd.enable.isDefined or false);
assert config.boot.initrd.systemd.extraBin.shell == "${system.pkgs.bash}/bin/bash";
assert builtins.elem "nvme" config.boot.initrd.availableKernelModules;
assert config.fileSystems."/".device == "/dev/disk/by-label/sample";
assert builtins.all (check: check.assertion) config.assertions;
true
