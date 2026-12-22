# docker — the Docker service and its command line.
#
# Also adds `users` to the docker group, so docker works for them without sudo.
#
# Use it:      import it in a host: imports = [ …/modules/system/apps/docker ];
# Settings:    users (the machine's main user), in the host file
{ lib, config, pkgs, ... }:
let
  cfg = config.programs.docker;
in
{
  options.programs.docker.users = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    example = [ "alice" ];
    description = "Users added to the docker group, so docker works for them without sudo.";
  };

  config = {
    virtualisation.docker.enable = true;

    users.users = lib.genAttrs cfg.users (_: { extraGroups = [ "docker" ]; });
  };
}
