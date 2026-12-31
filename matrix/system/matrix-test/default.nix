# matrix-test — build and test a checkout as root in a reserved NixOS VM.
# Use it: imports = [ …/matrix/system/matrix-test ];
# Set services.test-vm.user to the local developer's account.
{ lib, pkgs, ... }:
{
  imports = [ ../../../modules/system/services/test-vm ];
  environment.systemPackages = [
    (import ./client.nix { inherit pkgs lib; access = "/var/lib/matrix-test-control"; })
  ];
}
