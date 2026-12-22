# sms — the SMS bridge: the texts of every phone Nixup configures, as Matrix rooms (appservice).
#
# How it works:
#   1. sms_bridge.py, an appservice on this host: one Matrix user per phone
#      number (@sms_<number>), one room per conversation ("SMS: <number>"),
#      made for the phone's owner (the admin, or whoever deviceOwners names).
#   2. Each phone runs modules/android/services/sms-bridge as root: it reads
#      its new texts and hands them to this bridge over the tailnet, and asks
#      it for the texts to send, which the phone's own SMS app sends. Nothing
#      has to reach the phone. Any phone with the phones' key is taken, under its
#      own name; no phone is listed here.
#   3. What the owner writes in a room goes out from the phone the
#      conversation was last on (or another of theirs); what could not be sent
#      is said in the room. Inviting @sms_<number> to a room starts a
#      conversation with a new number.
#   4. Same appservice, users and rooms as the KDE Connect bridge before it:
#      its rooms (smsKdeconnect/state.json) are taken over at the first start.
#
# Use it:      import it in a host: imports = [ …/modules/server/synapse/sms.nix ];
#              and in each phone modules/android/services/sms-bridge, with
#              services.sms-bridge.server = "http://<this host's tailnet address>:<port>"
# Settings:    appservice (id, hsToken, asToken), from the vault in the host
#              file; the phones' key is made from asToken, so there is nothing
#              new to keep
{ config, pkgs, lib, ... }:
let

  synapse = config.services.synapse;
  cfg = synapse.bridges.sms;
  serverName = synapse.serverName;
  statePath = "${synapse.dataPath}/sms";

  # The appservice of the KDE Connect bridge, kept: Synapse knows its users
  # (sms_…) as this appservice's, and its rooms go on with them.
  appservice = cfg.appservice;

  # The phones' key, made from the appservice token. The phone module
  # (modules/android/services/sms-bridge) makes it the same way.
  phoneKey = builtins.hashString "sha256" "matrix-sms-phones:${appservice.asToken or ""}";

  # "sam" or "@sam:server": a user of this server either way.
  matrixId = user: if lib.hasPrefix "@" user then user else "@${user}:${serverName}";

  python = pkgs.python3.withPackages (ps: [ ps.aiohttp ]);

  # One directory, because the program imports the shared Matrix client from
  # beside itself.
  bridgeSrc = pkgs.runCommand "sms-bridge-src" { } ''
    mkdir -p $out
    cp ${./sms_bridge.py} $out/bridge.py
    cp ${import ./matrix-client-lib.nix { inherit pkgs; }} $out/matrix_client.py
  '';

  # Synapse reaches the bridge at this host's tailnet address: inside its
  # container, localhost is the container.
  registration = pkgs.writeText "sms-registration.yaml" (builtins.toJSON {
    id = appservice.id or "sms";
    url = "http://${synapse.address}:${toString cfg.port}";
    as_token = appservice.asToken or "";
    hs_token = appservice.hsToken or "";
    sender_localpart = "${cfg.userPrefix}bot";
    rate_limited = false;
    protocols = [ "sms" ];
    namespaces = {
      users = [ { exclusive = true; regex = "@${lib.escapeRegex cfg.userPrefix}.*:${lib.escapeRegex serverName}"; } ];
      aliases = [ ];
      rooms = [ ];
    };
  });

  bridgeConfig = pkgs.writeText "sms-bridge.json" (builtins.toJSON {
    homeserver = "http://127.0.0.1:${toString synapse.port}";
    domain = serverName;
    owner = matrixId synapse.admin.username;
    deviceOwners = lib.mapAttrs (_: matrixId) cfg.deviceOwners;
    observers = cfg.observers;
    userPrefix = cfg.userPrefix;
    botLocalpart = "${cfg.userPrefix}bot";
    appserviceId = appservice.id or "sms";
    asToken = appservice.asToken or "";
    hsToken = appservice.hsToken or "";
    inherit phoneKey;
    statePath = "${statePath}/state.json";
    importStatePath = "${synapse.dataPath}/smsKdeconnect/state.json";
    # The tailnet address only: the phones come over the tailnet, and Synapse
    # (in its container) reaches the host there too.
    listenHost = synapse.address;
    listenPort = cfg.port;
    jobTimeoutSeconds = cfg.jobTimeoutSeconds;
  });
