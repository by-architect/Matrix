{ lib, ... }:
let
  vault = import ../../matrix/helpers/vault.nix {};
  private = import ../../matrix/helpers/private-settings.nix { inherit vault; };
  user = vault.host-mjolnir.user;
  home = "/home/${user}";
in {
  imports = [
    ../../matrix/system/machine.nix
    ../../matrix/system/tailscale.nix
    ../../modules/server/synapse/github.nix
    ../../modules/server/karakeep/rss.nix
    ../../modules/server/assistant
    ../../modules/server/assistant/reminders.nix
  ];
  networking.hostName = "mjolnir";
  matrix.machine = {
    access = "all";
  };
  programs.tailscale.authKey = vault."key-tailscale".key;
  services.synapse.bridges.github = {
    inherit (private.services) repos follow;
    issueCommentOwners = if private.services.githubOwners == [ ]
      then [ private.github.user ] else private.services.githubOwners;
  };
  services.karakeep.rss = {
    inherit (private.services) lists feedGroups;
  };
  services.assistant.rooms = private.services.assistantRooms;
  services.assistant.reminders.calendars = private.services.calendars;
  services.nextcloud.users.${private.primary.user}.password = private.primary.password;
  services.nextcloud.users.${private.secondary.user}.storageRoot = private.services.secondaryRoot;
  services.synapse.bridges.postmoogle.fetch.accounts =
    builtins.mapAttrs (_: name: { address = vault.${name}.mail; }) private.accounts.mailboxes;
  services.vaultwarden.publicDomain = vault."config-server-vaultwarden-admin".domain;
  home-manager.users.${user} = {
    home.homeDirectory = home;
    services.git-sync.repos = [
      { name = "Matrix"; url = "https://github.com/by-architect/Matrix"; branch = "main"; fastForwardOnly = true; path = "${home}/Matrix"; interval = "30min"; }
    ];
  };
}
