# room-analyzer — runs each message in chosen rooms through that room's prompt.
#
# How it works:
#   1. A bot (Matrix user "ollama") reads new messages in the rooms its rules
#      name, like mail or SMS rooms. It gets in only by being invited.
#   2. It sends each message, with the room's prompt, to an AI model (by
#      default Claude Haiku 5.5 through CLIProxyAPI, the Claude subscription)
#      and posts the answer there.
#   3. An empty answer, or `skipWhen` ("NONE"), posts nothing.
#   4. `replaceOriginal` merges message and answer into one post by the bot.
#   5. When the subscription's limit is reached, it waits for the reset and
#      goes on: the messages that came meanwhile queue up, in order.
#
# Use it:      import it in a host: imports = [ …/modules/server/synapse/room-analyzer.nix ];
# Settings:    rooms (the rules), in the host file; password, from the vault in the host file
{ config, pkgs, lib, ... }:
let
  synapse = config.services.synapse;
  cfg = synapse.roomAnalyzer;

  # Only the rules switched on.
  rooms = builtins.filter (r: r.enable) cfg.rooms;

  python = pkgs.python3.withPackages (ps: [ ps.aiohttp ]);

  # One directory, because a single `writeText` puts one file into the store
  # and the module it imports would resolve to /nix/store.
  botSrc = pkgs.runCommand "room-analyzer-src" { } ''
    mkdir -p $out
    cp ${import ./room-analyzer-script.nix { inherit pkgs; }} $out/room_analyzer.py
    cp ${import ./matrix-client-lib.nix { inherit pkgs; }} $out/matrix_client.py
    cp ${import ./llm-client-lib.nix { inherit pkgs; }} $out/llm_client.py
  '';

  botConfig = pkgs.writeText "room-analyzer.json" (builtins.toJSON {
    homeserver = "http://127.0.0.1:${toString synapse.port}";
    login = cfg.login;
    password = cfg.password;
    endpoint = cfg.endpoint;
    apiKey = cfg.apiKey;
    model = cfg.model;
    separator = cfg.separator;
    httpTimeout = cfg.httpTimeout;
    rooms = map (r: {
      inherit (r) match prefix contains prompt replaceOriginal skipWhen;
      inherit (r) model endpoint apiKey;
    }) rooms;
  });
