# assistant-shell — run the room and voice agent in a managed Matrix shell.
# Use it: imports = [ …/matrix/system/assistant-shell ] alongside the room and voice services.
# Set services.agent.phoneAddress to the phone's private network address.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.agent;
  phoneMpd = (import ../../helpers/voice-helper.nix { }).hasMpd "logos";
  owner = config.services.openshell.user;
  home = config.users.users.${owner}.home;
  root = "/var/lib/matrix-assistant";
  group = "matrix-assistant";
  unit = "matrix-openshell-shell-assistant.service";
  socket = "matrix-assistant-tools.socket";
  state = "/sandbox/.assistant";
  python = pkgs.python3.withPackages (ps: [ ps.aiohttp ]);
  src = pkgs.runCommand "matrix-shell-agent" { } ''
    mkdir -p "$out"
    cp ${cfg.src}/* "$out/"
    cp ${../../../modules/server/agent/shell_agent.py} "$out/shell_agent.py"
  '';
  # Only public settings go into the image. Both HTTP paths travel over
  # the same private Unix socket, whose host end owns the credentials.
  settings = pkgs.writeText "assistant-settings.json" (builtins.toJSON ({
    inherit state;
    inherit (cfg) model maxTokens maxSteps historyTurns httpTimeout;
    toolsSocket = "/sandbox/.services/tools.sock";
    mcpUrl = "http://localhost/mcp";
    endpoint = "http://localhost/v1/chat/completions";
  } // (if cfg.promptSkill == null then { inherit (cfg) prompt; } else {
    promptFile = "/sandbox/skills/${baseNameOf (toString cfg.promptSkill)}/SKILL.md";
  })));
  assistant = pkgs.writeShellScriptBin "assistant" ''
    export PATH="/bin:$PATH"
    cd /sandbox/work || exit 1
    exec ${python}/bin/python3 -Es ${src}/shell_agent.py ${settings} "$@"
  '';
  # The project proxy can reach the host's ADB server. Give curl a
  # separate public-web-only proxy so it cannot circumvent the phone API.
  webPort = 3130;
  webConfig = pkgs.writeText "assistant-web.json" (builtins.toJSON {
    log.level = "warn";
    inbounds = [ { type = "http"; listen = "127.0.0.1"; listen_port = webPort; } ];
    dns.servers = [ { type = "local"; tag = "local"; } ];
    route.rules = [
      { port = [ 80 443 ]; invert = true; action = "reject"; }
      { action = "resolve"; }
      { ip_is_private = true; action = "reject"; }
      { ip_cidr = [ "100.64.0.0/10" "169.254.0.0/16" "fe80::/10" ]; action = "reject"; }
    ];
    outbounds = [ { type = "direct"; } ];
  });
  curl = pkgs.writeShellScriptBin "curl" ''
    exec ${lib.getExe pkgs.curl} --proxy http://host.openshell.internal:${toString webPort} "$@"
  '';
  deviceClient = name: pkgs.writeScriptBin name
    ("#!${pkgs.python3}/bin/python3 -I\n" + builtins.readFile ./device_client.py);
  device = pkgs.runCommand "assistant-device" { } ''
    mkdir -p "$out"
    cp ${./files.py} "$out/files.py"
    cp ${../../../modules/server/agent-tools/user_files.py} "$out/user_files.py"
    cp ${./logos.py} "$out/logos.py"
    cp ${./device.py} "$out/device.py"
  '';
  roots = {
    mjolnir = home;
    storage = "/mnt/local-storage/Storage";
    nebuchadnezzar = "/mnt/ssh-nebuchadnezzar";
    logos = "/mnt/ssh-logos/assistant-shared";
    card = "/mnt/ssh-logos/assistant-card";
    work = "${root}/work";
  };
  frontEnd = {
    after = [ unit ];
    wants = [ unit ];
    serviceConfig.SupplementaryGroups = [ group ];
  };
in
{
  imports = [ ../../../modules/server/agent ../../../modules/server/openshell ];

  options.services.agent.phoneAddress = lib.mkOption {
    type = lib.types.nonEmptyStr;
    description = "Private address of the main phone for Android debugging and music playback.";
  };
  options.services.agent.promptSkill = lib.mkOption {
    type = lib.types.nullOr lib.types.path;
    default = null;
    description = "Skill directory to attach and read for each assistant request in place of the fixed prompt.";
  };

  config = {
    services.agent.shellSocket = "${root}/state/assistant.sock";
    services.agentTools.assistant = {
      inherit (cfg) model endpoint apiKey httpTimeout;
      webProxy = "http://127.0.0.1:${toString webPort}";
    };

    # Keep the server's socket in a separate directory the worker cannot
    # change. The setgid directory gives voice access to the reply socket
    # without giving it the gateway certificate or access to the history.
    users.groups.${group} = { };
    systemd.tmpfiles.rules = [
      "d ${root} 0751 root root -"
      "d ${root}/services 0711 root root -"
      "d ${root}/state 2750 ${owner} ${group} -"
      "d ${root}/work 0700 ${owner} users -"
    ];
    systemd.sockets.matrix-assistant-tools = {
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "${root}/services/tools.sock" ];
      socketConfig = {
        SocketUser = owner;
        SocketMode = "0600";
        Service = "matrix-server-agent-tools.service";
      };
    };
    systemd.services.matrix-server-agent-tools = {
      requires = [ socket ];
      after = [ socket ];
    };
    systemd.services.matrix-server-assistant = lib.mkIf (config.services ? assistant) frontEnd;
    systemd.services.matrix-server-voice = lib.mkIf (config.services ? voice) frontEnd;

    systemd.services.matrix-assistant-web = {
      description = "Public web access for the assistant";
      serviceConfig = {
        ExecStart = "${lib.getExe pkgs.sing-box} run -c ${webConfig}";
        DynamicUser = true;
        Restart = "on-failure";
      };
    };
    # Only the host handles ADB. Keep its keys, private network and raw
    # command interface out of the shell, including manual sessions.
    systemd.services.matrix-assistant-adb = {
      description = "Start the local Android debug server for the assistant";
      environment = { HOME = home; ADB_VENDOR_KEYS = "${home}/.android/vendor-keys"; };
      serviceConfig = {
        User = owner;
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.android-tools}/bin/adb -L tcp:localhost:5037 start-server";
      };
    };
    systemd.sockets.matrix-assistant-device = {
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "${root}/services/device.sock" ];
      socketConfig = { Accept = true; SocketUser = owner; SocketMode = "0600"; };
    };
    systemd.services."matrix-assistant-device@" = {
      description = "One assistant phone or file request";
      path = [ pkgs.android-tools pkgs.fdroidcl ] ++ lib.optional phoneMpd pkgs.mpc;
      environment = {
        HOME = home;
        LOGOS_SERIAL = "${cfg.phoneAddress}:5555";
        ADB_VENDOR_KEYS = "${home}/.android/vendor-keys";
        SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      } // lib.optionalAttrs phoneMpd {
        MPD_HOST = cfg.phoneAddress;
        MPD_PORT = "6600";
      };
      serviceConfig = {
        User = owner;
        StandardInput = "socket";
        StandardOutput = "socket";
        StandardError = "journal";
        RuntimeMaxSec = 240;
        NoNewPrivileges = true;
        UMask = "0077";
        ExecStart = "${pkgs.python3}/bin/python3 -Es ${device}/device.py ${lib.escapeShellArg (builtins.toJSON roots)}";
      };
    };
    systemd.services.matrix-openshell-shell-assistant = {
      after = [ socket "matrix-assistant-device.socket" "matrix-assistant-adb.service" "matrix-assistant-web.service" ];
      wants = [ socket "matrix-assistant-device.socket" "matrix-assistant-adb.service" "matrix-assistant-web.service" ];
    };
    services.openshell.shells = [ {
      name = "assistant";
      skills = lib.optional (cfg.promptSkill != null) cfg.promptSkill;
      command = [ "/bin/assistant" "serve" ];
      packages = [
        assistant (deviceClient "logos") (deviceClient "files")
        curl pkgs.gh pkgs.git pkgs.rsync
        pkgs.jq pkgs.findutils pkgs.gnugrep pkgs.gnused pkgs.python3 pkgs.tzdata
      ] ++ lib.optional phoneMpd (deviceClient "mpc") ++ import ./fct.nix { inherit pkgs lib state; };
      tcp = {
        web = { binary = lib.getExe pkgs.curl; host = "host.openshell.internal"; port = webPort; };
      };
      environment = {
        LANG = "C.UTF-8";
        TZ = ":${pkgs.tzdata}/share/zoneinfo/${if config.time.timeZone == null then "UTC" else config.time.timeZone}";
        SSL_CERT_FILE = "/etc/ssl/certs/ca-bundle.crt";
        XDG_DATA_HOME = "${state}/data";
      };
      paths = [
        { source = "${root}/services"; target = "/sandbox/.services"; }
        { source = "${root}/state"; target = state; readOnly = false; }
        { source = "${root}/work"; target = "/sandbox/work"; readOnly = false; }
      ];
    } ];
  };
}
