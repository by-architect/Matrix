# virtual-box — the VirtualBox app for virtual machines.
#
# Also adds the main user to the vboxusers group.
#
# Use it:      import it in a host: imports = [ …/modules/system/apps/virtual-box ];
# Settings:    user, the main user, in the host file
{ lib, config, pkgs, system, ... }:
let
  cfg = config.programs.virtual-box;
in
{
  options.programs.virtual-box.user = lib.mkOption {
    type = lib.types.str;
    description = "The main user, who may run virtual machines (the vboxusers group). Set it in the host file.";
  };

  config = {
    virtualisation.virtualbox.host.enable = true;
    users.extraGroups.vboxusers.members = [ cfg.user ];
  };
}
