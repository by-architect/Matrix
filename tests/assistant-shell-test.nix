# Evaluate the worker, the room and the voice service without a live vault.
{ nixpkgs ? <nixpkgs>, phoneMpd ? (import ../matrix/helpers/voice-helper.nix { }).hasMpd "logos" }:
let
  pkgs = import nixpkgs { };
  inherit (pkgs) lib;
  # Limit the fixture to the services and settings under test.
  withoutImports = module: { config, lib, pkgs, ... }@args:
    (import module args) // { imports = [ ]; };
  system = import (nixpkgs + "/nixos/lib/eval-config.nix") {
    system = pkgs.stdenv.hostPlatform.system;
    specialArgs.pkgs-unstable = pkgs;
    modules = [
      ../modules/server/openshell
      ../modules/server/cliproxyapi
      ../modules/server/nextcloud
      ../modules/server/synapse/sms.nix
      ../modules/server/synapse/mail-fetch.nix
      (withoutImports ../modules/server/agent-tools)
      (withoutImports ../modules/server/planner)
      (withoutImports ../modules/server/agent)
      ../matrix/system/public-web.nix
      (withoutImports ../matrix/system/assistant-shell)
      (withoutImports ../matrix/system/voice)
      (withoutImports ../modules/server/assistant)
      (withoutImports ../modules/server/nextcloud/agent-tools.nix)
      (withoutImports ../modules/server/synapse/agent-tools.nix)
      {
        config = {
          boot.isContainer = true;
          system.stateVersion = "26.05";
          networking.hostName = "local";
          users.users.owner = { isNormalUser = true; uid = 1001; };
          services = {
            serverApps.user = "owner";
            openshell = { user = "owner"; address = "127.0.0.1"; dnsName = "local.test"; selfCheck = false; };
            cliproxyapi = { settings.server.port = 8017; apiKey = "unused"; };
            agent = {
              model = "gpt-6.3-astra(high)";
              promptSkill = ../matrix/shell-skills/personal-assistant;
              phoneAddress = "192.0.2.1";
            };
            agentTools = {
              address = "127.0.0.1";
              weatherLocation = "Istanbul";
              vision.model = cfg.services.agent.model;
            };
            assistant = { user = "owner"; password = "unused"; };
            voice = { address = "127.0.0.1"; allowedHosts = [ ]; };
            nextcloud = {
              user = "owner"; address = "127.0.0.1"; dataPath = "/tmp/nextcloud";
              admin = { username = "owner"; password = "unused"; };
              database = { name = "cloud"; user = "owner"; password = "unused"; };
              agentTools = { password = "unused"; shellTasksUser = "owner"; };
            };
            synapse = {
              user = "owner"; serverName = "local.test"; address = "127.0.0.1";
              admin = { username = "owner"; password = "unused"; };
              dataPath = "/tmp/synapse";
              bridges.sms.appservice = { asToken = "unused"; hsToken = "unused"; };
              bridges.postmoogle.fetch.accounts.inbox.address = "inbox@example.invalid";
              agentTools.shellMailUser = "owner";
              agentTools.musicBot = "music";
            };
          };
        };
      }
    ];
  };
  cfg = system.config;
  shell = lib.findFirst (s: s.name == "assistant") null cfg.services.openshell.shells;
  names = map lib.getName shell.packages;
  units = cfg.systemd.services;
  sockets = cfg.systemd.sockets;
  toolSockets = [
    "matrix-assistant-tools.socket" "matrix-nextcloud-tasks.socket"
    "matrix-planner.socket" "matrix-synapse-mail.socket"
  ];
  service = units.matrix-server-agent-tools;
  serviceText = cfg.systemd.units."matrix-server-agent-tools.service".text;
  # Moving only the listener must change the service unit that NixOS compares.
  oldPath = (system.extendModules {
    modules = [ {
      systemd.sockets.matrix-synapse-mail = {
        listenStreams = lib.mkForce [ "/run/matrix-synapse-mail.sock" ];
        socketConfig.Symlinks = lib.mkForce [ ];
      };
    } ];
  }).config;
  agent = cfg.services.agent;
  errors = map (c: c.message) (lib.filter (c: !c.assertion) cfg.assertions);
