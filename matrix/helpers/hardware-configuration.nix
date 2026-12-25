# Load an existing nixos-generate-config file without editing it on the host.
# Use it: imports = [ (import ../../matrix/helpers/hardware-configuration.nix /etc/nixos/hardware-configuration.nix) ];
file:
{ config, lib, pkgs, modulesPath, ... }@args:
let
  source = import file;
  hardware = if builtins.isFunction source then source args else source;

  # NixOS 26.11 always uses systemd in the initrd. Even an old mkDefault
  # definition of the switch fails evaluation. Keep all its sibling settings.
  clean = settings:
    if settings ? boot.initrd.systemd.enable then
      lib.updateManyAttrsByPath [ {
        path = [ "boot" "initrd" "systemd" ];
        update = systemd: builtins.removeAttrs systemd [ "enable" ];
      } ] settings
    else settings;
in
{ _file = toString file; } // (
  if hardware ? config then hardware // { config = clean hardware.config; }
  else clean hardware
)
