# Load an existing nixos-generate-config file without editing it on the host.
# Give the wrapper a stable module key so multiple imports of the same file merge only once.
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
{ _file = toString file; key = toString file; } // (
  if hardware ? config then hardware // { config = clean hardware.config; }
  else clean hardware
)