in
{
  imports = [ ./. ../cliproxyapi ];   # what it plugs into

  options.services.synapse.roomAnalyzer = {
    login = lib.mkOption {
      type = lib.types.str;
      default = "ollama";
      description = ''
        Matrix user name the bot posts as.

        Made on first start with `password`.
        Still "ollama" on purpose: that account is already in every SMS room,
        and a bot cannot invite itself. A new name would be a new account
        that is in no rooms.
      '';
    };

    password = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Password of the bot's Matrix user (`login`).

        The build stops while it is empty. Private: set it in the host file
        from the vault.
      '';
    };

    endpoint = lib.mkOption {
      type = lib.types.str;
      default = "http://127.0.0.1:${toString config.services.cliproxyapi.settings.server.port}/v1/chat/completions";
      defaultText = lib.literalExpression ''"http://127.0.0.1:''${cliproxyapi port}/v1/chat/completions"'';
      description = ''
        Full URL of the OpenAI-style chat API to ask.

        The whole path, not a base. Defaults to this host's CLIProxyAPI (the
        Claude subscription), whose 429 at the limit makes the bot wait for
        the reset.
      '';
    };

    apiKey = lib.mkOption {
      type = lib.types.str;
      default = config.services.cliproxyapi.apiKey;
      defaultText = lib.literalExpression "config.services.cliproxyapi.apiKey";
      description = ''
        Bearer token for `endpoint`.

        Defaults to the key CLIProxyAPI's clients send (services.cliproxyapi.apiKey,
        set in the host file from the vault).
      '';
    };

    model = lib.mkOption {
      type = lib.types.str;
      default = "claude-haiku-5-5";
      example = "claude-sonnet-5-5";
      description = ''
        Model to ask, for rooms that do not name their own.

        One CLIProxyAPI lists (GET /v1/models): claude-haiku-5-5,
        claude-sonnet-5-5, … "<model>(high)" runs it at that thinking
        effort.
      '';
    };

    separator = lib.mkOption {
      type = lib.types.str;
      default = "────────────────────";
      description = ''
        Line between the original message and the answer.

        Only for rooms with replaceOriginal set.
      '';
    };

    httpTimeout = lib.mkOption {
      type = lib.types.int;
      default = 120;
      description = ''
        Seconds to wait for a model to answer.

        Not the wait for a used-up limit, which has no end: that is a
        pause between requests, not a request.
      '';
    };

    rooms = lib.mkOption {
      default = [ ];
      description = ''
        Rooms to act on, and what to do in each.

        A room that no rule names is left alone.
      '';
      example = lib.literalExpression ''
        [
          {
            match = "Mail";
            prompt = "Summarise the topic of this mail in one line.";
          }
          {
            match = "SMS: ";
            prefix = true;
            model = "qwen2.5-coder:3b";
            replaceOriginal = true;
            prompt = '''
              If the message contains a 5-6 digit verification code, reply
              with that code and nothing else. Otherwise reply with exactly:
              NONE
            ''';
          }
        ]
      '';
      type = lib.types.listOf (lib.types.submodule {
        options = {
          enable = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = "Use this rule. False keeps it written down but off.";
          };

          match = lib.mkOption {
            type = lib.types.str;
            description = ''
              The room: its exact name, alias or room ID.

              With `prefix` or `contains`, only the room name is checked.
            '';
          };

          prefix = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Match every room whose name starts with `match`.

              For rooms nobody names by hand, like the SMS bridge's
              "SMS: <number>" rooms.
            '';
          };

          contains = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Match every room whose name contains `match`.

              For mailbox rooms, which are named after their address
              ("someone@example.com"), so `"@"` finds them. Put narrower
              rules above this one: the first rule that matches a room wins.
            '';
          };

          prompt = lib.mkOption {
            type = lib.types.str;
            description = ''
              The system prompt for this room.

              It sees one message at a time and no history, so it should say
              what to do with one message, and what to answer when there is
              nothing to do.
            '';
          };

          model = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "claude-sonnet-5-5";
            description = ''
              Model for this room; null uses the top-level `model`.

              A model CLIProxyAPI lists, or one of this room's `endpoint`.
            '';
          };

          endpoint = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "http://127.0.0.1:8005/v1/chat/completions";
            description = ''
              Where to ask, for this room only.

              Null uses the top-level `endpoint`. Point one room at Ollama to
              give it any model, for example a small one for a narrow job
              like picking out a verification code.
            '';
          };

          apiKey = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = ''
              Bearer token for this room's `endpoint`.

              Null uses the top-level one. Use "" for an endpoint that needs
              none, such as a bare Ollama; null would send it CLIProxyAPI's key.
            '';
          };

          skipWhen = lib.mkOption {
            type = lib.types.str;
            default = "NONE";
            description = ''
              An answer equal to this, or empty, posts nothing.

              The prompt must tell the model to answer with it, so the room
              stays quiet when there is nothing to say.
            '';
          };

          replaceOriginal = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Post the original and the answer as one message.

              The original is removed, and the new message comes from the
              bot, not the sender: fine for mail rooms, but SMS rooms lose
              their per-number sender. Off, only the answer is posted.
            '';
          };
        };
      });
    };
  };

  config = {
    assertions = [
      {
        assertion = cfg.password != "";
        message = ''
          synapse.roomAnalyzer is imported but its password
          (synapse.roomAnalyzer.password) is empty. It logs in as an ordinary
          user and cannot create its own account.
        '';
      }
    ] ++ map (r: {
      assertion = !(r.prefix && r.contains);
      message = ''
        synapse.roomAnalyzer rule "${r.match}" sets both prefix and contains.
        They are different questions about the same name — does it start with
        this, does it hold this anywhere — and only prefix would be consulted.
        Pick one.
      '';
    }) rooms ++ [
      {
        assertion = cfg.apiKey != "";
        message = ''
          synapse.roomAnalyzer asks CLIProxyAPI, which refuses a request
          without its key, so nothing would ever get an answer. Set it in the
          host file from the vault:

            services.cliproxyapi.apiKey = vault."matrix-key-cliproxyapi".password;
        '';
      }
    ];

    systemd.services."matrix-server-synapse-room-analyzer" = {
      description = "Per-room prompts over CLIProxyAPI";
      wantedBy = [ "multi-user.target" ];
      after = [
        "docker-matrix-server-synapse.service"
        "matrix-server-synapse-room-analyzer-user.service"
        "cliproxyapi.service"
        "network-online.target"
      ];
      wants = [ "network-online.target" ];

      serviceConfig = {
        User = synapse.user;
        Group = "users";
        ExecStart = "${python}/bin/python3 ${botSrc}/room_analyzer.py --config ${botConfig}";
        Restart = "always";
        # Long enough that a persistent fault cannot hammer Synapse's login
        # rate limiter into locking the account out.
        RestartSec = "120s";
      };
    };

    # It logs in; it cannot create its own account.
    systemd.services."matrix-server-synapse-room-analyzer-user" = {
      description = "Create the Ollama rooms Matrix account";
      wantedBy = [ "multi-user.target" ];
      after = [ "docker-matrix-server-synapse.service" ];
      requires = [ "docker-matrix-server-synapse.service" ];
      before = [ "matrix-server-synapse-room-analyzer.service" ];
      path = with pkgs; [ docker coreutils ];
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
          -p ${lib.escapeShellArg cfg.password} \
          --no-admin http://localhost:8008 2>&1 | grep -v "User ID already taken" || true

        # No admin rights: it gets into rooms by being invited, and a server
        # admin cannot force its way into a private room anyway -- Synapse
        # requires the requester to already be in it.
      '';
    };
  };
}
