# discord — the Discord desktop app, reaching Discord the way the host file says.
#
# How it works:
#   1. Installs Discord (a non-free package: nixpkgs.config.allowUnfree,
#      on in every host file): home-manager's programs.discord.package.
#   2. The provider blocks Discord by name, so the host file sets that
#      package to a copy that starts through the DPI proxy or the VPN
#      (matrix/helpers/app-network-helper.nix). Left as it is, Discord
#      connects only where it is not blocked.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/discord ];
#              through the DPI proxy: programs.discord.package = appNetwork.wrap { proxy = true; } pkgs.discord;
{ config, ... }:

let
  cfg = config.programs.discord;
in
{
  config = {
    home.packages = [ cfg.package ];
  };
}
