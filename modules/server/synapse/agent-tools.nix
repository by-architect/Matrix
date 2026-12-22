# synapse agent-tools — the user's chats as tools for the agent.
#
# How it works:
#   1. Adds the chat group to the agent tool server (agent-tools):
#        chat_rooms      every chat (WhatsApp, Signal, Discord, SMS, LinkedIn,
#                        mail, GitHub, …), with unread counts and the last message
#        chat_messages   everything unread from people (kind=sms: texts,
#                        kind=mail: emails), a room's latest messages, one
#                        message whole, or a search through all of them
#        chat_send       a message into one chat, as the user (an SMS room
#                        sends a text message, a WhatsApp room a WhatsApp
#                        one), as a reply, with a file
#        chat_mark_read  rooms marked as read
#        chat_file       a photo, document or voice message read (described,
#                        its text, transcribed) or saved into Nextcloud
#        email_send      a new email from one of the mailbox rooms
#                        (Postmoogle), or a reply in an email's thread
#        music           songs found and installed by `sm` through the music
#                        room (when `musicBot` is set)
#   2. They log in as the admin account (services.synapse.admin), which owns the
#      bridged rooms, keep its token (one device, not one per restart) and
#      follow it with sync, so answers come from a live picture.
#   3. Which bridge a room belongs to is told by its users' names, from the
#      patterns in `kinds` (built from the bridges' own login options). Rooms
#      of `feedKinds`, and rooms holding only `ownBots`, are feeds: not part
#      of "unread messages" unless asked for.
#   4. Invitations from `autoJoin` (this server's own bots: the assistant,
#      whose reminder room this is, and the music bot) are accepted.
#   5. Each tool has its own switch under `tools`.
#
# Use it:      import it in a host: imports = [ …/modules/server/synapse/agent-tools.nix ];
#              (it brings Synapse and the agent tool server with it)
{ config, lib, ... }:

let
  synapse = config.services.synapse;
  cfg = synapse.agentTools;
  # A bridge's settings when the host imports it; { } when not, and the
  # patterns below then use that bridge's own defaults.
  bridge = name: (synapse.bridges or { }).${name} or { };
  esc = lib.escapeRegex;
  userId = login: if lib.hasPrefix "@" login then login else "@${login}:${synapse.serverName}";

  toolNames = [ "chat_rooms" "chat_messages" "chat_send" "chat_mark_read" "chat_file" "email_send" "music" ];
  # The assistant (when the host has it): its rooms are its own, and its
  # reminder room is one the user should be in without accepting anything.
  assistantBot = lib.optional (config.services ? assistant) (userId config.services.assistant.login);
  musicBot = lib.optional (cfg.musicBot != null) (userId cfg.musicBot);
  shellMail = cfg.shellMailUser != null;
  postmoogle = bridge "postmoogle";
  mailboxes = lib.mapAttrsToList (_: account: "${account.mailbox}@${account.domain}")
    (postmoogle.fetch.accounts or { });