in
{
  imports = [ ./. ];   # Synapse itself (this folder)

  options.services.synapse.bridges.sms = {
    appservice = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = lib.literalExpression ''{ id = "sms"; asToken = "<random>"; hsToken = "<random>"; }'';
      description = ''
        The appservice the SMS users belong to (the KDE Connect bridge's): id, asToken and hsToken.

        Synapse and the bridge check each other with the two tokens, and the
        phones' key is made from asToken. Private: set it in the host file
        from the vault.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8090;
      description = ''
        Port the bridge listens on, for Synapse and for the phones.

        The phones' services.sms-bridge.server points here:
        http://<this host's tailnet address>:<port>.
      '';
    };

    userPrefix = lib.mkOption {
      type = lib.types.str;
      default = "sms_";
      description = ''
        Name prefix for the per-number users and the bridge's bot.

        The KDE Connect bridge's, so its users go on in their rooms. The bot
        is `<prefix>bot`: Synapse lets the bridge act only as users in that
        namespace.
      '';
    };

    deviceOwners = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = { pixel = "guest"; };
      description = ''
        Whose each phone is, by its name (its networking.hostName).

        A phone named here has its rooms made for that user (a user name of
        this server, or a full @user:server), and only that user can send
        texts from it. Every other phone is the admin's.
      '';
    };

    observers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "@observer:example.com" ];
      description = ''
        More Matrix users invited to every room the bridge makes.

        They only watch: nothing they say goes to a phone. Rooms made before
        one was added get the invite when the bridge next starts.
      '';
    };

    jobTimeoutSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 600;
      description = ''
        How long a text written in Matrix waits for its phone, in seconds.

        A phone that is away (switched off, no network) takes it when it is
        back. After this long it is dropped, and the room says it was not sent.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = (appservice.asToken or "") != "" && (appservice.hsToken or "") != "";
        message = ''
          synapse.bridges.sms needs its appservice (bridges.sms.appservice,
          from the vault), with id, hsToken and asToken: the appservice the
          SMS users belong to. Synapse and the bridge check each other with
          those, and the phones' key is made from asToken.
        '';
      }
    ];

    # 0755: the Synapse container (another user) reads registration.yaml here.
    systemd.tmpfiles.rules = [
      "d ${statePath} 0755 ${synapse.user} users -"
    ];

    # Synapse reads /data/sms/registration.yaml (see default.nix) and will not
    # start without it, so it is put there first.
    systemd.services."matrix-server-synapse-sms-registration" = {
      description = "Put the SMS bridge's appservice registration in place";
      wantedBy = [ "multi-user.target" ];
      before = [ "docker-matrix-server-synapse.service" ];
      requiredBy = [ "docker-matrix-server-synapse.service" ];
      after = [ "systemd-tmpfiles-setup.service" ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      script = ''
        install -D -m 0644 -o ${synapse.user} -g users ${registration} ${statePath}/registration.yaml
      '';
    };

    # Synapse reads registrations only when it starts.
    systemd.services."docker-matrix-server-synapse".restartTriggers = [ registration ];

    systemd.services."matrix-server-synapse-sms" = {
      description = "SMS bridge: the phones' texts in Matrix";
      wantedBy = [ "multi-user.target" ];
      after = [ "docker-matrix-server-synapse.service" "network-online.target" ];
      wants = [ "network-online.target" ];
      restartTriggers = [ registration ];
      serviceConfig = {
        User = synapse.user;
        Group = "users";
        SyslogIdentifier = "matrix-sms";
        ExecStart = "${python}/bin/python3 ${bridgeSrc}/bridge.py --config ${bridgeConfig}";
        Restart = "always";
        RestartSec = "10s";
      };
    };
  };
}
