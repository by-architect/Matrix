# agent — the agent behind the assistant room and the voice service: Claude, with the agent tools.
#
# How it works:
#   1. agent.py asks a model through CLIProxyAPI (the Claude subscription), by
#      default Claude Haiku 5.5 thinking at xhigh effort, and offers it every
#      tool agent-tools serves (its MCP server). It runs the tool calls the
#      model makes and asks again, until the model answers in words.
#   2. Each conversation (a Matrix room, a phone) is a file of its own: the
#      last `historyTurns` exchanges, the newest with their tool results.
#   3. {datetime} in `prompt` becomes the current time on every question.
#   4. When the subscription's limit is reached it does not wait: the room
#      or the phone says "limit reached" and when it resets.
#   5. With matrix/system/assistant-shell the room and voice service use
#      a single worker in OpenShell. Standalone clients run the loop locally.
#
# Use it:      import it in a host: imports = [ …/modules/server/agent ];
#              (the assistant and voice modules import it themselves; it brings agent-tools and cliproxyapi)
# Settings:    services.agent.prompt and .model in the host file.
{ config, pkgs, lib, ... }:
let
  cfg = config.services.agent;
  tools = config.services.agentTools;
  credentialName = "agent-tools-token";
in
{
  imports = [ ../agent-tools ../cliproxyapi ];

  options.services.agent = {
    model = lib.mkOption {
      type = lib.types.str;
      default = "claude-haiku-5-5(xhigh)";
      example = "claude-sonnet-5-6";
      description = ''
        Model that answers and calls the tools.

        One CLIProxyAPI lists (GET /v1/models). "(xhigh)" is CLIProxyAPI's
        thinking level, whatever the request asks: low, medium, high, xhigh
        or max.
      '';
    };

    prompt = lib.mkOption {
      type = lib.types.str;
      default = ''
        You are the user's home assistant. Now is {datetime}. Answer in the
        user's language, briefly. Use the tools to find things out and to do
        things; never say something is done unless a tool's answer says so.
      '';
      description = ''
        The agent's system prompt; {datetime} is the time of each question.

        agent-tools' own notes on its tools are added after it.
      '';
    };

    maxTokens = lib.mkOption {
      type = lib.types.int;
      default = 32000;
      description = "Longest answer of one model round, thinking included.";
    };

    maxSteps = lib.mkOption {
      type = lib.types.int;
      default = 16;
      description = ''
        Most model rounds for one question.

        Each tool call costs a round; the last one must answer with what it
        has.
      '';
    };

    historyTurns = lib.mkOption {
      type = lib.types.int;
      default = 12;
      description = ''
        Exchanges a conversation remembers.

        The newest three keep their tool calls and results; older ones only
        the question and the answer.
      '';
    };

    httpTimeout = lib.mkOption {
      type = lib.types.int;
      default = 600;
      description = "Seconds one model round may take (xhigh thinking takes a while).";
    };

    endpoint = lib.mkOption {
      type = lib.types.str;
      default = "http://127.0.0.1:${toString config.services.cliproxyapi.settings.server.port}/v1/chat/completions";
      defaultText = lib.literalExpression ''"http://127.0.0.1:''${cliproxyapi port}/v1/chat/completions"'';
      description = "OpenAI-style chat API the agent asks: this host's CLIProxyAPI.";
    };

    apiKey = lib.mkOption {
      type = lib.types.str;
      default = config.services.cliproxyapi.apiKey;
      defaultText = lib.literalExpression "config.services.cliproxyapi.apiKey";
      description = "Bearer key for `endpoint`: the key CLIProxyAPI's clients send.";
    };

    shellSocket = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      internal = true;
      description = "Shared worker socket when the assistant runs in OpenShell.";
    };

    settings = lib.mkOption {
      type = lib.types.attrs;
      internal = true;
      readOnly = true;
      default = if cfg.shellSocket != null then {
        inherit (cfg) model httpTimeout shellSocket;
      } else {
        inherit (cfg) model prompt maxTokens maxSteps historyTurns httpTimeout endpoint apiKey;
        fullTurns = 3;
        mcpUrl = tools.url;
        mcpTokenCredential = credentialName;
        mcpTokenFile = tools.tokenFile;
      };
      description = "What agent.py reads, for the modules that run it.";
    };

    src = lib.mkOption {
      type = lib.types.package;
      internal = true;
      readOnly = true;
      default = pkgs.runCommand "matrix-agent-src" { } ''
        mkdir -p $out
        cp ${./agent.py} $out/agent.py
        cp ${./assistant_client.py} $out/assistant_client.py
        cp ${import ../synapse/llm-client-lib.nix { inherit pkgs; }} $out/llm_client.py
      '';
      description = "agent.py and the client library it uses, to copy next to a program.";
    };

    loadCredential = lib.mkOption {
      type = lib.types.str;
      internal = true;
      readOnly = true;
      default = "${credentialName}:${tools.tokenFile}";
      description = ''
        The serviceConfig.LoadCredential line that hands agent-tools' token to a program that runs the agent.

        systemd reads the file as root, so it stays agent-tools' own (0600).
      '';
    };
  };

  config.assertions = [
    {
      assertion = cfg.apiKey != "";
      message = ''
        services.agent asks CLIProxyAPI, which refuses a request without its
        key. Set it in the host file from the vault:

          services.cliproxyapi.apiKey = vault."matrix-key-cliproxyapi".password;
      '';
    }
  ];
}
