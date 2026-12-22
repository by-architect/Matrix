# agent-tools — the tools the agent can use (an MCP server).
#
# How it works:
#   1. Runs agent_server.py: an MCP server (the protocol agents use to find
#      and call tools) on the tailnet address, behind a bearer token it
#      makes on first start. The agent (modules/server/agent, behind the
#      assistant room and the voice service) is its client.
#   2. Tool groups, each switched on where its thing lives:
#        web      (here)          web: fetch a page, search, internet
#                                 check, IP location, weather
#        github   (here, `github`)  github_issues: the newest, unread and
#                                 not-yet-on-the-board issues of a repository
#                                 the user names; open one on its board, in a
#                                 column, with its progress (Waiting unless
#                                 named); change, close, comment.
#                                 github_cli: the gh command, every option
#        nextcloud (nextcloud.agentTools)  calendar, tasks, contacts,
#                                 cloud_files, cloud_search, cloud_api
#        chat      (synapse.agentTools)    chat_rooms, chat_messages,
#                                 chat_send, chat_mark_read, chat_file,
#                                 email_send, music
#      `tools.<name>` switches any one of them off.
#   3. Files are read by file_reader.py, for the chat and Nextcloud tools:
#      PDFs and Office files as text (poppler, pandoc), pictures by the
#      vision model (`vision`: Claude Haiku 5.5 through CLIProxyAPI, the
#      Claude subscription), recordings by the voice service's Whisper here
#      (`transcribe`).
#   4. Runs as its own system user (matrix-agent), which cannot read the
#      main user's home or keys.
#   5. `url` and `tokenFile` are where the agent finds it; the token stays
#      this server's own file, handed over by systemd (LoadCredential).
#   6. The GitHub tools act with `github.token` (from the vault; the repo and
#      project scopes) and change only repositories of `github.owners`.
#
# Use it:      import it in a host: imports = [ …/modules/server/agent-tools ];
# Settings:    github.token, in the host file from the vault (and
#              services.cliproxyapi.apiKey, for pictures); address, this
#              machine's Tailscale address, in the host file;
#              the token is made on first start in /var/lib/matrix-agent-tools/token.
# See the tools:  matrix-agent-tools-list
{ config, pkgs, lib, ... }:

let
  cfg = config.services.agentTools;

  stateDir = "/var/lib/matrix-agent-tools";
  tokenFile = "${stateDir}/token";

  # NixOS only restarts differently named sockets with a changed service
  # when its [Service] section lists them in Sockets=. A daemon reload
  # alone leaves moved listeners at their old addresses.
  toolSockets = map (s: s.name) (lib.filter
    (s: s.enable && (s.socketConfig.Service or null) == "matrix-server-agent-tools.service")
    (lib.attrValues config.systemd.sockets));

  coreTools = {
    web = [ "web" ];
    github = [ "github_issues" "github_cli" ];
  };

  githubToken = cfg.github.token;

  allGroups = {
    web = {
      module = "tools_web";
      files = [ ./tools_web.py ];
      tools = coreTools.web;
      config = { inherit (cfg) weatherLocation searxngUrl; };
    };
  } // lib.optionalAttrs cfg.github.enable {
    github = {
      module = "tools_github";
      files = [ ./tools_github.py ];
      tools = coreTools.github;
      config = {
        token = githubToken;
        gh = "${pkgs.gh}/bin/gh";
        inherit (cfg.github) owners column progressField progress;
      };
    };
  } // cfg.groups;

  enabledTools = lib.filter (name: cfg.tools.${name} or true)
    (lib.concatMap (g: g.tools) (lib.attrValues allGroups));

  serverConfig = pkgs.writeText "matrix-agent-tools.json" (builtins.toJSON {
    inherit (cfg) address port assistant;
    inherit tokenFile stateDir enabledTools;
    timezone = if config.time.timeZone != null then config.time.timeZone else "UTC";
    reader = { inherit (cfg) vision transcribe; };
    groups = lib.mapAttrsToList (_: g: { inherit (g) module config; }) allGroups;
  });

  # One folder: the server, what the groups share, and each group's files.
  src = pkgs.runCommand "matrix-agent-tools-src" { } ''
    mkdir -p $out
    cp ${./agent_server.py} $out/agent_server.py
    cp ${./agent_common.py} $out/agent_common.py
    cp ${./shell_socket.py} $out/shell_socket.py
    cp ${./file_reader.py} $out/file_reader.py
    cp ${./user_files.py} $out/user_files.py
    ${lib.concatMapStrings (file: ''
      cp ${file} $out/${baseNameOf (toString file)}
    '') (lib.unique (lib.concatMap (g: g.files) (lib.attrValues allGroups)))}
  '';

  python = pkgs.python3.withPackages (ps: [ ps.aiohttp ps.pillow ps.openpyxl ps.python-pptx ]);

  listTools = pkgs.writeShellScriptBin "matrix-agent-tools-list" ''
    exec ${python}/bin/python3 ${src}/agent_server.py --config ${serverConfig} --list
  '';
