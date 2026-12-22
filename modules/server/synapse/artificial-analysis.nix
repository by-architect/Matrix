# artificial-analysis — every new AI model Artificial Analysis lists, one
# message each, in one Matrix room.
#
# How it works:
#   1. A small program logs in as a normal Matrix user (aimodels, made on
#      first start) and makes the room "AI models", with the owners invited.
#   2. Every 3 hours it reads the language model list of Artificial Analysis
#      (artificialanalysis.ai) and posts each model it has not seen: its
#      Intelligence score and rank, Coding and Agentic scores, price, what
#      running the Intelligence Index cost, speed and latency. A Pro key adds
#      the hallucination rate, the tokens used, the single benchmarks, the
#      context window and the size.
#   3. A model's settings (High, Low, …) share one message, which is edited
#      for a week as numbers come in. A model with no score yet waits up to
#      three days for one unless it ranks in the top ten for speed or price.
#   4. Image, video, speech and music models too, for the lists in `media`.
#   5. The first check records the list and posts the newest three models.
#      New and existing rooms get one summary of the four top tens. After
#      that, new entries for speed, price, price/performance or intelligence
#      mention the owners. Other language model posts stay quiet.
#
# Use it:      import it in a host: imports = [ …/modules/server/synapse/artificial-analysis.nix ];
# Settings:    in the host file, from the vault: apiKey (a free key from
#              artificialanalysis.ai) and password (the bot's).
{ config, pkgs, lib, ... }:
let
  cfg = config.services.synapse.bridges.artificialAnalysis;
  statePath = "${config.services.synapse.dataPath}/artificial-analysis";
  serverName = config.services.synapse.serverName;

  apiKey = cfg.apiKey;
  password = cfg.password;

  # The lists `media` can name, each one request per check (bridge.py MEDIA).
  mediaLists = [
    "text-to-image" "image-editing"
    "text-to-video" "image-to-video" "text-to-video-audio" "image-to-video-audio"
    "text-to-speech" "speech-to-speech" "speech-to-text"
    "music-instrumental" "music-vocals"
  ];

  python = pkgs.python3.withPackages (ps: [ ps.aiohttp ]);

  # One directory, because the program imports the shared Matrix client from
  # beside itself.
  bridgeSrc = pkgs.runCommand "artificial-analysis-bridge-src" { } ''
    mkdir -p $out
    cp ${import ./artificial-analysis-script.nix { inherit pkgs; }} $out/bridge.py
    cp ${import ./matrix-client-lib.nix { inherit pkgs; }} $out/matrix_client.py
  '';

  bridgeConfig = pkgs.writeText "artificial-analysis-bridge.json" (builtins.toJSON {
    statePath = "${statePath}/state.db";
    homeserver = "http://127.0.0.1:${toString config.services.synapse.port}";
    inherit apiKey password;
    inherit (cfg) login displayName roomName intervalSeconds media mediaIntervalSeconds
      initialModels scoreWaitHours followDays;
    owners = map (u: "@${u}:${serverName}") cfg.owners;
  });
