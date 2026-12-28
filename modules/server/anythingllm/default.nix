# anythingllm — a web app for chatting with AI models; the bots here ask it.
#
# How it works:
#   1. Runs AnythingLLM in Docker, with its data in `dataPath`. The newest
#      image is pulled before each start (upstream has no version tags).
#   2. The AI provider (Ollama on this machine) is picked once in its web UI.
#   3. On each start a small program creates or updates the `workspaces`.
#      Other modules ask a workspace by its name (slug).
#   4. `mcpServers` (tool servers its @agent can call, like agent-tools) are
#      written into its MCP list, with their tokens; servers added in its UI
#      are kept.
#   5. @agent is handed every tool on every question (`skillSelection` off:
#      its tool picker ranks in English only and drops tools for Turkish).
#
# Use it:      import it in a host: imports = [ …/modules/server/anythingllm ];
# Settings:    in the host file, from the vault: apiKey (made in its web UI:
#              Settings -> Tools -> Developer API), jwtSecret, sigKey and sigSalt.
{ config, pkgs, lib, ... }:
let

  workspacesConfig = pkgs.writeText "anythingllm-workspaces.json" (builtins.toJSON {
    # Loopback, not the tailnet address openaiEndpoint uses: this runs on the
    # host beside the container, so it need not wait for tailscale to be up.
    base = "http://127.0.0.1:${toString config.services.anythingllm.port}/api/v1";
    apiKey = config.services.anythingllm.apiKey;
    workspaces = config.services.anythingllm.workspaces;
  });

  mcpServers = config.services.anythingllm.mcpServers;
  mcpFile = "${config.services.anythingllm.dataPath}/plugins/anythingllm_mcp_servers.json";

  # Each declared server as AnythingLLM writes it, minus the token, which is
  # read from its file when this runs (it is made on the server's first start
  # and must not be in the store).
  mcpDeclared = pkgs.writeText "anythingllm-mcp-declared.json" (builtins.toJSON
    (lib.mapAttrs (_: s: { inherit (s) type url tokenFile; }) mcpServers));

  # Merged, not replaced: AnythingLLM writes this file itself (a tool switched
  # off in its UI is remembered there as anythingllm.suppressedTools), and a
  # server added by hand in the UI must survive a rebuild.
  writeMcpServers = pkgs.writeShellScript "anythingllm-mcp-servers" ''
    set -eu
    export PATH=${lib.makeBinPath [ pkgs.jq pkgs.coreutils ]}
    mkdir -p "$(dirname ${mcpFile})"
    chmod 0777 "$(dirname ${mcpFile})"
    current='{"mcpServers": {}}'
    if [ -s ${mcpFile} ] && jq -e . ${mcpFile} >/dev/null 2>&1; then
      current="$(cat ${mcpFile})"
    fi
    merged="$current"
    for name in $(jq -r 'keys[]' ${mcpDeclared}); do
      entry="$(jq -c --arg n "$name" '.[$n]' ${mcpDeclared})"
      token_file="$(jq -r '.tokenFile // ""' <<< "$entry")"
      token=""
      if [ -n "$token_file" ]; then
        for _ in $(seq 1 30); do
          [ -s "$token_file" ] && break
          sleep 2
        done
        token="$(cat "$token_file" 2>/dev/null || true)"
        if [ -z "$token" ]; then
          echo "no token in $token_file yet; $name is written without one" >&2
        fi
      fi
      merged="$(jq --arg n "$name" --arg token "$token" --argjson e "$entry" '
        .mcpServers |= (. // {})
        | .mcpServers[$n] = ({type: $e.type, url: $e.url}
            + (if $token == "" then {} else {headers: {Authorization: ("Bearer " + $token)}} end)
            + {anythingllm: (.mcpServers[$n].anythingllm // {})})
      ' <<< "$merged")"
    done
    tmp="$(mktemp ${mcpFile}.XXXXXX)"
    printf '%s\n' "$merged" > "$tmp"
    chmod 0666 "$tmp"
    mv "$tmp" ${mcpFile}
  '';
in
{
  imports = [ ../common.nix ];   # the shared AppData/server folder

  options.services.anythingllm = {
    address = lib.mkOption {
      type = lib.types.str;
      example = "100.64.0.1";
      description = ''
        This machine's Tailscale address, where other modules reach AnythingLLM's API
        (openaiEndpoint). Set it in the host file (from the vault).
      '';
    };

    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        The user AnythingLLM's folders belong to, who may also use docker without sudo: the
        machine's main user.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8010;
      description = "Host port AnythingLLM's web UI is published on.";
    };

    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/anythingllm";
      description = ''
        Folder where AnythingLLM keeps its data.

        Holds the vector database, uploaded documents, the SQLite database
        and the .env file the container writes its own settings into.
      '';
    };

    image = lib.mkOption {
      type = lib.types.str;
      default = "mintplexlabs/anythingllm:latest";
      description = ''
        Container image.

        Upstream publishes no version tags, so this one floats: it is pulled
        again before every start.
      '';
    };

    apiKey = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        API key the other modules use to ask AnythingLLM questions.

        AnythingLLM makes keys itself (Settings -> Tools -> Developer API).
        Make one there and put it in the vault. Every request without it is
        refused. Private: set it in the host file from the vault.
      '';
    };

    jwtSecret = lib.mkOption {
      type = lib.types.str;
      description = ''
        Secret AnythingLLM signs its logins with (JWT_SECRET).

        Pinned so the logins survive a new container. Private: set it in the
        host file from the vault.
      '';
    };

    sigKey = lib.mkOption {
      type = lib.types.str;
      description = ''
        Passphrase AnythingLLM encrypts what it keeps with (SIG_KEY).

        Private: set it in the host file from the vault.
      '';
    };

    sigSalt = lib.mkOption {
      type = lib.types.str;
      description = ''
        Salt for that passphrase (SIG_SALT).

        Private: set it in the host file from the vault.
      '';
    };

    openaiEndpoint = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "http://${config.services.anythingllm.address}:${toString config.services.anythingllm.port}/api/v1/openai/chat/completions";
      defaultText = lib.literalExpression ''"http://''${address}:''${port}/api/v1/openai/chat/completions"'';
      description = ''
        Address of AnythingLLM's OpenAI-style chat API, for other modules.

        Read-only: it is worked out, not chosen. A caller picks a workspace
        by sending its slug as `model` (`GET /api/v1/openai/models` lists
        them); that workspace decides which model answers and how.

        Uses the Tailscale address, not 127.0.0.1, because several callers
        run in containers, where 127.0.0.1 is the container itself.
      '';
    };

    workspaces = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          model = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "qwen3:4b";
            description = ''
              Which AI model answers in this workspace (its chatModel).

              Null leaves what the workspace already has; a new one then uses
              the system-wide provider. Modules name a workspace and the
              workspace names a model, so two modules that want different
              models need two workspaces.
            '';
          };

          chatMode = lib.mkOption {
            type = lib.types.enum [ "chat" "query" "automatic" ];
            default = "chat";
            description = ''
              How the workspace answers: "chat", "query" or "automatic".

              "chat" answers from the model and uses any attached documents as
              extra context. "query" answers only from the documents and
              refuses when none match, so it would refuse almost everything
              the bots here ask (summarise a message, pick a tool).
              "automatic" makes every message an @agent one when the model
              can call tools; the assistant room says @agent itself, so it
              does not need this.
            '';
          };

          agentProvider = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "ollama";
            description = ''
              Which AI provider runs @agent in this workspace (agentProvider).

              Null leaves it alone; with none set, AnythingLLM falls back to
              the system-wide provider and that provider's default model,
              which may not be `model`.
            '';
          };

          agentModel = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "qwen3:8b";
            description = ''
              Which model runs @agent in this workspace (agentModel).

              The agent picks tools and reads their answers, which a bigger
              model does far better than a small one; set together with
              `agentProvider`.
            '';
          };

          historyMessages = lib.mkOption {
            type = lib.types.int;
            default = 0;
            description = ''
              Earlier messages AnythingLLM adds to a request (openAiHistory).

              Keep it at zero: every caller already sends the whole
              conversation it wants, so more would be a second, hidden
              history mixed into the answer.
            '';
          };

          prompt = lib.mkOption {
            type = lib.types.str;
            default = "";
            description = ''
              The workspace's own system prompt (openAiPrompt).

              Empty leaves whatever is there. Usually keep it empty: callers
              send their own system message with each request, and a prompt
              here would compete with it.
            '';
          };

          temperature = lib.mkOption {
            type = lib.types.nullOr lib.types.float;
            default = null;
            description = "How random the answers are (openAiTemp). Null leaves it alone.";
          };
        };
      });
      default = { };
      example = lib.literalExpression ''
        {
          matrix.model = "qwen3:4b";
          oracle.model = "qwen3:4b";
          assistant.model = "qwen3:4b";
        }
      '';
      description = ''
        Workspaces to create and keep up to date, keyed by slug.

        A module picks one by sending its slug as `model`. Checked on every
        start: a missing workspace is created, an existing one is updated in
        place, so its documents and threads stay. AnythingLLM makes the slug
        from the name; if the two differ, creation fails loudly.
      '';
    };

    openrouterApiKey = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        OpenRouter API key, so workspaces can use models from openrouter.ai.

        Set as OPENROUTER_API_KEY in the container, which is what AnythingLLM's
        OpenRouter provider (chat and @agent) reads. Pick a model per
        workspace with chatProvider/agentProvider = "openrouter" and its
        OpenRouter id (e.g. "xiaomi/mimo-v2.6-flash"). Empty: none is set
        here, and one typed in the UI is used instead. Private: set it in the
        host file from the vault.
      '';
    };

    skillSelection = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Let AnythingLLM pick which tools @agent sees for each question.

        Its "Intelligent Skill Selection" keeps only the 15 tools that a
        small English-only model (ms-marco-MiniLM) ranks closest to the
        question, so a Turkish question can lose the very tool it needs:
        asked what is on tomorrow's calendar, the agent answered that it had
        no calendar tool. Off (the default here), every tool is sent each
        time, which costs more tokens and skips the ranking. Set as
        AGENT_SKILL_RERANKER_ENABLED in the container, so it wins over the
        switch in its UI on every start.
      '';
    };

    mcpServers = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          url = lib.mkOption {
            type = lib.types.str;
            example = "http://100.64.0.1:8012/mcp";
            description = "Where the server answers, as AnythingLLM's container reaches it.";
          };
          type = lib.mkOption {
            type = lib.types.enum [ "streamable" "sse" ];
            default = "streamable";
            description = "MCP transport: streamable HTTP (current) or SSE (older servers).";
          };
          tokenFile = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = ''
              File holding the bearer token, read when the list is written.

              Sent as `Authorization: Bearer <token>`. The file stays out of the
              Nix store; it only has to exist by then (the writer waits a
              minute for it).
            '';
          };
        };
      });
      default = { };
      example = lib.literalExpression ''
        { home = { url = "http://100.64.0.1:8012/mcp"; tokenFile = "/var/lib/matrix-agent-tools/token"; }; }
      '';
      description = ''
        MCP tool servers AnythingLLM's @agent can use, by name.

        Written into storage/plugins/anythingllm_mcp_servers.json on every
        start, merged with what is there: servers added in the UI and tools
        switched off there are kept. AnythingLLM starts them when an agent
        first runs; after changing one, use its UI's MCP refresh (Agent
        Skills -> MCP Servers) or restart the container. agent-tools adds
        its own entry here.
      '';
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Open `port` in the firewall.";
    };
  };

  config = {
    warnings = lib.optional
      (config.services.anythingllm.openrouterApiKey == ""
        && lib.any (w: w.agentProvider == "openrouter") (lib.attrValues config.services.anythingllm.workspaces)) ''
      An AnythingLLM workspace runs @agent on OpenRouter, but no OpenRouter key
      is set. Put it in the vault and set it in the host file:
        services.anythingllm.openrouterApiKey = vault."key-openrouter".key;
      or type it in AnythingLLM (Settings -> AI Providers -> LLM -> OpenRouter).
    '';

    virtualisation.docker.enable = true;
    users.users.${config.services.anythingllm.user}.extraGroups = [ "docker" ];

    # Upstream's HOW_TO_USE_DOCKER mounts <dataPath>/.env as a *file* into the
    # container; docker would silently create a directory in its place if it
    # didn't already exist, and the app would then fail to persist any of its
    # settings. Create it up front (empty is fine — AnythingLLM fills it in
    # through the onboarding UI).
    systemd.tmpfiles.rules = [
      "d ${config.services.anythingllm.dataPath} 0777 ${config.services.anythingllm.user} users -"
      "f ${config.services.anythingllm.dataPath}/.env 0666 ${config.services.anythingllm.user} users -"
    ];

    virtualisation.oci-containers = {
      backend = "docker";
      containers."matrix-server-anythingllm" = {
        image = config.services.anythingllm.image;
        ports = [ "${toString config.services.anythingllm.port}:3001" ];
        volumes = [
          "${config.services.anythingllm.dataPath}:/app/server/storage"
          "${config.services.anythingllm.dataPath}/.env:/app/server/.env"
        ];
        environment = {
          STORAGE_DIR = "/app/server/storage";
          SERVER_PORT = "3001";
          # LLM provider, embedder and vector DB are all picked in the
          # onboarding UI and persisted to the mounted .env — only the signing
          # secrets have to be pinned here so sessions survive a container
          # recreate.
          JWT_SECRET = config.services.anythingllm.jwtSecret;
          SIG_KEY = config.services.anythingllm.sigKey;
          SIG_SALT = config.services.anythingllm.sigSalt;
          DISABLE_TELEMETRY = "true";
          AGENT_SKILL_RERANKER_ENABLED = lib.boolToString config.services.anythingllm.skillSelection;
        } // lib.optionalAttrs (config.services.anythingllm.openrouterApiKey != "") {
          OPENROUTER_API_KEY = config.services.anythingllm.openrouterApiKey;
        };
        extraOptions = [
          # Required by upstream: the document collector runs a headless
          # browser and the embedder needs to mount its own overlay.
          "--cap-add=SYS_ADMIN"
          # ollama runs on the host, so the Ollama base URL configured in the
          # UI needs a name that resolves to the host from inside here.
          "--add-host=host.docker.internal:host-gateway"
        ];
      };
    };

    systemd.services."matrix-server-anythingllm-workspaces" =
      lib.mkIf (config.services.anythingllm.workspaces != { }) {
        description = "Reconcile AnythingLLM workspaces with the configuration";
        wantedBy = [ "multi-user.target" ];
        after = [ "docker-matrix-server-anythingllm.service" "network-online.target" ];
        requires = [ "docker-matrix-server-anythingllm.service" ];
        wants = [ "network-online.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          SyslogIdentifier = "matrix-anythingllm-workspaces";
          # Waits for the API itself rather than for the unit: the container
          # is "started" long before AnythingLLM answers, and a request sent
          # into that gap fails in a way that looks like a bad key.
          ExecStart = "${pkgs.python3}/bin/python3 ${import ./workspaces-script.nix { inherit pkgs; }} ${workspacesConfig}";
        };
      };

    # Before the container, so a first agent call already finds them; and
    # after the servers' own units, whose first start makes the tokens.
    systemd.services."matrix-server-anythingllm-mcp" = lib.mkIf (mcpServers != { }) {
      description = "Write AnythingLLM's MCP tool server list";
      wantedBy = [ "multi-user.target" ];
      before = [ "docker-matrix-server-anythingllm.service" ];
      after = [ "matrix-server-agent-tools.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        SyslogIdentifier = "matrix-anythingllm-mcp";
        ExecStart = "${writeMcpServers}";
      };
      # A new token or address is a different file: write it again.
      restartTriggers = [ mcpDeclared ];
    };

    systemd.services."docker-matrix-server-anythingllm".preStart = lib.mkBefore ''
      ${pkgs.docker}/bin/docker pull ${config.services.anythingllm.image}
    '';

    networking.firewall.allowedTCPPorts =
      lib.optionals config.services.anythingllm.openFirewall [ config.services.anythingllm.port ];
  };
}
