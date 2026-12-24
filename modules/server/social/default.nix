# social — keep a Nextcloud task for each conversation awaiting a reply.
#
# Use it: imports = [ …/modules/server/social ];
# Give the service its private JSON accounts file and an existing Matrix
# session (a JSON file with a token). See social.py for the account fields.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.social;
  unit = "matrix-server-social";
  python = pkgs.python3.withPackages (ps: [ ps.aiohttp ]);
  src = pkgs.runCommand "social-tasks" { } ''
    mkdir "$out"
    cp ${./social.py} "$out/social.py"
    cp ${./mail.py} "$out/mail.py"
    cp ${./projects.py} "$out/projects.py"
    cp ${../nextcloud/nextcloud_api.py} "$out/nextcloud_api.py"
  '';
in
{
  options.services.social = {
    mailboxes = lib.mkOption {
      type = lib.types.listOf lib.types.nonEmptyStr;
      default = [ ];
      example = [ "work" ];
      description = "Postmoogle mailboxes to follow by alias or unique address local part.";
    };
    listName = lib.mkOption {
      type = lib.types.nonEmptyStr;
      default = "social";
      description = "Nextcloud task list to create or reuse.";
    };
    intervalSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
      description = "Seconds to wait between checks.";
    };
    accountsFile = lib.mkOption {
      type = lib.types.str;
      description = "Private JSON file with Nextcloud, GitHub, GitLab and Matrix settings.";
    };
    matrixSessionFile = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/matrix-agent-tools/matrix-session.json";
      description = "Existing Matrix session file for reading the selected rooms.";
    };
  };

  config = {
    systemd.timers.${unit} = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitInactiveSec = "${toString cfg.intervalSeconds}s";
        AccuracySec = "5s";
      };
    };
    systemd.services.${unit} = {
      description = "Track conversations awaiting a reply in Nextcloud";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      environment = {
        SOCIAL_LIST = cfg.listName;
        SOCIAL_MAILBOXES = builtins.toJSON cfg.mailboxes;
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${python}/bin/python3 -Es ${src}/social.py";
        LoadCredential = [ "accounts:${cfg.accountsFile}" ]
          ++ lib.optional (cfg.mailboxes != [ ]) "session:${cfg.matrixSessionFile}";
        DynamicUser = true;
        StateDirectory = "matrix-social";
        StateDirectoryMode = "0700";
        UMask = "0077";
        TimeoutStartSec = "30min";
        NoNewPrivileges = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        PrivateTmp = true;
        PrivateDevices = true;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
      };
    };
  };
}