in
{
  imports = [ ./. ];   # Synapse itself (this folder)

  options.services.synapse.bridges.artificialAnalysis = {
    isAppservice = lib.mkOption {
      type = lib.types.bool;
      default = false;
      internal = true;
      readOnly = true;
      description = ''
        Always false: this bridge is not an appservice.

        It writes no registration.yaml, and Synapse will not start if it is
        pointed at a missing file.
      '';
    };

    login = lib.mkOption {
      type = lib.types.str;
      default = "aimodels";
      description = ''
        Matrix user name the bridge logs in as.

        Made on first start with `password`.
      '';
    };

    password = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Password of the bridge's Matrix user (`login`).

        The build stops while it is empty. Private: set it in the host file
        from the vault.
      '';
    };

    apiKey = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Artificial Analysis API key: a free one from https://artificialanalysis.ai/ (sign in, then API keys).

        While it is empty the bridge does not run. Private: set it in the host
        file from the vault.
      '';
    };

    displayName = lib.mkOption {
      type = lib.types.str;
      default = "AI models";
      description = "Name the bridge's user shows in the room.";
    };

    roomName = lib.mkOption {
      type = lib.types.str;
      default = "AI models";
      description = ''
        Name of the room the models are posted in.

        The bridge makes the room on first start and keeps posting there:
        changing this later does not rename or move it (rename it in a
        client instead).
      '';
    };

    owners = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ config.services.synapse.admin.username ];
      defaultText = lib.literalExpression "[ the admin user ]";
      description = ''
        Matrix users invited to the room, as admins.

        The bridge mentions these users in the first top ten summary and
        when a model enters a top ten list. Use names without @ or :server.
        Only users listed at room creation are invited automatically.
      '';
    };

    intervalSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10800;
      description = ''
        Seconds between checks of the language model list.

        A check takes one API request per 200 models (four in October 2026),
        and a free key has 100 a day, so keep it at an hour or more. A
        restart does not check before the next one is due.
      '';
    };

    media = lib.mkOption {
      type = lib.types.listOf (lib.types.enum mediaLists);
      default = [ ];
      example = [ "text-to-image" "text-to-video" "text-to-speech" ];
      description = ''
        Other kinds of models to post too, with their arena scores.

        Each list takes one API request per check (every
        mediaIntervalSeconds). The first check of a list only records what
        is there.
      '';
    };

    mediaIntervalSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 86400;
      description = "Seconds between checks of each `media` list.";
    };

    initialModels = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 3;
      description = ''
        How many of the newest language models to post on the very first check.

        Zero skips individual posts at startup. The one-time summary of the
        four top ten lists is independent of this setting.
      '';
    };

    scoreWaitHours = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 72;
      description = ''
        Hours a new language model with no Intelligence score waits for one.

        It is posted when the score arrives, when it reaches the top ten for
        speed or price, or after this long. Zero posts every model at once.
      '';
    };

    followDays = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 7;
      description = ''
        Days a message is kept up to date as Artificial Analysis fills in numbers.

        Speed and prices often come days after the scores. Edits stay quiet.
        A new setting in that time joins the same message. Zero never edits.
        Top ten alerts continue even after this period.
      '';
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = password != "";
          message = ''
            synapse.bridges.artificialAnalysis is imported but its password
            (bridges.artificialAnalysis.password) is empty. The bridge logs
            in as a normal Matrix account and cannot start without one.
          '';
        }
      ];

      # A warning, not an assertion: the key comes from outside, and a host
      # that has the bridge on before it has a key should still build.
      warnings = lib.optional (apiKey == "") ''
        synapse.bridges.artificialAnalysis is on, but its apiKey is empty, so
        it does not run. Make a free key at https://artificialanalysis.ai/
        (sign in, then API keys), put it in the vault, and set
        bridges.artificialAnalysis.apiKey from it in the host file.
      '';
    }

    (lib.mkIf (apiKey != "") {
      systemd.tmpfiles.rules = [
        "d ${statePath} 0750 ${config.services.synapse.user} users -"
      ];

      systemd.services."matrix-server-synapse-artificial-analysis" = {
        description = "Artificial Analysis to Matrix bridge (new AI models)";
        wantedBy = [ "multi-user.target" ];
        after = [
          "docker-matrix-server-synapse.service"
          "matrix-server-synapse-artificial-analysis-user.service"
          "network-online.target"
        ];
        wants = [ "network-online.target" ];

        serviceConfig = {
          User = config.services.synapse.user;
          Group = "users";
          ExecStart = "${python}/bin/python3 ${bridgeSrc}/bridge.py --config ${bridgeConfig}";
          Restart = "always";
          # Long enough that a persistent fault cannot hammer Synapse's login
          # rate limiter into locking the account out.
          RestartSec = "120s";
        };
      };

      # The bridge logs in; it cannot create its own account.
      systemd.services."matrix-server-synapse-artificial-analysis-user" = {
        description = "Create the Artificial Analysis bridge Matrix account";
        wantedBy = [ "multi-user.target" ];
        after = [ "docker-matrix-server-synapse.service" ];
        requires = [ "docker-matrix-server-synapse.service" ];
        before = [ "matrix-server-synapse-artificial-analysis.service" ];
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
            -p ${lib.escapeShellArg password} \
            --no-admin http://localhost:8008 2>&1 | grep -v "User ID already taken" || true
        '';
      };
    })
  ];
}
