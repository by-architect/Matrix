# codex — OpenAI's Codex in the terminal, through mjolnir's CLIProxyAPI.
#
# Codex never logs in to ChatGPT itself: every request goes to CLIProxyAPI
# (modules/server/cliproxyapi), which holds the ChatGPT (Codex) login made
# in its web panel, as it holds the Claude one.
#
# How it works:
#   1. Installs Codex: OpenAI's own build of a newer release than nixpkgs has
#      (./package.nix), so it knows CLIProxyAPI's newest GPT model.
#   2. On every switch, puts its settings into ~/.codex/config.toml: CLIProxyAPI
#      (cliproxyapi.url) as the model provider, cliproxyapi.model as the model,
#      no update checks (Nix updates it). Commands run in the workspace,
#      and Codex automatically reviews requests to go outside it.
#      Other settings, including trusted projects, stay as Codex wrote them.
#      /model lists every model CLIProxyAPI serves, the Claude ones too, each
#      with its effort levels (Codex keeps the last one for when CLIProxyAPI is down).
#      A model picked with /model lasts until the next switch.
#   3. CLIProxyAPI's client key goes into ~/.codex/cliproxyapi.key, readable
#      only by you; Codex reads it from there (a key command), so it is in
#      neither config.toml nor the environment.
#   4. With no key it does not touch the provider and shows a warning; Codex
#      then works as it would without this module (`codex login`).
#   5. On each switch, from-claude.jq imports Vim mode, fullscreen, notifications
#      and effort from ~/.claude/settings.json. The launcher reads the editor at
#      startup. The shared shortcuts are in claude-defaults.toml.
#   6. Claude and Codex share the pm issue and Commit.md workflow. A separate
#      ~/.codex/AGENTS.md keeps its other rules, otherwise it links to
#      ~/.claude/CLAUDE.md. Codex also reads a project's CLAUDE.md when it has no AGENTS.md.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/codex ];
# Settings:    cliproxyapi.apiKey, in the host file from the vault; cliproxyapi.url, where
#              CLIProxyAPI answers (http://<machine>:<port>/v1).
#
# Run it:      codex                       (a session in this folder)
#              codex exec "<a task>"       (one task, no questions)
#              codex -m claude-opus-5-6    (another model CLIProxyAPI lists; /model picks one and its effort)
{ config, pkgs, lib, ... }:

let
  cfg = config.programs.codex.cliproxyapi;

  codex = pkgs.callPackage ./package.nix { };

  codexHome = "${config.home.homeDirectory}/.codex";
  keyPath = "${codexHome}/cliproxyapi.key";
  hasKey = cfg.apiKey != "";

  # What this module sets in config.toml (2. above); merge-config.py keeps the rest.
  wanted = (pkgs.formats.toml { }).generate "codex-settings.toml" ({
    # Equivalent to --approve-for-me. Keep the sandbox even if Claude's
    # per-project settings disable its own sandbox.
    sandbox_mode = "workspace-write";
    approval_policy = "on-request";
    approvals_reviewer = "auto_review";
    check_for_update_on_startup = false;
  } // lib.optionalAttrs hasKey {
    model_provider = "cliproxyapi";
    model = cfg.model;
    model_providers.cliproxyapi = {
      name = "CLIProxyAPI";
      base_url = cfg.url;
      wire_api = "responses";
      # /model's list (2. above). Without it Codex lists only the GPT models it ships with.
      model_catalog_url = "${lib.removeSuffix "/" cfg.url}/models";
      # 3. above. The key is read again every 5 minutes, and after a refused request.
      auth = {
        command = "${pkgs.coreutils}/bin/cat";
        args = [ keyPath ];
      };
    };
  });
  keyFile = pkgs.writeText "codex-cliproxyapi-key" cfg.apiKey;

  python = pkgs.python3.withPackages (ps: [ ps.tomli-w ]);
  jq = lib.getExe pkgs.jq;
  claudeHome = "${config.home.homeDirectory}/.claude";

  # Ctrl+G starts the editor from Codex itself, outside shell_environment_policy.
  # Only pass these two preferences to Codex, never Claude's keys or provider.
  launcher = pkgs.writeShellScriptBin "codex" ''
    for name in EDITOR VISUAL; do
      if value="$(${jq} -er --arg name "$name" '.env[$name] | strings | select(length > 0)' \
          ${lib.escapeShellArg claudeHome}/settings.json 2>/dev/null)"; then
        export "$name=$value"
      fi
    done
    exec ${lib.getExe codex} "$@"
  '';
in
{
  options.programs.codex.cliproxyapi = {
    url = lib.mkOption {
      type = lib.types.str;
      example = "http://mjolnir:8017/v1";
      description = ''
        CLIProxyAPI's OpenAI-style address, which Codex sends every request to.

        http://<machine>:<port>/v1: on mjolnir its own loopback, elsewhere
        mjolnir over the tailnet.
      '';
    };

    apiKey = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        CLIProxyAPI's client key (services.cliproxyapi.apiKey on its machine); empty writes nothing.

        Private: set it in the host file from the vault.
      '';
    };

    model = lib.mkOption {
      type = lib.types.str;
      default = codex.newestModel;
      defaultText = lib.literalExpression "the newest model the packaged Codex knows";
      example = "gpt-6.2-sol";
      description = ''
        The model Codex starts with: one CLIProxyAPI lists (GET <url>/models).

        GPT models go to the ChatGPT login in CLIProxyAPI, claude-* models to
        the Claude one. `codex -m <model>` or /model, which lists them all with
        their effort levels, picks another for a session.
      '';
    };
  };

  config = {
    home.packages = [ launcher ];

    # Real files, not home.file links: Codex writes to its config.toml, and links into the Nix
    # store are read-only. Mode 600 for both: the key is in one, and Codex keeps its own in the folder.
    # Claude Code's settings first (5. above), then this module's, which win where both set a key.
    home.activation.codexSettings = config.lib.dag.entryAfter [ "writeBoundary" ] ''
      codex_home=${lib.escapeShellArg codexHome}
      claude_home=${lib.escapeShellArg claudeHome}
      $DRY_RUN_CMD install -d -m 700 "$codex_home"

      imported="$(mktemp --suffix=.json)"
      ${jq} -e -f ${./from-claude.jq} "$claude_home/settings.json" >"$imported" 2>/dev/null \
        || ${jq} -n -f ${./from-claude.jq} >"$imported"
      ${lib.optionalString hasKey ''$DRY_RUN_CMD install -m 600 ${keyFile} ${lib.escapeShellArg keyPath}''}
      $DRY_RUN_CMD ${python}/bin/python3 ${./merge-config.py} "$codex_home/config.toml" \
        ${./claude-defaults.toml} "$imported" ${wanted}
      rm -f "$imported"

      # pm shell uploads these two files to the project's own agent homes.
      $DRY_RUN_CMD ${python}/bin/python3 -I ${./merge-instructions.py} \
        ${../../../../matrix/home/project-manager/agent-workflow.md} \
        "$claude_home/CLAUDE.md" "$codex_home/AGENTS.md"
    '';

    warnings = lib.optional (!hasKey) ''
      modules/home-manager/apps/codex is imported but
      programs.codex.cliproxyapi.apiKey is empty, so Codex was not pointed
      at CLIProxyAPI. Set it in the host file from the vault:

        programs.codex.cliproxyapi.apiKey = vault."matrix-key-cliproxyapi".password;
    '';
  };
}
