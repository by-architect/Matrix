# vdirsyncer — keeps a local copy of the Nextcloud calendars and tasks.
#
# How it works:
#   1. Writes ~/.config/vdirsyncer/config: Nextcloud (CalDAV) on one side,
#      a folder of .ics files (calendarPath) on the other.
#   2. The login (nextcloudUser, nextcloudPassword) comes from the vault in
#      the host file, so no password is written in the repo. The password
#      does end up readable in the Nix store.
#   3. This only writes the config. The vdirsyncer-sync service runs the
#      sync; khal and todoman read the folder.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/vdirsyncer ];
#              with the server and the login: programs.vdirsyncer = { nextcloudUrl = "…";
#              nextcloudUser = vault."<item>".user; nextcloudPassword = vault."<item>".password; };
# Settings:    nextcloudUser and nextcloudPassword, in the host file from the vault
{ config, pkgs, lib, ... }:
let
  cfg = config.programs.vdirsyncer;
  configFile = pkgs.writeText "vdirsyncer-config" ''
    [general]
    status_path = "${cfg.statePath}"
    [pair nextcloud_calendar]
    a = "nextcloud_local"
    b = "nextcloud_remote"
    collections = ["from a", "from b"]
    metadata = ["displayname", "color"]
    [storage nextcloud_local]
    type = "filesystem"
    path = "${cfg.calendarPath}/"
    fileext = ".ics"
    [storage nextcloud_remote]
    type = "caldav"
    url = "${cfg.nextcloudUrl}"
    username = "${cfg.nextcloudUser}"
    password = "${cfg.nextcloudPassword}"
  '';
in
{
  options.programs.vdirsyncer = {
    nextcloudUrl = lib.mkOption {
      type = lib.types.str;
      description = "The Nextcloud CalDAV address, ending in /remote.php/dav/.";
    };
    nextcloudUser = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "Nextcloud user name to log in as. Private: set it in the host file from the vault.";
    };
    nextcloudPassword = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Nextcloud app password, written in plaintext into the Nix store. Private: set it in the host file from the vault.";
    };
    calendarPath = lib.mkOption {
      type = lib.types.str;
      default = "${config.xdg.dataHome}/calendars";
      description = "Local folder the calendars are synced into.";
    };
    statePath = lib.mkOption {
      type = lib.types.str;
      default = "${config.xdg.dataHome}/vdirsyncer/status";
      description = "Where vdirsyncer keeps its sync state between runs.";
    };
  };
  config = {
    assertions = [{
      assertion = cfg.nextcloudPassword != null;
      message = "programs.vdirsyncer.nextcloudPassword is not set: set it in the host file from the vault.";
    }];
    home.packages = [ cfg.package ];
    home.file.".config/vdirsyncer/config".source = configFile;
    home.activation.vdirsyncerDirs =
      lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        $DRY_RUN_CMD mkdir -p $VERBOSE_ARG "${cfg.calendarPath}" "${cfg.statePath}"
      '';
  };
}
