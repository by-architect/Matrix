# postmoogle — the Postmoogle email bridge: mail in and out of Matrix rooms.
#
# How it works:
#   1. Runs Postmoogle in Docker. It logs in as a normal Matrix user (made on
#      first start), not as an appservice.
#   2. A room becomes a mailbox with `!pm` commands typed in that room.
#   3. Sent mail goes out through an SMTP relay (`relay` / `relayFrom`).
#   4. Mail from the internet needs a public port 25, which this host lacks;
#      mail-fetch.nix pulls it from IMAP accounts instead.
#   5. Emails look clean, with their photos, and the bot makes the room of
#      every fetched mailbox by itself (`setupRooms`), so no `!pm` commands
#      are needed. That is our change (etkecc/postmoogle#19), now upstream.
#   6. Any message of an email conversation can be answered, your own replies
#      too (postmoogle-replies.patch). The patched program is built here and
#      mounted over the one in the image (`package`).
#
# Use it:      import it in a host: imports = [ …/modules/server/synapse/postmoogle.nix ];
# Settings:    in the host file, from the vault: password, dataSecret, and the
#              relay (relayHost, relayPort, relayUsername, relayPassword) or relayFrom
{ config, pkgs, lib, ... }:
let
  cfg = config.services.synapse.bridges.postmoogle;
  serviceName = "matrix-server-synapse-postmoogle";
  network = "synapse-net";
  cfgPath = "${config.services.synapse.dataPath}/postmoogle";
  serverName = config.services.synapse.serverName;

  # The mailboxes the bot sets up: one per fetched account, answered through
  # that account's own server.
  fetchAccounts = lib.optionalAttrs (cfg ? fetch) cfg.fetch.accounts;   # mail-fetch.nix, when imported
  smtpURL = smtp: "smtp://${lib.strings.escapeURL smtp.username}:${lib.strings.escapeURL smtp.password}"
    + "@${smtp.host}:${toString smtp.port}";
  mailboxSetup = lib.mapAttrsToList (_: account: {
    address = "${account.mailbox}@${account.domain}";
    inherit (cfg) owner;
    relay = lib.optionalString (account.smtp != null) (smtpURL account.smtp);
  }) fetchAccounts;

  # The commit the pinned image is built from, with our fix for replies.
  # Keep `rev` the same as the image's.
  patchedPostmoogle = pkgs.buildGoModule {
    pname = "postmoogle";
    version = "0.9.31-unstable-2026-09-30";
    src = pkgs.fetchFromGitHub {
      owner = "etkecc";
      repo = "postmoogle";
      rev = "5b9e4437dba91f1dea54a683834d7d4e2d590415";
      hash = "sha256-Jgxat2IdNl1x/UDMbK2+tNpVLdSwAI756h0vHK8vb74=";
    };
    patches = [ ./postmoogle-replies.patch ];
    vendorHash = null;   # upstream keeps its libraries in vendor/
    subPackages = [ "cmd/postmoogle" ];
    # As upstream builds it. The image has no C library, so it must be static.
    env.CGO_ENABLED = 0;
    tags = [ "timetzdata" "goolm" ];
    ldflags = [ "-s" "-w" ];
    checkPhase = ''
      runHook preCheck
      go test -tags timetzdata,goolm ./internal/bot
      runHook postCheck
    '';
    meta.mainProgram = "postmoogle";
  };
