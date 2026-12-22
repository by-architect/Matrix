# synapse — the Matrix homeserver that every bridge here plugs into.
#
# How it works:
#   1. Runs Synapse and its Postgres database as two Docker containers.
#   2. homeserver.yaml is built from these options and mounted read-only.
#   3. On first start it makes the signing key, the admin account and any
#      `extraUsers`. Sign-up is closed.
#   4. Each bridge has its own file here, with its settings under
#      `bridges.<name>`. A host imports the bridges it wants; each brings
#      this file with it.
#
# Use it:      import it in a host: imports = [ …/modules/server/synapse ];
#              with its name: services.synapse.serverName = "<name>"; and the
#              bridges it should run (./whatsapp.nix, …), which bring this file with them
# Settings:    in the host file, from the vault: admin (username, password),
#              database (user, password, name), registrationSharedSecret,
#              macaroonSecretKey and formSecret
{ config, pkgs, lib, ... }:
let

  # The registration.yaml of every bridge the host imports. Synapse will not
  # start if it is pointed at a file that does not exist, so a bridge that
  # logs in as a normal user (writes no registration.yaml) sets
  # `isAppservice = false` and is left out. Bridges that say nothing count as
  # appservices.
  bridges = config.services.synapse.bridges or { };
  enabledBridges = lib.filter
    (b: bridges.${b}.isAppservice or true)
    (builtins.attrNames bridges);

  # The host part of publicBaseUrl: "https://mjolnir.tail….ts.net" ->
  # "mjolnir.tail….ts.net".
  publicHost = lib.head (lib.splitString ":" (lib.head (lib.splitString "/"
    (lib.last (lib.splitString "://" config.services.synapse.publicBaseUrl)))));

  # Written from Nix and mounted read-only, so the container cannot drift
  # from it. Only the signing key is made by Synapse itself (unit below).
  homeserverConfig = pkgs.writeText "homeserver.yaml" ''
    server_name: "${config.services.synapse.serverName}"
    pid_file: /data/homeserver.pid
    signing_key_path: "/data/signing.key"
    report_stats: false

    listeners:
      - port: 8008
        tls: false
        type: http
        x_forwarded: true
        bind_addresses: ['0.0.0.0']
        resources:
          - names: [client, federation]
            compress: false

    database:
      name: psycopg2
      args:
        user: "${config.services.synapse.database.user}"
        password: "${config.services.synapse.database.password}"
        database: "${config.services.synapse.database.name}"
        host: postgres
        port: 5432
        cp_min: 5
        cp_max: 10

    # Tailscale addresses are in 100.64.0.0/10, the carrier-grade NAT range,
    # which Synapse blacklists by default along with every other private
    # range. That blacklist covers outbound requests to push gateways, so a
    # pusher pointing at a tailnet address is refused before it is tried — and
    # the refusal is reported as "DNSLookupError: no results for hostname
    # lookup", because the resolver drops the blacklisted addresses and finds
    # nothing left. Nothing is wrong with DNS; curl from inside the same
    # container resolves it fine.
    #
    # Whitelisting the range is what makes phone notifications work at all
    # here: the whole deployment is reachable only over the tailnet.
    ${lib.optionalString (config.services.synapse.ipRangeWhitelist != [ ]) ''
    ip_range_whitelist:
    ${lib.concatMapStringsSep "
" (r: "  - '${r}'")
        config.services.synapse.ipRangeWhitelist}
    ''}
    public_baseurl: "${config.services.synapse.publicBaseUrl}"
    serve_server_wellknown: true

    log_config: "/config/log.yaml"
    media_store_path: /data/media_store

    registration_shared_secret: "${config.services.synapse.registrationSharedSecret}"
    macaroon_secret_key: "${config.services.synapse.macaroonSecretKey}"
    form_secret: "${config.services.synapse.formSecret}"

    # Closed by default: this is reachable on the tailnet, and an open
    # homeserver is an open relay for abuse. Create accounts with
    # `register_new_matrix_user` — see the README.
    enable_registration: false

    ${lib.optionalString (enabledBridges != [ ]) ''
    app_service_config_files:
    ${lib.concatMapStringsSep "\n" (b: "  - /data/${b}/registration.yaml") enabledBridges}
    ''}
    trusted_key_servers:
      - server_name: "matrix.org"
  '';

  # Docker's journal driver stores a container's stderr as errors and its
  # stdout as information. Python logs to stderr unless told otherwise, so
  # every INFO line Synapse wrote (an access log line per request) became an
  # error on this host: nine in ten of `matrix log system`'s records, and of
  # what log-reporter sends to the system room. Everything goes to stdout
  # now, and warnings and errors also to stderr, where they are errors. Those
  # appear twice in `docker logs`, once at each level: Python's logging has
  # no built-in way to keep them out of the first handler.
  logConfig = pkgs.writeText "log.yaml" ''
    version: 1
    formatters:
      precise:
        format: '%(asctime)s - %(name)s - %(lineno)d - %(levelname)s - %(request)s - %(message)s'
    handlers:
      console:
        class: logging.StreamHandler
        formatter: precise
        stream: ext://sys.stdout
      problems:
        class: logging.StreamHandler
        formatter: precise
        level: WARNING
        stream: ext://sys.stderr
    loggers:
      synapse.storage.SQL:
        level: INFO
    root:
      level: INFO
      handlers: [console, problems]
    disable_existing_loggers: false
  '';
