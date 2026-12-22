# thunderbird — the Thunderbird mail app.
#
# How it works:
#   1. Installs Thunderbird and nothing else: home-manager's
#      programs.thunderbird.package, which the host file may set to a copy
#      that goes through the VPN. It creates its own profile (accounts and
#      mail) on first run.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/thunderbird ];
{ config, ... }:

let
  cfg = config.programs.thunderbird;
in
{
  config = {
    home.packages = [ cfg.package ];

    # No profile is linked on purpose: a profile holds the mailboxes, which
    # would end up in the repo and the Nix store.
  };
}