in
{
  imports = [
    ../cliproxyapi ../common.nix   # pictures are read through CLIProxyAPI; the shared AppData/server folder
    (lib.mkRemovedOptionModule [ "services" "agentTools" "github" "repo" ]
      "The user names the repository each time (the agent asks when they do not); github.owners finds a repository by its name alone.")
  ];
  options.services.agentTools = {
    assistant = lib.mkOption {
      type = lib.types.nullOr lib.types.attrs;
      default = null;
      internal = true;
      description = "Fixed CLIProxyAPI connection for the private assistant socket.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 8012;
      description = "Port the tool server listens on.";
    };

    address = lib.mkOption {
      type = lib.types.str;
      example = "100.64.0.1";
      description = ''
        Address the tool server listens on: this machine's Tailscale address. Set it in the host file (from the vault).

        The agent here reaches it there, and so can Claude on another
        machine, with the token. Nothing listens on the home network.
      '';
    };

    url = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "http://${cfg.address}:${toString cfg.port}/mcp";
      defaultText = lib.literalExpression ''"http://''${address}:''${port}/mcp"'';
      description = "Where an agent reaches the tool server (MCP over HTTP).";
    };

    tokenFile = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = tokenFile;
      description = ''
        File with the bearer token, made on first start.

        Readable by this server's user only: hand it to another service
        with systemd's LoadCredential (the agent module does).
      '';
    };

    tools = lib.mkOption {
      type = lib.types.attrsOf lib.types.bool;
      default = { };
      example = { web = false; cloud_api = false; };
      description = ''
        Switch single tools off (or back on) by name.

        Anything not named here is on when its group is. Names: web,
        github_issues, and those of the Nextcloud and chat groups (calendar,
        tasks, contacts, cloud_files, cloud_search, cloud_api, chat_rooms,
        chat_messages, chat_send, email_send).
      '';
    };

    github = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = githubToken != "";
        defaultText = lib.literalExpression "true when `github.token` holds a token";
        description = ''
          Offer the GitHub tools, github_issues and github_cli (gh).

          It acts with `github.token`, which needs the repo and project
          scopes (a classic token) to open issues and put them on a board.
          The board is the GitHub Project the repository is linked to.
        '';
      };

      token = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = ''
          GitHub token the GitHub tools act with: a classic token with the repo and project scopes.

          Empty: no GitHub tools. Private: set it in the host file from the vault.
        '';
      };

      owners = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "by-architect" "my-org" ];
        description = ''
          Accounts whose repositories are the user's; empty: the token's own account.

          A repository named by its name alone ("Nixup") is looked for among
          theirs, and when the user names none, theirs are what the agent
          offers to choose from. Opening, moving, closing and commenting are
          refused anywhere else (with owners empty: wherever the token can
          write), so a misread request cannot post on someone else's project.
          Reading works on any repository the token can see.
        '';
      };

      column = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "Features";
        description = ''
          Board column a new issue goes to when the user names none.

          The columns are the options of the field the board's view is split
          by (Status, on a stock board). Null: none, and the issue waits
          under "No Status" until it is moved. A board without this column
          leaves it out.
        '';
      };

      progressField = lib.mkOption {
        type = lib.types.str;
        default = "Progress";
        description = ''
          The board field that says how far an issue is.

          A single-select field of the board. A board without it gets no
          progress.
        '';
      };

      progress = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = "Waiting";
        description = ''
          Progress a new issue starts with, unless the user names another.

          One of progressField's options; a board without it leaves it out.
          Null sets none.
        '';
      };
    };

    weatherLocation = lib.mkOption {
      type = lib.types.str;
      default = "Istanbul";
      description = "Where the weather is for when no place is named.";
    };

    searxngUrl = lib.mkOption {
      type = lib.types.str;
      default = "";
      example = "http://127.0.0.1:8888";
      description = ''
        A SearXNG to search with first, if you run one.

        Empty: DuckDuckGo's plain page, with a hard time limit.
      '';
    };

    vision = {
      url = lib.mkOption {
        type = lib.types.str;
        default = "http://127.0.0.1:${toString config.services.cliproxyapi.settings.server.port}/v1";
        defaultText = lib.literalExpression ''"http://127.0.0.1:''${cliproxyapi port}/v1"'';
        description = ''
          OpenAI-style API (base URL) of the model that reads pictures.

          It describes a photo or a scanned page and writes out its text, for
          the chat and Nextcloud tools. This host's CLIProxyAPI by default
          (the Claude subscription); Claude reads pictures but not sound, so
          recordings need Whisper here (`transcribe`).
        '';
      };
      model = lib.mkOption {
        type = lib.types.str;
        default = "claude-haiku-5-5(low)";
        example = "claude-sonnet-5-5(low)";
        description = ''
          Model that reads pictures.

          It must take images. "(low)" keeps CLIProxyAPI's thinking short: a
          page of text is read, not reasoned about.
        '';
      };
      apiKey = lib.mkOption {
        type = lib.types.str;
        default = config.services.cliproxyapi.apiKey;
        defaultText = lib.literalExpression "config.services.cliproxyapi.apiKey";
        description = "Key for the vision model's API (CLIProxyAPI's client key); empty: pictures are not read.";
      };
    };

    transcribe = {
      url = lib.mkOption {
        type = lib.types.str;
        default = lib.optionalString (config.services ? voice)
          "http://${config.services.voice.address}:${toString config.services.voice.port}/v1/transcribe";
        defaultText = lib.literalExpression "the voice service's /v1/transcribe, when the host runs it";
        description = ''
          Where voice messages and other recordings are turned into text.

          The voice service's Whisper on this machine, so they stay here.
          Empty: the vision model listens to them instead.
        '';
      };
      token = lib.mkOption {
        type = lib.types.str;
        default = if config.services ? voice then config.services.voice.token else "";
        defaultText = lib.literalExpression "the voice service's token";
        description = "Access key for `url`, when it wants one.";
      };
    };

    groups = lib.mkOption {
      internal = true;
      default = { };
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          module = lib.mkOption { type = lib.types.str; description = "Python module with register()."; };
          files = lib.mkOption { type = lib.types.listOf lib.types.path; description = "Its files, copied next to the server."; };
          tools = lib.mkOption { type = lib.types.listOf lib.types.str; description = "The tools it registers."; };
          config = lib.mkOption { type = lib.types.attrs; default = { }; description = "Handed to register()."; };
        };
      });
      description = "Tool groups other modules add (nextcloud, synapse).";
    };
  };

  config = {
    assertions = [
      {
        assertion = !cfg.github.enable || githubToken != "";
        message = ''
          services.agentTools.github is on, but services.agentTools.github.token
          is empty. Make a classic token with the repo and project scopes,
          put it in the vault and set it in the host file from there.
        '';
      }
    ];

    users.users.matrix-agent = {
      isSystemUser = true;
      group = "matrix-agent";
      home = stateDir;
      description = "The agent tools (MCP server)";
    };
    users.groups.matrix-agent = { };

    environment.systemPackages = [ listTools ];

    systemd.services."matrix-server-agent-tools" = {
      description = "Agent tools: an MCP server for the agent";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" "tailscaled.service" ];
      wants = [ "network-online.target" ];
      # A listener change must refresh the service even if its program
      # didn't change. Start it immediately for Matrix sync and the planner.
      restartTriggers = map (name: config.systemd.units.${name}.text) toolSockets;
      notSocketActivated = true;
      # What file_reader.py runs (PDFs, documents, sound and video) and the
      # gh of github_cli.
      path = with pkgs; [ coreutils poppler-utils pandoc ffmpeg-headless gh ];
      # The tailnet address appears a little after tailscaled starts; until
      # then binding to it fails, and the restart below tries again.
      startLimitIntervalSec = 0;
      serviceConfig = {
        Sockets = toolSockets;
        User = "matrix-agent";
        Group = "matrix-agent";
        StateDirectory = "matrix-agent-tools";
        StateDirectoryMode = "0700";
        WorkingDirectory = stateDir;
        SyslogIdentifier = "matrix-agent-tools";
        # "+": as root, before the user's own part starts. Makes the token
        # once (kept across restarts, so the agent's copy stays valid), and
        # deletes the SSH key the device tools (now gone) kept here.
        ExecStartPre = "+${pkgs.writeShellScript "matrix-agent-tools-prepare" ''
          set -eu
          install -d -m 0700 -o matrix-agent -g matrix-agent ${stateDir}
          rm -rf ${stateDir}/ssh
          if [ ! -s ${tokenFile} ]; then
            ${pkgs.coreutils}/bin/head -c 48 /dev/urandom | ${pkgs.coreutils}/bin/base64 -w0 | tr -d '/+=' > ${tokenFile}
          fi
          chown matrix-agent:matrix-agent ${tokenFile}
          chmod 0600 ${tokenFile}
        ''}";
        ExecStart = "${python}/bin/python3 ${src}/agent_server.py --config ${serverConfig}";
        Restart = "always";
        RestartSec = "15s";
        # Its own user, and no way into anyone's home.
        ProtectHome = true;
        ProtectSystem = "strict";
        PrivateTmp = true;
        NoNewPrivileges = true;
        ReadWritePaths = [ stateDir ];
      };
    };

  };
}