in
{
  # The bridges are not loaded here: a host imports the ones it wants
  # (./whatsapp.nix, ./signal.nix, …), and each brings this file with it.
  imports = [ ../common.nix ];   # the shared AppData/server folder

  options.services.synapse = {
    address = lib.mkOption {
      type = lib.types.str;
      example = "100.64.0.1";
      description = ''
        This machine's Tailscale address: Synapse and the bridges reach each other there (inside a
        container, localhost is the container), and the base URL publicBaseUrl starts from. Set it
        in the host file (from the vault).
      '';
    };

    dnsName = lib.mkOption {
      type = lib.types.str;
      example = "mjolnir.tail1234.ts.net";
      description = ''
        This machine's MagicDNS name: a publicBaseUrl on it is mapped inside every container
        (dnsOptions). Set it in the host file.
      '';
    };

    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        The user Synapse's folders belong to, who may also use docker without sudo; the bridges
        that run here as services run as them: the machine's main user.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8008;
      description = ''
        Host port for Synapse's client and federation API.

        The wazuh module also defaults to 8008, so change one of them if you
        ever turn on both.
      '';
    };

    ipRangeWhitelist = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "100.64.0.0/10" ];
      example = [ "100.64.0.0/10" "192.168.0.0/16" ];
      description = ''
        Private address ranges Synapse may still connect to.

        Synapse blocks private ranges by default, and Tailscale addresses
        (100.64.0.0/10) are one of them. Without this, push notifications to
        a gateway on the tailnet are dropped, with a misleading error:
        `DNSLookupError: no results for hostname lookup` (DNS is fine).
        On by default because this server is only reached over the tailnet.
      '';
    };

    containerDns = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "8.8.8.8" "9.9.9.9" ];
      description = ''
        DNS servers for Synapse and its bridge containers.

        Docker copies the host's DNS setup when a container starts. At boot
        the containers start before Tailscale has set the host's DNS, so they
        kept a broken one: every name failed with "server misbehaving" and
        the Signal and WhatsApp bridges could not reach their servers for
        days, until restarted by hand. Fixed servers do not depend on boot
        order. The defaults are the tailnet's own upstream servers. Empty
        goes back to Docker's copy.
      '';
    };

    # A bot that logs in with a password (Postmoogle) is told Synapse's
    # publicBaseUrl at login and makes every later call there. That is this
    # machine's MagicDNS name, which only Tailscale's own resolver knows:
    # public DNS answers NXDOMAIN, and the boot-time copy was broken. Either
    # way the bot timed out, restarted every second, hit Synapse's login
    # limit and was given up on — no mail from 2026-10-01 to 10-02. So the
    # name is written into every container. Since Tailscale 1.104 its HTTPS
    # (`tailscaleServe`) answers only connections that come in on tailscale0,
    # and containers were refused at the Tailscale address: Postmoogle logged
    # in, failed its next call, and hit the login limit again (2026-11-23).
    # With tailscaleServe the name points at containerHttpsAddress instead,
    # where a proxy hands the connection on, still encrypted, to Tailscale's
    # HTTPS from this machine itself (which it does answer).
    dnsOptions = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = map (server: "--dns=${server}") config.services.synapse.containerDns
        ++ lib.optional (config.services.synapse.dnsName == publicHost)
          "--add-host=${publicHost}:${if config.services.synapse.tailscaleServe
            then config.services.synapse.containerHttpsAddress else config.services.synapse.address}";
      internal = true;
      readOnly = true;
      description = ''
        `containerDns` as docker run flags, for the bridge files.

        Also maps this machine's own public name (publicBaseUrl) inside every
        container: to containerHttpsAddress with tailscaleServe, else to its
        Tailscale address.
      '';
    };

    containerHttpsAddress = lib.mkOption {
      type = lib.types.str;
      default = "172.17.0.1";
      description = ''
        Address where containers reach Synapse's HTTPS (tailscaleServe) by its public name.

        A proxy listens here on 443 and passes each connection on, still
        encrypted, to Tailscale's HTTPS, which refuses connections that do
        not come in over the tailnet. Docker's own bridge (docker0) by
        default: every container reaches it, and the home LAN does not.
      '';
    };

    extraUsers = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule {
        options = {
          login = lib.mkOption {
            type = lib.types.str;
            example = "musicbot";
            description = "User name of the account, without the @ or :server part.";
          };
          password = lib.mkOption {
            type = lib.types.str;
            description = "Its password, from the vault.";
          };
        };
      });
      default = [ ];
      example = lib.literalExpression ''
        [ { login = "musicbot"; password = vault."matrix-music".password; } ]
      '';
      description = ''
        Extra accounts to create on first start, for bots on other machines.

        A bridge on this host makes its own account. A bot that logs in from
        another machine cannot, because making an account needs the Synapse
        container, which only this host can reach.
      '';
    };

    admin = {
      username = lib.mkOption {
        type = lib.types.str;
        description = ''
          User name of Synapse's admin account, without the @ or :server part.

          Made on first start. The bridges make it their admin and invite it
          to the rooms they make. Private: set it in the host file from the vault.
        '';
      };

      password = lib.mkOption {
        type = lib.types.str;
        description = "Password of Synapse's admin account. Private: set it in the host file from the vault.";
      };
    };

    database = {
      user = lib.mkOption {
        type = lib.types.str;
        description = "User Synapse logs in to its Postgres database as. Private: set it in the host file from the vault.";
      };

      password = lib.mkOption {
        type = lib.types.str;
        description = "Password of that database user. Private: set it in the host file from the vault.";
      };

      name = lib.mkOption {
        type = lib.types.str;
        description = "Name of Synapse's Postgres database. Private: set it in the host file from the vault.";
      };
    };

    registrationSharedSecret = lib.mkOption {
      type = lib.types.str;
      description = ''
        Shared secret that lets `register_new_matrix_user` make accounts.

        The admin account, `extraUsers` and the bots that log in with a
        password are made with it. Private: set it in the host file from the vault.
      '';
    };

    macaroonSecretKey = lib.mkOption {
      type = lib.types.str;
      description = "Key Synapse signs its tokens with (macaroon_secret_key). Private: set it in the host file from the vault.";
    };

    formSecret = lib.mkOption {
      type = lib.types.str;
      description = "Key Synapse signs the values of its web forms with (form_secret). Private: set it in the host file from the vault.";
    };

    serverName = lib.mkOption {
      type = lib.types.str;
      default = "";
      example = "example.com";
      description = ''
        Server name: the part after the colon in @user:example.com.

        It goes into every user ID at first start and CANNOT be changed later
        without wiping the database, so there is no default: turning Synapse
        on without it stops the build. Use a domain you own. It only has to
        resolve if you ever federate; clients connect through `publicBaseUrl`.
      '';
    };

    publicBaseUrl = lib.mkOption {
      type = lib.types.str;
      default = "http://${config.services.synapse.address}:${toString config.services.synapse.port}";
      defaultText = lib.literalExpression ''"http://''${address}:''${port}"'';
      description = ''
        The URL clients connect to (point Element here).

        Separate from `serverName`. Defaults to the Tailscale address, so a
        serverName that resolves nowhere still works. Also used in
        password-reset links and served at /.well-known/matrix/client.
      '';
    };

    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/synapse";
      description = ''
        Folder where Synapse keeps its data.

        Holds the signing key, the media store, the Postgres database under
        postgres/, and one subfolder per bridge.
      '';
    };

    image = lib.mkOption {
      type = lib.types.str;
      default = "matrixdotorg/synapse:v1.159.0";
      description = "Synapse container image, pinned. A new version upgrades the database on start.";
    };

    postgresImage = lib.mkOption {
      type = lib.types.str;
      default = "postgres:16-alpine";
      description = "Image for the Synapse database container.";
    };

    tailscaleServe = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Serve Synapse over HTTPS on the tailnet with `tailscale serve`.

        Needed by Matrix clients that run in a browser: an HTTPS page cannot
        call an http:// server. Desktop clients work over plain http.
        Tailscale gets a real certificate for this machine's MagicDNS name;
        nothing is public. The tailnet must have HTTPS certificates turned on
        in its admin console. Port 443 serves one app at its root, so two
        apps with this on need different paths or ports.
      '';
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Open `port` in the firewall.";
    };
  };

  config = {
    assertions = [
      {
        assertion = config.services.synapse.serverName != "";
        message = ''
          services.synapse.serverName must be set — it becomes the
          domain in every user ID (@you:<serverName>) and cannot be changed
          after the first start without discarding the database. Use a domain
          you own, e.g. "example.com"; it does not have to resolve to this
          host unless you federate.
        '';
      }
    ];

    virtualisation.docker.enable = true;
    users.users.${config.services.synapse.user}.extraGroups = [ "docker" ];

    systemd.tmpfiles.rules = [
      "d ${config.services.synapse.dataPath} 0777 ${config.services.synapse.user} users -"
      "d ${config.services.synapse.dataPath}/media_store 0777 ${config.services.synapse.user} users -"
      # See the nextcloud module: the container entrypoint owns PGDATA, and
      # pinning it here makes tmpfiles chown it back under a live Postgres.
      "d ${config.services.synapse.dataPath}/postgres - - - -"
    ];

    virtualisation.oci-containers = {
      backend = "docker";
      containers = {
        "matrix-server-synapse-postgres" = {
          image = config.services.synapse.postgresImage;
          environment = {
            POSTGRES_DB = config.services.synapse.database.name;
            POSTGRES_USER = config.services.synapse.database.user;
            POSTGRES_PASSWORD = config.services.synapse.database.password;
            # Synapse refuses to start on a database with the wrong collation
            # and rejects it as corrupt rather than degrading, so the cluster
            # has to be initialised C/C from the very first run.
            POSTGRES_INITDB_ARGS = "--encoding=UTF8 --lc-collate=C --lc-ctype=C";
          };
          volumes = [ "${config.services.synapse.dataPath}/postgres:/var/lib/postgresql/data" ];
          extraOptions = [ "--network=synapse-net" "--network-alias=postgres" ];
        };

        "matrix-server-synapse" = {
          image = config.services.synapse.image;
          ports = [ "${toString config.services.synapse.port}:8008" ];
          volumes = [
            "${config.services.synapse.dataPath}:/data"
            "${homeserverConfig}:/config/homeserver.yaml:ro"
            "${logConfig}:/config/log.yaml:ro"
          ];
          environment.SYNAPSE_CONFIG_PATH = "/config/homeserver.yaml";
          # Synapse fetches signing keys from matrix.org and link previews.
          extraOptions = [ "--network=synapse-net" "--network-alias=synapse" ]
            ++ config.services.synapse.dnsOptions;
          dependsOn = [ "matrix-server-synapse-postgres" ];
        };
      };
    };

    # The proxy's socket (matrix-server-synapse-https-proxy below). FreeBind: it may open before
    # Docker has made docker0.
    systemd.sockets."matrix-server-synapse-https-proxy" = lib.mkIf config.services.synapse.tailscaleServe {
      description = "Synapse's HTTPS for containers";
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "${config.services.synapse.containerHttpsAddress}:443" ];
      socketConfig.FreeBind = true;
    };

    systemd.services = lib.mkMerge [
      {
        "docker-network-synapse-net" = {
          description = "Create docker network for Synapse containers";
          after = [ "docker.service" ];
          requires = [ "docker.service" ];
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "-${pkgs.docker}/bin/docker network create synapse-net";
            ExecStop = "${pkgs.docker}/bin/docker network rm synapse-net";
          };
        };

        "matrix-server-synapse-tailscale-serve" = lib.mkIf config.services.synapse.tailscaleServe {
          description = "Serve Synapse over HTTPS on the tailnet";
          after = [ "tailscaled.service" "docker-matrix-server-synapse.service" ];
          wants = [ "tailscaled.service" ];
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          # Idempotent: re-running just re-asserts the same mapping. The
          # certificate is fetched lazily on the first HTTPS request, so the
          # very first load can take a few seconds.
          script = ''
            ${config.services.tailscale.package}/bin/tailscale serve --bg --https=443 \
              http://127.0.0.1:${toString config.services.synapse.port}
          '';
        };

        # The containers' way to that HTTPS (containerHttpsAddress, dnsOptions above): started by
        # its socket on the first connection; passes each one on unchanged, so Tailscale's own
        # certificate for the public name is what the container sees.
        "matrix-server-synapse-https-proxy" = lib.mkIf config.services.synapse.tailscaleServe {
          description = "Synapse's HTTPS for containers, passed on to Tailscale's";
          requires = [ "matrix-server-synapse-https-proxy.socket" ];
          after = [ "matrix-server-synapse-https-proxy.socket" ];
          serviceConfig = {
            ExecStart = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd ${config.services.synapse.address}:443";
            DynamicUser = true;
            PrivateTmp = true;
            NoNewPrivileges = true;
          };
        };

        # Accounts for bots that run elsewhere and so cannot register
        # themselves. Idempotent: "User ID already taken" is the normal case
        # on every boot after the first.
        "matrix-server-synapse-extra-users" = lib.mkIf (config.services.synapse.extraUsers != [ ]) {
          description = "Create Matrix accounts for bots hosted on other machines";
          wantedBy = [ "multi-user.target" ];
          after = [ "docker-matrix-server-synapse.service" ];
          requires = [ "docker-matrix-server-synapse.service" ];
          path = with pkgs; [ docker coreutils ];
          serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
          script = ''
            for _ in $(seq 1 60); do
              docker exec matrix-server-synapse \
                curl -sf http://localhost:8008/_matrix/client/versions >/dev/null 2>&1 && break
              sleep 5
            done
          '' + lib.concatMapStrings (user: ''
            docker exec matrix-server-synapse register_new_matrix_user \
              -c /config/homeserver.yaml \
              -u ${lib.escapeShellArg user.login} \
              -p ${lib.escapeShellArg user.password} \
              --no-admin http://localhost:8008 2>&1 | grep -v "User ID already taken" || true
          '') config.services.synapse.extraUsers;
        };

        # Synapse starts with no users and cannot declare one in its config,
        # so this makes the admin (`admin`, from the vault) on first start.
        "matrix-server-synapse-admin" = {
          description = "Create the Synapse admin account";
          after = [ "docker-matrix-server-synapse.service" ];
          requires = [ "docker-matrix-server-synapse.service" ];
          wantedBy = [ "multi-user.target" ];
          path = with pkgs; [ docker coreutils ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            # Synapse takes a while to finish migrations on first boot.
            for _ in $(seq 1 60); do
              if docker exec matrix-server-synapse \
                   curl -sf http://localhost:8008/_matrix/client/versions >/dev/null 2>&1; then
                break
              fi
              sleep 5
            done

            # Exits non-zero when the user already exists, which is the normal
            # case on every boot after the first.
            docker exec matrix-server-synapse register_new_matrix_user \
              -c /config/homeserver.yaml \
              -u ${lib.escapeShellArg config.services.synapse.admin.username} \
              -p ${lib.escapeShellArg config.services.synapse.admin.password} \
              -a http://localhost:8008 2>&1 | grep -v "User ID already taken" || true
          '';
        };

        # The one thing that genuinely cannot come from Nix: Synapse's signing
        # key identifies the server cryptographically and must be generated
        # once and then never change. Written into dataPath, not the store.
        "matrix-server-synapse-signing-key" = {
          description = "Generate Synapse's signing key on first run";
          wantedBy = [ "multi-user.target" ];
          before = [ "docker-matrix-server-synapse.service" ];
          requiredBy = [ "docker-matrix-server-synapse.service" ];
          after = [ "docker.service" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            key="${config.services.synapse.dataPath}/signing.key"
            if [ -s "$key" ]; then
              echo "Signing key already exists; leaving it alone."
              exit 0
            fi
            echo "Generating Synapse signing key..."
            ${pkgs.docker}/bin/docker run --rm \
              -v "${config.services.synapse.dataPath}:/data" \
              --entrypoint /usr/local/bin/python \
              ${config.services.synapse.image} \
              -m synapse.app.homeserver \
              --server-name "${config.services.synapse.serverName}" \
              --config-path /data/seed.yaml --generate-config --report-stats=no
            # --generate-config writes a whole config we do not want; keep only
            # the signing key it produced and discard the rest.
            if [ -f "${config.services.synapse.dataPath}/${config.services.synapse.serverName}.signing.key" ]; then
              mv "${config.services.synapse.dataPath}/${config.services.synapse.serverName}.signing.key" "$key"
            fi
            rm -f "${config.services.synapse.dataPath}/seed.yaml"
            chmod 0644 "$key"
          '';
        };
      }

      (lib.genAttrs
        [ "docker-matrix-server-synapse-postgres" "docker-matrix-server-synapse" ]
        (name: {
          after = [ "docker-network-synapse-net.service" ];
          requires = [ "docker-network-synapse-net.service" ];
        }))
    ];

    networking.firewall.allowedTCPPorts =
      lib.optionals config.services.synapse.openFirewall [ config.services.synapse.port ];
  };
}
