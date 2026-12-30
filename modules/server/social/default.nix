# social — list what still needs your answer in Nextcloud Tasks.
#
# How it works:
#   1. Mail, GitHub, GitLab and Buy Me a Coffee are checked every `interval`.
#      New mail and failures seen by the GitHub watcher arrive at once.
#   2. A message from someone else opens a task. Your reply checks it, and a
#      new message opens it again. Fixed rules decide, without AI.
#   3. `systemctl start matrix-social-check` checks everything right away.
#
# Use it: imports = [ …/modules/server/social ];
# Give the service its private JSON accounts file. See social.py for the
# account fields. A Matrix session is optional.
{ config, lib, options, pkgs, ... }:
let
  cfg = config.services.social;
  unit = "matrix-server-social";
  socket = "/run/matrix-social-checks.sock";
  watcher = options.services ? synapse.bridges.github;
  chat = cfg.matrixSessionFile != null && cfg.mailboxes != [ ];
  # 3.14: the first Python whose imaplib can wait in IMAP IDLE.
  python = pkgs.python314.withPackages (ps: [ ps.aiohttp ]);
  src = pkgs.runCommand "social-tasks" { } ''
    mkdir "$out"
    cp ${./social.py} "$out/social.py"
    cp ${./chat.py} "$out/chat.py"
    cp ${./coffee.py} "$out/coffee.py"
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
      description = ''
        Mailboxes to follow, each by alias, address or the part before the @.

        An alias takes priority. A name before the @ that several accounts
        share follows all of them when no alias matches.
      '';
    };
    skipAutomaticMail = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Leave out newsletters, receipts and other mail sent by programs.

        Recognized by mail headers and by senders such as no-reply@. This
        also leaves out mailing lists. Buy Me a Coffee message alerts
        still get tasks when sent from a no-reply address.
      '';
    };
    listName = lib.mkOption {
      type = lib.types.nonEmptyStr;
      default = "response";
      description = ''
        Nextcloud task list to create or reuse.

        "response" also finds a list called "Response list". The service
        remembers the list it found, so you can rename it in Nextcloud.
      '';
    };
    interval = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60;
      description = "Seconds between checks.";
    };
    accountsFile = lib.mkOption {
      type = lib.types.str;
      description = "Private JSON file with the Nextcloud, mail, GitHub, GitLab and other accounts.";
    };
    matrixSessionFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/var/lib/matrix-agent-tools/matrix-session.json";
      description = ''
        Matrix session file, to notice mail replies sent from Postmoogle rooms.

        The same session lets Social link each mail task to the matching
        Postmoogle message. Supply a JSON file with a token. With null,
        links open your mail program and replies are found in Sent.
      '';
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
        ++ lib.optional chat cfg.matrixSessionFile;
    };
    # Only a manual check also asks to replay mail headers.
    systemd.services.matrix-social-check = {
      description = "Check for messages that need an answer now";
      after = [ "${unit}.socket" ];
      requires = [ "${unit}.socket" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = pkgs.writeShellScript "social-check" ''
          printf '{"site":"all","rescanMail":true}' | ${lib.getExe pkgs.socat} -u STDIN UNIX-SENDTO:${socket}
        '';
      };
    };
    systemd.services.matrix-social-refresh = {
      description = "Reload the Social credentials";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.systemd}/bin/systemctl --no-block restart ${unit}.service";
      };
    };
    systemd.services.${unit} = {
      description = "List messages that need an answer in Nextcloud";
      wantedBy = [ "multi-user.target" ];
      notSocketActivated = true;
      requires = [ "${unit}.socket" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" "${unit}.socket" ];
      startLimitIntervalSec = 0;
      environment = {
        SOCIAL_SETTINGS = builtins.toJSON {
          inherit (cfg) listName mailboxes skipAutomaticMail interval;
        };
      };
      serviceConfig = {
        Type = "exec";
        Sockets = [ "${unit}.socket" ];
        Restart = "on-failure";
        RestartSec = "10s";
        ExecStart = "${python}/bin/python3 -Es ${src}/social.py";
        LoadCredential = [ "accounts:${cfg.accountsFile}" ]
          ++ lib.optional chat "session:${cfg.matrixSessionFile}";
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
