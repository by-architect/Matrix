# assistant — a Matrix room where you ask the agent for anything.
#
# How it works:
#   1. A bot user makes (or joins) the `rooms` and reads every message.
#   2. Only `allowedSenders` are obeyed; anyone else is told so once.
#   3. Each message goes to the agent (modules/server/agent: Claude through
#      CLIProxyAPI, with every tool agent-tools offers: Nextcloud, chats and
#      mail, GitHub, music, the web). Its answer is posted back. A photo, file
#      or voice message goes along as a note the agent reads it by
#      (chat_file); a photo waits `attachmentWait` seconds for the words that
#      follow it.
#   4. Each room is one conversation; `!reset` starts a new one, `!help`
#      says what it can do.
#   5. When the Claude subscription's limit is used up it answers "Limit
#      reached" with the time it resets, instead of waiting.
#   6. reminders.nix, imported beside it, posts tomorrow's events the
#      evening before, as the same Matrix user.
#
# Use it:      import it in a host: imports = [ …/modules/server/assistant ];
#              (it brings synapse and the agent with it; the agent's settings,
#              its prompt and model, are services.agent)
# Settings:    password (the bot's Matrix password, from the vault), in the
#              host file.
{ config, pkgs, lib, ... }:
let
  cfg = config.services.assistant;
  synapse = config.services.synapse;

  inherit (cfg) statePath;
  password = cfg.password;

  python = pkgs.python3.withPackages (ps: [ ps.aiohttp ]);

  src = pkgs.runCommand "matrix-assistant-src" { } ''
    mkdir -p $out
    cp ${./assistant.py} $out/assistant.py
    cp ${config.services.agent.src}/* $out/
    cp ${import ../synapse/matrix-client-lib.nix { inherit pkgs; }} $out/matrix_client.py
  '';

  assistantConfig = pkgs.writeText "matrix-assistant.json" (builtins.toJSON {
    homeserver = "http://127.0.0.1:${toString synapse.port}";
    inherit (cfg) login rooms allowedSenders prefix attachmentWait;
    inherit password;
    statePath = "${statePath}/rooms.json";
    agent = config.services.agent.settings;
  });
in
{
  imports = [
    ../synapse ../agent ../common.nix   # the shared AppData/server folder
    (lib.mkRemovedOptionModule [ "services" "assistant" "workspace" ]
      "AnythingLLM is gone: the agent's model and prompt are services.agent.model and services.agent.prompt.")
    (lib.mkRemovedOptionModule [ "services" "assistant" "apiUrl" ]
      "AnythingLLM is gone: the agent asks CLIProxyAPI (services.agent.endpoint).")
    (lib.mkRemovedOptionModule [ "services" "assistant" "apiKey" ]
      "AnythingLLM is gone: the agent sends CLIProxyAPI's key (services.agent.apiKey).")
    (lib.mkRemovedOptionModule [ "services" "assistant" "httpTimeout" ]
      "One model round's time limit is services.agent.httpTimeout.")
  ];
  options.services.assistant = {
    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        The user the assistant (and its reminders, reminders.nix) runs as, who also owns its
        folders: the machine's main user.
      '';
    };

    login = lib.mkOption {
      type = lib.types.str;
      default = "assistant";
      description = ''
        Matrix user name the bot posts as (the part before the colon).

        Created on first start, with `password`.
      '';
    };

    password = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Password of the bot's Matrix account (`login`).

        Its reminders (reminders.nix) log in with it too. Private: set it in
        the host file from the vault.
      '';
    };

    rooms = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "assistant" ];
      example = [ "assistant" "home" ];
      description = ''
        Rooms to answer in, by name.

        Each missing room is made on first start, and every `allowedSenders`
        account is invited and made an admin. A room made by hand also works:
        invite the bot and give the room one of these names. Each room is its
        own conversation.
      '';
    };

    allowedSenders = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "@${synapse.admin.username}:${synapse.serverName}" ];
      defaultText = lib.literalExpression ''[ "@''${admin}:''${serverName}" ]'';
      example = [ "@you:example.com" ];
      description = ''
        Full Matrix IDs whose messages are acted on.

        Anyone else in the room is told once that they are not allowed, then
        ignored. This is the only access check, and room membership is not
        enough: the agent can send messages and emails as the user.
      '';
    };

    prefix = lib.mkOption {
      type = lib.types.str;
      default = "";
      example = "!a ";
      description = ''
        Only act on messages that start with this text.

        It is removed before the message is passed on. Empty means every
        message is a request; set it if people also chat in the room.
      '';
    };

    attachmentWait = lib.mkOption {
      type = lib.types.int;
      default = 20;
      description = ''
        Seconds a photo or file waits for the message that comes with it.

        "Add this to my calendar" usually follows the photo; the two go to
        the agent as one request. With nothing in that time, the file goes
        alone. A voice message never waits: it is the request.
      '';
    };

    statePath = lib.mkOption {
      type = lib.types.str;
      # The folder keeps the name this module had before (nextcloud-agent),
      # so the room it made then is still the one it answers in.
      default = "${synapse.dataPath}/nextcloud-agent";
      defaultText = lib.literalExpression ''"''${services.synapse.dataPath}/nextcloud-agent"'';
      internal = true;
      readOnly = true;
      description = ''
        Folder the assistant keeps its rooms in (rooms.json).

        The evening-before reminders (reminders.nix) keep theirs here too.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = password != "";
        message = ''
          services.assistant has no password for its Matrix
          account. Put one in the vault and set it in the host file:

            services.assistant.password = vault."matrix-nextcloud-agent".password;
        '';
      }
    ];

    systemd.tmpfiles.rules = [
      "d ${statePath} 0750 ${cfg.user} users -"
    ];

    systemd.services."matrix-server-assistant" = {
      description = "Assistant room: Matrix messages answered by the agent";
      wantedBy = [ "multi-user.target" ];
      after = [
        "docker-matrix-server-synapse.service"
        "cliproxyapi.service"
        "matrix-server-agent-tools.service"
        "matrix-server-assistant-user.service"
        "network-online.target"
      ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        User = cfg.user;
        Group = "users";
        SyslogIdentifier = "matrix-assistant";
        WorkingDirectory = statePath;
        ExecStart = "${python}/bin/python3 ${src}/assistant.py --config ${assistantConfig}";
        # agent-tools' token, read by systemd as root: the file stays agent-tools' own.
        LoadCredential = lib.mkIf (config.services.agent.shellSocket == null) config.services.agent.loadCredential;
        Restart = "always";
        # Long enough that a persistent fault cannot hammer Synapse's login
        # rate limiter into locking the account out.
        RestartSec = "120s";
      };
    };

    # It logs in as an ordinary user, so its account is made here.
    systemd.services."matrix-server-assistant-user" = {
      description = "Create the assistant's Matrix account";
      wantedBy = [ "multi-user.target" ];
      after = [ "docker-matrix-server-synapse.service" ];
      requires = [ "docker-matrix-server-synapse.service" ];
      before = [ "matrix-server-assistant.service" ];
      path = with pkgs; [ docker coreutils gnugrep ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      script = ''
        for _ in $(seq 1 60); do
          docker exec matrix-server-synapse \
            curl -sf http://localhost:8008/_matrix/client/versions >/dev/null 2>&1 && break
          sleep 5
        done

        docker exec matrix-server-synapse register_new_matrix_user \
          -c /config/homeserver.yaml \
          -u ${lib.escapeShellArg cfg.login} \
          -p ${lib.escapeShellArg password} \
          --no-admin http://localhost:8008 2>&1 | grep -v "User ID already taken" || true
      '';
    };
  };
}
