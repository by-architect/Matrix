# common — the folder every server app here keeps its data under:
# ~/Storage/Data/AppData/server, owned by the main user.
#
# How it works:
#   1. Server apps run as their own system users. The home folder's usual
#      700 mode stops them from even passing through it, so it gets bare
#      traversal (execute only): they reach the subfolders they are given,
#      but cannot list or read anything else in the home folder.
#   2. The shared AppData/server folder belongs to the main user, not root:
#      systemd-tmpfiles refuses to create anything below a folder whose owner
#      differs from its parent's ("unsafe path transition"), which would
#      silently block every app's own folder rule under it.
#
# Every server app imports this file itself; nothing to import by hand.
# Settings:    services.serverApps.user, the main user, in the host file
{ config, lib, ... }:
let
  cfg = config.services.serverApps;
  home = config.users.users.${cfg.user}.home;
in
{
  options.services.serverApps.user = lib.mkOption {
    type = lib.types.str;
    description = "The main user, whose home holds the shared AppData/server folder. Set it in the host file.";
  };

  config.systemd.tmpfiles.rules = [
    "m ${home} 0701 ${cfg.user} users -"
    "d ${home}/Storage/Data/AppData/server 0755 ${cfg.user} users -"
    "z ${home}/Storage/Data/AppData/server 0755 ${cfg.user} users -"
  ];
}
