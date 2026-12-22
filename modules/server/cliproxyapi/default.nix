# cliproxyapi — the Claude and ChatGPT subscriptions as an OpenAI-, Claude- and Gemini-style API, with tool calls.
#
# CLIProxyAPI (github.com/router-for-me/CLIProxyAPI) answers the API calls
# of OpenAI, Anthropic and Gemini clients with a subscription's login
# instead of a paid API key: streaming, tool calls and images included.
# Its logins are made once, by a browser login in its web panel; nothing else
# is left to do by hand after a switch.
#
# How it works:
#   1. Runs NixOS's own CLIProxyAPI service (`cliproxyapi`). This NixOS
#      (26.05) does not have it yet, so its module and program come from
#      nixos-unstable (the program from cache.nixos.org, not compiled here)
#      until a NixOS release brings its own module; then that one is used.
#   2. Its logins (Claude, ChatGPT/Codex, …) are made in its web panel (5.
#      below), by a browser login each, and kept as files in its state
#      folder, /var/lib/cliproxyapi: they outlive restarts and rebuilds, and
#      CLIProxyAPI renews their tokens itself. A new disk needs them made
#      again. claude-* models go to the Claude login, gpt-* to the ChatGPT one.
#   3. Clients must send apiKey (from the vault), as
#      `Authorization: Bearer <key>` or `x-api-key: <key>`. It listens on
#      every network card, and a tailnet-only machine's firewall
#      (programs.tailscale.tailnetOnly) leaves it to the tailnet and to the
#      Docker containers; the home LAN stays closed.
#   4. matrix-server-cliproxyapi-check, after each start: waits until it
#      lists a model (it loaded a login; free) and, after a change of the
#      program, the settings or a key, asks a model a sum through it once
#      (Claude Haiku when there is a Claude login). No login, or a wrong
#      answer, fails the unit (the switch says so); `matrix services` shows it.
#   5. With managementKey, its web panel:
#      http://<this machine>:<port>/management.html, that key as the
#      password. It shows the logins and their quotas, and adds them by a
#      browser login (Claude, Codex, Gemini, …). Settings changed there last
#      until the next start: NixOS writes config.yaml anew each time.
#      CLIProxyAPI fetches the panel from GitHub itself, when it is first
#      opened and as it updates.
#
# Use it:      import it in a host: imports = [ …/modules/server/cliproxyapi ];
# Settings:    in the host file, from the vault: services.cliproxyapi.apiKey (what clients send) and,
#              for the web panel (where the logins are made), .managementKey (its password). NixOS's own
#              services.cliproxyapi.settings is config.yaml: settings.server.port (8317 unless the
#              host sets it), more client keys in settings.access.api-keys
#              (github.com/router-for-me/CLIProxyAPI/blob/main/config.example.yaml).
#
# From a client, on the tailnet (base URLs; the key as above):
#   OpenAI style      http://<this machine>:<port>/v1   (models: GET /v1/models, like claude-sonnet-5-5)
#   Claude style      http://<this machine>:<port>      (POST /v1/messages; Claude Code: ANTHROPIC_BASE_URL)
#   Gemini style      http://<this machine>:<port>/v1beta
#   Codex             modules/home-manager/apps/codex (its cliproxyapi.url is the OpenAI-style
#                     base URL); in OpenShell and T3 Code, modules/server/openshell. The GPT models
#                     need a ChatGPT (Codex) login added in the web panel (5. above).
{ config, pkgs, pkgs-unstable, lib, inputs, modulesPath, ... }:
let
  cfg = config.services.cliproxyapi;

  # The key clients send here (the agent, OpenShell, T3 Code, Codex, …).
  apiKey = cfg.apiKey;
  # The web panel's password (5. above); none leaves the management API and the panel off.
  managementKey = cfg.managementKey;
  management = managementKey != "";

  # NixOS's own module (1. above), from nixos-unstable while this NixOS lacks it. Its manual page is
  # left out: it links to options this NixOS's manual does not list, and would stop the manual's build.
  # _file and key keep it NixOS's own: its options, errors and TEMPLATE entries name its file, not this.
  nixosHasIt = builtins.pathExists (modulesPath + "/services/misc/cliproxyapi.nix");
  unstableFile = "${inputs.nixpkgs-unstable}/nixos/modules/services/misc/cliproxyapi.nix";
  unstableModule = { config, lib, pkgs, utils, ... }@args:
    builtins.removeAttrs (import unstableFile args) [ "meta" ]
    // { _file = unstableFile; key = unstableFile; };

  keyFile = pkgs.writeText "cliproxyapi-check-key" apiKey;

  # What the check (4. above) is about: when this changes, a model is asked again.
  checkStamp = builtins.hashString "sha256" (builtins.unsafeDiscardStringContext (builtins.toJSON {
    package = "${cfg.package}";
    inherit (cfg) settings;
  }));

  checkScript = pkgs.writeShellApplication {
    name = "matrix-cliproxyapi-check";
    runtimeInputs = [ pkgs.curl pkgs.jq pkgs.coreutils ];
    text = ''
      base=${lib.escapeShellArg "http://127.0.0.1:${toString cfg.settings.server.port}"}
      key_file=${keyFile}
      stamp=${checkStamp}
    '' + import ./check-script.nix { };
  };