in
{
  imports = [ ./. ];   # Synapse itself (this folder)

  options.services.synapse.bridges.postmoogle = {
    isAppservice = lib.mkOption {
      type = lib.types.bool;
      default = false;
      internal = true;
      readOnly = true;
      description = ''
        Always false: Postmoogle is a normal user, not an appservice.

        It writes no registration.yaml, and Synapse will not start if it is
        pointed at a missing file, so this keeps it out of Synapse's list.
      '';
    };

    image = lib.mkOption {
      type = lib.types.str;
      # "latest" as built from upstream main at 5b9e443 (2026-09-30), the
      # merge of our pull request #19. No release has it yet (v0.9.31 is
      # older), so this is pinned by digest; move to the next v0.9.x tag once
      # it is out.
      default = "ghcr.io/etkecc/postmoogle@sha256:6b6fa02c230f360d752ba315bf997ee04aded2e90bee7821c9ff1e281042c71f";
      description = ''
        Container image.

        Needs a build with etkecc/postmoogle#19 (clean emails with their
        photos, `setupRooms`): upstream main from 2026-09-30 on.
      '';
    };

    package = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = patchedPostmoogle;
      defaultText = lib.literalMD "the image's version with postmoogle-replies.patch";
      description = ''
        Postmoogle program to run instead of the one in `image`.

        The default fixes answers to your own replies ("cannot find parent
        email") and to emails inside a thread ("Cannot start threads from an
        event with a relation"). Null runs the image's own program: use that
        for an image that has this fix. Any other program must be static,
        since the image has no C library.
      '';
    };

    setupRooms = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Let the bot make a room for each fetched mailbox that has none.

        Needs `fetch`. The room is named after the address and
        `owner` is invited to it. The bot sets its domain and the relay for
        replies (the account's smtp block), so no `!pm` commands are needed.
        Rooms that already exist are kept; only their domain and relay are
        set again on every start.
      '';
    };

    owner = lib.mkOption {
      type = lib.types.str;
      default = "@${config.services.synapse.admin.username}:${serverName}";
      defaultText = lib.literalExpression ''"@<admin>:<serverName>"'';
      description = ''
        Matrix user who owns the mailbox rooms the bot makes.

        Invited to every new mailbox room and made its admin. Synapse's admin
        (services.synapse.admin.username) by default: the account you use in
        Element.
      '';
    };

    login = lib.mkOption {
      type = lib.types.str;
      default = "postmoogle";
      description = ''
        Matrix user name the bridge logs in as.

        Made on first start with `password`.
      '';
    };

    password = lib.mkOption {
      type = lib.types.str;
      description = "Password of the bridge's Matrix user (`login`). Private: set it in the host file from the vault.";
    };

    dataSecret = lib.mkOption {
      type = lib.types.str;
      description = ''
        Key Postmoogle encrypts the account data it keeps in Matrix with.

        Losing it means losing the mailbox configuration. Private: set it in
        the host file from the vault.
      '';
    };

    domains = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "mail.example.com" ];
      description = ''
        Email domains to accept mail for.

        Each mailbox gets an address at one of these. For real mail to
        arrive, their MX records must point at this host.
      '';
    };

    smtpPort = lib.mkOption {
      type = lib.types.port;
      default = 25;
      description = ''
        Host port for incoming mail (SMTP).

        Mail from the internet needs this open to the internet, which a
        tailnet-only host is not.
      '';
    };

    submissionPort = lib.mkOption {
      type = lib.types.port;
      default = 587;
      description = "Host port for SMTP submission over TLS.";
    };

    relay = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Send mail through the relay in relayHost, relayPort, relayUsername and relayPassword.

        Direct delivery from a home or tailnet-only machine does not work:
        receivers reject it, and ISPs often block outgoing port 25. A relay
        is another mail server that delivers for you. `relayFrom`, when set,
        is used instead.
      '';
    };

    relayHost = lib.mkOption {
      type = lib.types.str;
      default = "";
      example = "smtp.example.com";
      description = ''
        Server of the relay (`relay`), or "".

        Only used with `relay` on and no `relayFrom`. Private: set it in the
        host file from the vault.
      '';
    };

    relayPort = lib.mkOption {
      type = lib.types.str;
      example = "587";
      description = "Port of the relay, as text. Private: set it in the host file from the vault.";
    };

    relayUsername = lib.mkOption {
      type = lib.types.str;
      description = "Login name at the relay. Private: set it in the host file from the vault.";
    };

    relayPassword = lib.mkOption {
      type = lib.types.str;
      description = "Password at the relay. Private: set it in the host file from the vault.";
    };

    relayFrom = lib.mkOption {
      type = lib.types.nullOr (lib.types.attrsOf lib.types.anything);
      default = null;
      example = lib.literalExpression "config.services.synapse.bridges.postmoogle.fetch.accounts.disroot.smtp";
      description = ''
        A mail account's smtp block to send all mail through.

        For example a fetched account's (fetch.accounts.disroot.smtp), so its
        login is not copied into the relay* options. Used for every mailbox;
        a room can pick another account with `!pm relay`. With no relay here
        or in the room, sending fails with "cannot connect to any SMTP server".
      '';
    };

    listen = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Open Postmoogle's SMTP ports on the host.

        Off makes it send-only. Mail from the internet only ever comes to
        port 25 (MX records carry no port), so changing `smtpPort` cannot
        make that work. Left on, apps on the tailnet can still use it as a
        plain SMTP server to post mail into rooms.
      '';
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Open the SMTP ports in the firewall.";
    };
  };

  config = {
    assertions = [
      {
        assertion = !config.services.synapse.bridges.postmoogle.relay
                    || config.services.synapse.bridges.postmoogle.relayFrom != null
                    || config.services.synapse.bridges.postmoogle.relayHost != "";
        message = ''
          postmoogle.relay is on but relayHost is empty. Set relayHost,
          relayPort, relayUsername and relayPassword in the host file (from
          the vault), or relayFrom — an empty relay host makes
          Postmoogle fall back to direct delivery, which silently fails.
        '';
      }
    ];

    systemd.tmpfiles.rules = [
      "d ${cfgPath} 0777 ${config.services.synapse.user} users -"
    ];

    virtualisation.oci-containers.containers.${serviceName} = {
      image = cfg.image;
      ports = lib.optionals config.services.synapse.bridges.postmoogle.listen [
        "${toString config.services.synapse.bridges.postmoogle.smtpPort}:25"
        "${toString config.services.synapse.bridges.postmoogle.submissionPort}:587"
      ];
      volumes = [ "${cfgPath}:/data" ]
        ++ lib.optional (cfg.package != null) "${cfg.package}/bin/postmoogle:/bin/postmoogle:ro";
      # Must be numeric: the image has no /etc/passwd, so Docker cannot look
      # up its `USER app` and will not create the container ("unable to find
      # user app"). 1000 is that user; 100 is the users group.
      user = "1000:100";
      environment = {
        # Reached over the shared docker network, so this stays http and
        # internal regardless of how clients reach Synapse from outside.
        POSTMOOGLE_HOMESERVER = "http://synapse:8008";
        POSTMOOGLE_LOGIN = config.services.synapse.bridges.postmoogle.login;
        POSTMOOGLE_PASSWORD = cfg.password;
        POSTMOOGLE_DOMAINS = lib.concatStringsSep " "
          config.services.synapse.bridges.postmoogle.domains;
        POSTMOOGLE_PORT = "25";
        POSTMOOGLE_TLS_PORT = "587";
        # Encrypts the account data Postmoogle stores in Matrix; losing it
        # means losing the mailbox configuration.
        POSTMOOGLE_DATA_SECRET = cfg.dataSecret;
        POSTMOOGLE_DB_DIALECT = "sqlite3";
        # The file our fork used while it was tested here: it holds the newest
        # sync and encryption state, upgraded by the same Matrix library that
        # upstream ships now. (postmoogle.db is the old v0.9.31 one, unused.)
        POSTMOOGLE_DB_DSN = "/data/postmoogle-fork.db";
        POSTMOOGLE_ADMINS = "@${config.services.synapse.admin.username}:${serverName}";
      } // lib.optionalAttrs (config.time.timeZone != null) {
        # Shows when an email was sent, in this zone, if it came late.
        TZ = config.time.timeZone;
      } // lib.optionalAttrs (cfg.setupRooms && mailboxSetup != [ ]) {
        POSTMOOGLE_MAILBOXES_SETUP = builtins.toJSON mailboxSetup;
      } // lib.optionalAttrs (config.services.synapse.bridges.postmoogle.relay
                              && config.services.synapse.bridges.postmoogle.relayFrom == null) {
        POSTMOOGLE_RELAY_HOST = cfg.relayHost;
        POSTMOOGLE_RELAY_PORT = cfg.relayPort;
        POSTMOOGLE_RELAY_USERNAME = cfg.relayUsername;
        POSTMOOGLE_RELAY_PASSWORD = cfg.relayPassword;
      } // lib.optionalAttrs (config.services.synapse.bridges.postmoogle.relayFrom != null) {
        POSTMOOGLE_RELAY_HOST = config.services.synapse.bridges.postmoogle.relayFrom.host;
        POSTMOOGLE_RELAY_PORT = toString config.services.synapse.bridges.postmoogle.relayFrom.port;
        POSTMOOGLE_RELAY_USERNAME = config.services.synapse.bridges.postmoogle.relayFrom.username;
        POSTMOOGLE_RELAY_PASSWORD = config.services.synapse.bridges.postmoogle.relayFrom.password;
      };
      extraOptions = [ "--network=${network}" "--network-alias=postmoogle" ]
        ++ config.services.synapse.dnsOptions;
      dependsOn = [ "matrix-server-synapse" ];
    };

    systemd.services = {
      "docker-${serviceName}" = {
        after = [ "docker-network-${network}.service" "${serviceName}-user.service" ];
        requires = [ "docker-network-${network}.service" ];
        # Every start logs in again. The container default (retry at once,
        # give up after five fails in ten seconds) hit Synapse's login limit
        # (HTTP 429) within seconds and then left the bot dead for good, with
        # mail waiting. Slow retries, and never giving up.
        startLimitIntervalSec = 0;
        serviceConfig = {
          ExecStartPre = import ../docker-network-pre-start.nix { inherit config pkgs lib serviceName network; };
          Restart = lib.mkForce "always";
          RestartSec = "30s";
        };
      };

      # Postmoogle cannot create its own account: it just logs in and exits if
      # the credentials fail. Register it the same way the admin account is,
      # through the shared secret already in homeserver.yaml.
      "${serviceName}-user" = {
        description = "Create the Postmoogle Matrix account";
        wantedBy = [ "multi-user.target" ];
        after = [ "docker-matrix-server-synapse.service" ];
        requires = [ "docker-matrix-server-synapse.service" ];
        before = [ "docker-${serviceName}.service" ];
        path = with pkgs; [ docker coreutils ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          for _ in $(seq 1 60); do
            docker exec matrix-server-synapse \
              curl -sf http://localhost:8008/_matrix/client/versions >/dev/null 2>&1 && break
            sleep 5
          done

          # Non-zero once the account exists, which is every boot after the
          # first.
          docker exec matrix-server-synapse register_new_matrix_user \
            -c /config/homeserver.yaml \
            -u ${lib.escapeShellArg config.services.synapse.bridges.postmoogle.login} \
            -p ${lib.escapeShellArg cfg.password} \
            --no-admin http://localhost:8008 2>&1 | grep -v "User ID already taken" || true
        '';
      };
    };

    networking.firewall.allowedTCPPorts =
      lib.optionals (config.services.synapse.bridges.postmoogle.openFirewall
                     && config.services.synapse.bridges.postmoogle.listen) [
        config.services.synapse.bridges.postmoogle.smtpPort
        config.services.synapse.bridges.postmoogle.submissionPort
      ];
  };
}
