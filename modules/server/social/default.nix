# social — track conversations and failed builds in Nextcloud Tasks.
#
# Use it: imports = [ …/modules/server/social ];
# Give the service its private JSON accounts file and an existing Matrix
# session (a JSON file with a token). See social.py for the account fields.
{ config, lib, options, pkgs, ... }:
let
  cfg = config.services.social;
  unit = "matrix-server-social";
  socket = "/run/matrix-social-checks.sock";
  watcher = options.services ? synapse.bridges.github;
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
    systemd.sockets.${unit} = {
      wantedBy = [ "sockets.target" ];
      listenDatagrams = [ socket ];
      socketConfig = {
        SocketMode = "0600";
        SocketUser = if watcher then config.services.synapse.user else "root";
        RemoveOnStop = true;
      };
    };
    systemd.services.matrix-server-synapse-github = lib.mkIf watcher {
      environment.SOCIAL_SOCKET = socket;
      after = [ "${unit}.socket" ];
      wants = [ "${unit}.socket" ];
    };
    # LoadCredential takes a snapshot. Reopen it after the chat tools
    # replace their session, including the first login on a new server.
    systemd.paths.matrix-social-refresh = {
      wantedBy = [ "multi-user.target" ];
      pathConfig.PathChanged = [ cfg.accountsFile ]
        ++ lib.optional (cfg.mailboxes != [ ]) cfg.matrixSessionFile;
    };
    systemd.services.matrix-social-refresh = {
      description = "Reload the Social credentials";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.systemd}/bin/systemctl --no-block restart ${unit}.service";
      };
    };
    systemd.services.${unit} = {
      description = "Track conversations and failed builds in Nextcloud";
      wantedBy = [ "multi-user.target" ];
      notSocketActivated = true;
      requires = [ "${unit}.socket" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" "${unit}.socket" ];
      startLimitIntervalSec = 0;
      environment = {
        SOCIAL_LIST = cfg.listName;
        SOCIAL_MAILBOXES = builtins.toJSON cfg.mailboxes;
      };
      serviceConfig = {
        Type = "exec";
        Sockets = [ "${unit}.socket" ];
        Restart = "on-failure";
        RestartSec = "10s";
        ExecStart = "${python}/bin/python3 -Es ${src}/social.py";
        LoadCredential = [ "accounts:${cfg.accountsFile}" ]
          ++ lib.optional (cfg.mailboxes != [ ]) "session:${cfg.matrixSessionFile}";
        DynamicUser = true;
        StateDirectory = "matrix-social";
        StateDirectoryMode = "0700";
        UMask = "0077";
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