in
{
  imports = [ ../common.nix ]   # the shared AppData/server folder
    ++ (if nixosHasIt then [ ] else [ unstableModule ]);

  options.services.cliproxyapi = {
    apiKey = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Key CLIProxyAPI's clients must send (Authorization: Bearer <key> or x-api-key: <key>).

        The agent, the agent tools, OpenShell, T3 Code, Codex, the oracle and
        the room analyzer send it too. Private: set it in the host file from
        the vault.
      '';
    };

    managementKey = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Password of the web panel (/management.html), where the logins are made; empty: no panel.

        Without it, CLIProxyAPI keeps the logins it has but no new one can be
        made. Private: set it in the host file from the vault.
      '';
    };

    selfCheck = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Ask a model a sum through CLIProxyAPI after each change.

        Runs once after the program, the settings or the client key change,
        and fails matrix-server-cliproxyapi-check (which the switch reports)
        when CLIProxyAPI has no login or the answer does not come back. Each
        check is one short request on a subscription.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = apiKey != "";
        message = ''
          services.cliproxyapi needs the key its clients send
          (Authorization: Bearer <key>), from the vault, in the host file:

            services.cliproxyapi.apiKey = vault."matrix-key-cliproxyapi".password;

          Without one, anyone on the tailnet or in a container would spend
          the subscription.
        '';
      }
    ];

    services.cliproxyapi = {
      enable = true;
      package = lib.mkDefault pkgs-unstable.cliproxyapi;
      settings = {
        access.api-keys = [ apiKey ];
        # 5. above. With no password the management API is off, and so is the panel, which could
        # do nothing: it is neither fetched from GitHub nor served.
        management = if management then {
          secret-key = managementKey;   # CLIProxyAPI keeps only its hash in config.yaml
          allow-remote = lib.mkDefault true;   # over the tailnet; the firewall keeps the LAN out
          disable-control-panel = lib.mkDefault false;
        } else {
          disable-control-panel = lib.mkDefault true;
        };
      };
    };

    # 2. above: with no web panel, no login can be made.
    warnings = lib.optional (!management) ''
      services.cliproxyapi has no managementKey, so its web panel is off and
      no login (Claude, ChatGPT/Codex) can be added to it. Set one in the host
      file from the vault:

        services.cliproxyapi.managementKey = vault."matrix-key-cliproxyapi_management".password;
    '';

    systemd.services.matrix-server-cliproxyapi-check = lib.mkIf cfg.selfCheck {
      description = "Check that a model answers through CLIProxyAPI";
      wantedBy = [ "multi-user.target" ];
      # Requires: a restart of CLIProxyAPI reruns this.
      after = [ "cliproxyapi.service" ];
      requires = [ "cliproxyapi.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        DynamicUser = true;
        StateDirectory = "matrix-cliproxyapi-check";   # what was checked last
        SyslogIdentifier = "matrix-cliproxyapi-check";
        ExecStart = lib.getExe checkScript;
        # Up to a minute to start, three tries at the model: never hang a switch.
        TimeoutStartSec = "8min";
      };
    };
  };
}
