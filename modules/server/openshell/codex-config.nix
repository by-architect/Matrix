# codex-config — Codex's settings in a sandbox image: /etc/codex/config.toml.
#
# Codex reads /etc/codex/config.toml first and the user's ~/.codex/config.toml
# over it, so the sandbox's own Codex settings can still change anything here.
# Used by OpenShell's sandbox image (./default.nix) and T3 Code's
# (modules/server/t3code).
#
#   port    CLIProxyAPI's port on the host (services.cliproxyapi.settings.server.port)
#   model   the model Codex starts with
#   project whether to fall back to CLAUDE.md for project instructions
{ pkgs, port, model, project ? false, skillDirs ? [ ] }:

let
  defaults = builtins.fromTOML (builtins.readFile ../../home-manager/apps/codex/claude-defaults.toml);
  settings = if project then defaults else builtins.removeAttrs defaults [ "project_doc_fallback_filenames" ];
  baseUrl = "http://host.openshell.internal:${toString port}/v1";
in
(pkgs.formats.toml { }).generate "codex-sandbox-config.toml" (settings // {
  model_provider = "cliproxyapi";
  inherit model;
  # Every request goes to the host's CLIProxyAPI, as host.openshell.internal. The key is the
  # provider's (OpenShell's provider "codex"): a stand-in here, which the sandbox's supervisor
  # swaps for the real one only on Codex's own requests to CLIProxyAPI.
  model_providers.cliproxyapi = {
    name = "CLIProxyAPI";
    base_url = baseUrl;
    env_key = "CLIPROXYAPI_API_KEY";
    wire_api = "responses";
    # /model lists every model CLIProxyAPI serves, Claude's too, with its effort levels.
    # Without it Codex lists only the GPT models it ships with.
    model_catalog_url = "${baseUrl}/models";
  };
  # The OpenShell sandbox is the wall around Codex. Codex's own sandbox (bubblewrap) needs
  # namespaces a container is not given, so Codex runs its commands without it.
  sandbox_mode = "danger-full-access";
  # Run the packaged binary directly. OpenShell can block the daemon's
  # executable copy in the writable home directory.
  features = settings.features // { daemon_auto_start = false; };
  # Keep background traffic off even when the network proxy is available.
  check_for_update_on_startup = false;
  analytics.enabled = false;
  feedback.enabled = false;
} // pkgs.lib.optionalAttrs project {
  # Also applies when a project leaves Python out of its image and the
  # launcher cannot refresh preferences in the writable Codex home.
  model_reasoning_effort = "max";
} // pkgs.lib.optionalAttrs (skillDirs != [ ]) {
  sandbox_workspace_write.writable_roots = skillDirs;
})
