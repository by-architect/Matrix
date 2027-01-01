{ lib, ... }:
let vault = import ../../matrix/helpers/vault.nix {};
in {
  imports = [
    ../../matrix/system/machine.nix
    ../../matrix/system/tailscale.nix
    ../../matrix/system/ssh.nix
  ];
  networking.hostName = "samsung";
  matrix.machine = {
    system = "android";
    architecture = "aarch64";
    access = "none";
  };
  programs.tailscale.authKey = vault."key-tailscale-samsung".key;
  services.ssh.ownHostKey = vault."ssh-host-samsung".key;
}
