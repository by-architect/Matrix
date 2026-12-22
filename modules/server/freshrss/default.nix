# freshrss — a web RSS reader, using the NixOS FreshRSS service.
#
# How it works:
#   1. Runs FreshRSS with a SQLite database in `dataPath`.
#   2. nginx serves it on this machine's Tailscale address, at `port`.
#   3. Its first user is `admin`, from the vault.
#
# Use it:      import it in a host: imports = [ …/modules/server/freshrss ];
# Settings:    admin.username and admin.password, the login, in the host file
#              from the vault.
{ config, pkgs, lib, ... }:
let
  serverUser = config.services.freshrss.admin;
  serverPasswordFile = pkgs.writeText "freshrss-admin-password" serverUser.password;
in
{
  imports = [ ../common.nix ];   # the shared AppData/server folder
  options.services.freshrss = {
    address = lib.mkOption {
      type = lib.types.str;
      example = "100.64.0.1";
      description = ''
        This machine's Tailscale address: nginx serves FreshRSS there, and it is its base URL. Set
        it in the host file (from the vault).
      '';
    };

    owner = lib.mkOption {
      type = lib.types.str;
      description = ''
        The user FreshRSS's data folder belongs to: the machine's main user. FreshRSS itself runs
        as `user` (NixOS's own option), which reaches the folder through the users group.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8002;
      description = "Host port FreshRSS is served on.";
    };

    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/freshrss";
      description = ''
        Folder where FreshRSS keeps its data.

        A SQLite database of feeds, articles and what has been read.
      '';
    };

    admin = {
      username = lib.mkOption {
        type = lib.types.str;
        description = ''
          Name of FreshRSS's first user, its admin.

          Private: set it in the host file from the vault.
        '';
      };

      password = lib.mkOption {
        type = lib.types.str;
        description = ''
          Password of that user.

          Private: set it in the host file from the vault.
        '';
      };
    };
  };

  config = {
  services.freshrss = {
    enable = true;
    database = {
      type = "sqlite";
    };
    baseUrl = "http://${config.services.freshrss.address}:${toString config.services.freshrss.port}";
    defaultUser = serverUser.username;
    passwordFile = "${serverPasswordFile}";
    virtualHost = "freshrss";
    dataDir = lib.mkDefault config.services.freshrss.dataPath;
  };


  # Configure nginx for FreshRSS
  services.nginx = {
    enable = true;
    virtualHosts."freshrss" = {
      listen = [
        { addr = config.services.freshrss.address; port = config.services.freshrss.port; }
      ];
    };
  };

  # Open firewall ports
  networking.firewall.allowedTCPPorts = [ config.services.freshrss.port ];

  # Owner stays the host user (matching the parent Storage/Data/AppData/server
  # directory) rather than the freshrss service user — systemd-tmpfiles
  # refuses to create/fix anything below a directory whose owner differs
  # from its parent ("unsafe path transition"). The freshrss user gets
  # access via group membership (users) instead of ownership.
  users.users.freshrss.extraGroups = [ "users" ];
  systemd.tmpfiles.rules = [
    "d ${config.services.freshrss.dataDir} 0770 ${config.services.freshrss.owner} users -"
  ];

  # nixpkgs names the real unit phpfpm-freshrss. This empty unit mirrors its
  # state under a matrix-server-* name, like every other app here.
  systemd.services.matrix-server-freshrss = {
    description = "Matrix alias for phpfpm-freshrss";
    bindsTo = [ "phpfpm-freshrss.service" ];
    after = [ "phpfpm-freshrss.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.coreutils}/bin/true";
    };
  };
  };
}
