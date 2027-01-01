{ lib, ... }:
let vault = import ../../matrix/helpers/vault.nix {};
in {
  imports = [
    ../../matrix/system/machine.nix
    ../../matrix/system/tailscale.nix
  ];
  networking.hostName = "osiris";
  matrix.machine = {
    access = "none";
  };
  programs.tailscale.authKey = vault."key-tailscale".key;
  users.users.${vault.host-osiris.user}.hashedPassword = vault.host-osiris.hashedPassword;
}