in
assert lib.assertMsg (errors == [ ]) (builtins.toJSON errors);
assert agent.model == "gpt-6.3-astra(high)";
assert agent.settings.model == agent.model;
assert cfg.services.agentTools.assistant.model == agent.model;
assert cfg.services.agentTools.vision.model == agent.model;
assert agent.promptSkill == ../matrix/shell-skills/personal-assistant;
assert shell.skills == [ agent.promptSkill ];
assert cfg.services.agentTools.weatherLocation == "Istanbul";
assert cfg.services.agentTools.groups.chat.config.smsPrefix == "sms_";
assert lib.elem "music" cfg.services.agentTools.groups.chat.tools;
assert lib.all (name: lib.elem name cfg.services.agentTools.groups.nextcloud.tools)
  [ "calendar" "tasks" "contacts" "cloud_files" "cloud_search" "cloud_api" ];
assert builtins.attrNames agent.settings == [ "httpTimeout" "model" "shellSocket" ];
assert shell.name == "assistant" && shell.command == [ "/bin/assistant" "serve" ];
assert lib.all (name: lib.elem name names)
  [ "gh" "curl" "rsync" "fct" "fct-cp" "fct-rsync" "logos" "files" "assistant" ];
assert lib.elem "mpc" names == phoneMpd;
assert !lib.elem "android-tools" names && !lib.elem "fct-rm" names && !lib.elem "fct-mv" names;
assert !shell.network && builtins.attrNames shell.tcp == [ "web" ];
assert shell.tcp.web.host == "host.openshell.internal" && shell.tcp.web.port == 3130;
assert (units."matrix-assistant-device@".environment.MPD_HOST or null) ==
  (if phoneMpd then agent.phoneAddress else null);
assert (units."matrix-assistant-device@".environment.MPD_PORT or null) ==
  (if phoneMpd then "6600" else null);
assert shell.providers == [ "matrix-github" ];
assert lib.all (share: lib.hasPrefix "/var/lib/matrix-assistant/" share.source) shell.paths;
assert (builtins.head shell.paths).readOnly;
assert lib.elem "matrix-openshell-image-assistant.service" units.matrix-openshell-shell-assistant.requires;
assert lib.hasInfix "matrix-shell-assistant:" units.matrix-openshell-image-assistant.serviceConfig.ExecStart;
assert lib.all (s: s.socketConfig.SocketMode == "0600" && s.socketConfig.SocketUser == "owner")
  [ sockets.matrix-assistant-tools sockets.matrix-assistant-device ];
# NixOS reads Sockets= from the generated service when switching. The
# phone socket runs its own service and must never be handed to agent-tools.
assert service.serviceConfig.Sockets == toolSockets;
assert lib.hasInfix "X-NotSocketActivated=true" serviceText;
assert serviceText != oldPath.systemd.units."matrix-server-agent-tools.service".text;
assert lib.all (name: lib.elem name service.requires && lib.elem name service.after
  && lib.hasInfix "Sockets=${name}\n" serviceText) toolSockets;
assert lib.all (u: !(u.serviceConfig ? LoadCredential)
  && lib.elem "matrix-openshell-shell-assistant.service" u.after
  && lib.elem "matrix-assistant" u.serviceConfig.SupplementaryGroups)
  [ units.matrix-server-assistant units.matrix-server-voice ];
assert lib.hasInfix "device.py" units."matrix-assistant-device@".serviceConfig.ExecStart;
assert lib.elem "matrix-public-web.service" units.matrix-openshell-shell-assistant.wants;
assert lib.hasInfix "matrix-public-web.json" units.matrix-public-web.serviceConfig.ExecStart;
true