in
{
  imports = [ ./. ../agent-tools ];   # what it plugs into

  options.services.synapse.agentTools = {
    shellMailUser = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Local user allowed to read and send mail through the Postmoogle mailbox socket.";
    };

    kinds = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {
        whatsapp = "^@whatsapp(bot|_)";
        signal = "^@signal(bot|_)";
        discord = "^@discord(bot|_)";
        gmessages = "^@gmessages(bot|_)";
        linkedin = "^@linkedin(bot|_)";
        sms = "^@${esc (bridge "sms").userPrefix or "sms_"}";
        mail = "^@${esc (bridge "postmoogle").login or "postmoogle"}:";
        github = "^@(${esc (bridge "github").login or "github"}:|${esc (bridge "github").userPrefix or "github_"}|${esc (bridge "github").gitlab.userPrefix or "gitlab_"})";
        rss = "^@${esc (bridge "rss").login or "rssbot"}:";
        logs = "^@(${esc (bridge "logs").login or "logbot"}|${esc (bridge "matrix").login or "matrix"}):";
        ai-models = "^@${esc (bridge "artificialAnalysis").login or "aimodels"}:";
      };
      defaultText = lib.literalExpression "one pattern per bridge, from its login and userPrefix options";
      description = ''
        Which bridge a room belongs to, as a pattern on its users' IDs.

        The first kind whose pattern matches anyone in the room wins; a room
        no pattern matches is "bots" (only `ownBots` in it), "dm" (a direct
        chat) or "matrix". The tools filter on these names (kind=mail,
        kind=sms, …).
      '';
    };

    feedKinds = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "github" "rss" "logs" "ai-models" ];
      description = ''
        Kinds of rooms that are feeds, not people.

        "Unread messages" leaves them out unless asked for by kind, and so do
        the unread counts. Rooms holding only `ownBots` are feeds too.
      '';
    };

    ownBots = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = assistantBot ++ musicBot
        ++ lib.optional ((synapse.bridges or { }) ? matrix) (userId ((bridge "matrix").login or "matrix"))
        ++ lib.optional (synapse ? roomAnalyzer) (userId synapse.roomAnalyzer.login);
      defaultText = lib.literalExpression "the assistant, musicBot, the log room's bot and the room analyzer";
      description = ''
        This server's own bots, as Matrix IDs or logins.

        Their messages are never unread, and a room holding only them (the
        assistant's, the music room) is a feed.
      '';
    };

    autoJoin = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = assistantBot ++ musicBot;
      defaultText = lib.literalExpression "[ the assistant musicBot ]";
      description = ''
        Bots whose invitations the user's account accepts, as Matrix IDs or logins.

        The assistant's reminder room and the music room then reach the user
        without an invitation to click.
      '';
    };

    musicBot = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "musicbot";
      description = ''
        The music room bot (storage-manager's music.room), as a login or Matrix ID.

        Set, the agent gets the music tool: it asks that bot, in its room,
        to search and install songs with `sm`. Null: no music tool.
      '';
    };

    tools = lib.genAttrs toolNames (name: lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Offer the ${name} tool.";
    });
  };

  config = {
    assertions = lib.optional shellMail {
      assertion = mailboxes != [ ];
      message = "Synapse shell mail needs Postmoogle fetch accounts.";
    };

    # Share only the socket directory with the local shell. The /run name
    # remains available to laptops forwarding the socket over SSH.
    systemd.sockets.matrix-synapse-mail = lib.mkIf shellMail {
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "/var/lib/matrix-synapse-mail/mail.sock" ];
      socketConfig = {
        Symlinks = "/run/matrix-synapse-mail.sock";
        RemoveOnStop = true;
        SocketUser = cfg.shellMailUser;
        SocketMode = "0600";
        Service = "matrix-server-agent-tools.service";
      };
    };
    systemd.services.matrix-server-agent-tools = lib.mkIf shellMail {
      requires = [ "matrix-synapse-mail.socket" ];
      after = [ "matrix-synapse-mail.socket" ];
    };

    services.agentTools.groups.chat = {
      module = "tools_chat";
      files = [ ./tools_chat.py ./tools_music.py ] ++ lib.optional shellMail ./shell_mail.py;
      tools = lib.filter (name: cfg.tools.${name} && (name != "music" || cfg.musicBot != null)) toolNames;
      config = {
        homeserver = "http://127.0.0.1:${toString synapse.port}";
        user = synapse.admin.username;
        password = synapse.admin.password;
        inherit (synapse) serverName;
        deviceId = "MATRIXAGENTTOOLS";
        inherit (cfg) kinds feedKinds;
        smsPrefix = (bridge "sms").userPrefix or null;
        ownBots = map userId cfg.ownBots;
        autoJoin = map userId cfg.autoJoin;
        musicBot = if cfg.musicBot == null then null else userId cfg.musicBot;
      } // lib.optionalAttrs shellMail {
        shellMail = {
          inherit mailboxes;
          bot = userId postmoogle.login;
        };
      };
    };
  };
}
