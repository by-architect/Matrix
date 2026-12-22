# simplelogin — email aliases: a new address for every site, all reaching your mailbox.
#
# SimpleLogin (simplelogin.io, open source) makes an alias like
# shop@<domain> in two clicks, on its web page, in its browser extension or
# its phone app. Mail to the alias reaches your mailbox; a reply from your
# mailbox goes out from the alias; an alias that starts getting spam is
# turned off. The sites never learn your real address.
#
# How it works:
#   1. It needs the mail server (modules/server/mailserver) on the same
#      machine. Postfix takes the alias domain's mail (relayDomains), Rspamd
#      checks it, and Postfix hands it to SimpleLogin's email handler
#      (127.0.0.1:20381). What SimpleLogin sends (the forwards, your replies)
#      goes back through Postfix on 127.0.0.1:25, and Rspamd signs it with
#      the alias domain's own DKIM key.
#   2. SimpleLogin's own image (Docker Hub, pinned by digest below) runs in
#      podman as three containers on the machine's network: the web page
#      (127.0.0.1:7777, nginx in front at https://<domain>), the email
#      handler, and the job runner (scheduled work). Its database is NixOS's
#      PostgreSQL, reached through its socket: root in the containers logs in
#      as the simplelogin user, with no password to keep.
#   3. Nobody can sign up. The accounts (`users`, from the vault) are
#      made on the machine by
#        ~/Projects/MatrixProject/scripts/setup-server-simplelogin-users.sh
#      which publish-server-release.sh runs after every update. They need no
#      activation mail and have no limits (premium). `simplelogin-account`
#      here is what that script runs.
#   4. Its secret key (FLASK_SECRET: it signs the logins' cookies) is made
#      on the machine at first start, in /var/lib/simplelogin/secret.env,
#      never in the store or the repo.
#   5. Every start first brings the database up to the image's version
#      (alembic) and adds the alias domain to it: a new image (a newer digest
#      below) needs nothing more.
#   6. A wrong password at login is held back by SimpleLogin itself: 10 a
#      minute from one address at most.
#
# Use it:      import it in a host: imports = [ …/modules/server/simplelogin ];
#              one that imports modules/server/mailserver too.
# Settings:    in the host file, from the vault: domain, the alias
#              domain, which is also the web page's name, under one of the
#              mail domains (like "alias.example.com"; its MX is then
#              mail.example.com); users: the accounts, each an
#              address (its mailbox, also its login) with its password.
# DNS:         `mail-dns` lists the alias domain's records (A, MX, SPF, DKIM,
#              DMARC) and checks them.
{ config, pkgs, lib, ... }:
let
  cfg = config.services.simplelogin;
  # Only the addresses: the passwords never reach a build.
  users = builtins.filter (n: !(lib.hasPrefix "_" n)) (lib.attrNames cfg.users);

  # A bare name like alias.example.com. Anything else leaves the containers
  # and nginx out, so the build stops at the assertion below instead of at a
  # unit or a file named after it.
  domainOk = cfg.domain != null && builtins.match "([a-z0-9-]+\\.)+[a-z]{2,}" cfg.domain != null;
  domain = if domainOk then cfg.domain else "invalid";

  stateDir = "/var/lib/simplelogin";
  secretFile = "${stateDir}/secret.env";
  webPort = 7777;
  emailPort = 20381;   # fixed in the image (email_handler.py)

  # Its settings, as the image reads them (app/config.py): a flag is on when
  # it is set at all. An env file, so the setup run below gets them too;
  # podman takes each line as it is, quotes included.
  settings = {
    URL = "https://${domain}";
    EMAIL_DOMAIN = domain;
    # Custom domains, if ever added on the web page, are told to point here.
    EMAIL_SERVERS_WITH_PRIORITY = ''[(10, "${config.services.mailserver.relayDomains.${domain}.mx or "invalid"}.")]'';
    SUPPORT_EMAIL = cfg.adminEmail;
    SUPPORT_NAME = "SimpleLogin";
    ADMIN_EMAIL = cfg.adminEmail;
    DB_URI = "postgresql://simplelogin@/simplelogin?host=/run/postgresql";
    POSTFIX_SERVER = "127.0.0.1";
    # The mail server's own resolver (kresd), not Cloudflare's.
    NAMESERVERS = "127.0.0.1";
    # Rspamd signs (1 above): no key of SimpleLogin's own.
    RSPAMD_SIGN_DKIM = "1";
    # Aliases as typed (shop@…), not shop.<random word>@….
    DISABLE_ALIAS_SUFFIX = "1";
    DISABLE_REGISTRATION = "1";
    DISABLE_ONBOARDING = "1";
    LOCAL_FILE_UPLOAD = "1";
    GNUPGHOME = "/sl/pgp";
  };
  envFile = pkgs.writeText "simplelogin.env"
    (lib.concatStrings (lib.mapAttrsToList (k: v: "${k}=${v}\n") settings));

  volumes = [
    "${stateDir}/pgp:/sl/pgp"                  # the mailboxes' PGP keys, when one is given
    "${stateDir}/upload:/code/static/upload"   # mails it could not deliver, kept to show
    "/run/postgresql:/run/postgresql"
  ];
  common = {
    image = cfg.image;
    environmentFiles = [ envFile secretFile ];
    inherit volumes;
    networks = [ "host" ];
  };

  podman = "${config.virtualisation.podman.package}/bin/podman";

  # Makes an account, or tells how one stands; never changes a password.
  # The address is the first argument, the password the first line of stdin.
  # Answers: made, same (its password is that one), other (it has another).
  accountPy = pkgs.writeText "simplelogin-account.py" ''
    import sys
    from app.db import Session
    from app.models import User

    email = sys.argv[1].strip().lower()
    password = sys.stdin.readline().rstrip("\n")
    if len(password) < 8:
        sys.exit("simplelogin-account: the password is too short (8 characters at least)")
    user = User.get_by(email=email)
    if user is None:
        User.create(email=email, name=email.split("@")[0], password=password,
                    activated=True, lifetime=True)
        answer = "made"
    else:
        user.activated = True
        user.lifetime = True
        answer = "same" if user.check_password(password) else "other"
    Session.commit()
    print(answer)
  '';
  accountCommand = pkgs.writeShellApplication {
    name = "simplelogin-account";
    text = ''
      if [ "$#" -ne 1 ] || [ "$1" = -h ] || [ "$1" = --help ]; then
        echo "simplelogin-account <address>   the password on stdin: makes that SimpleLogin account (premium, no"
        echo "                                activation mail), or says whether an existing one has that password."
        echo "Answers: made, same, other. Never changes a password (that is done on the web page)."
        exit 2
      fi
      # Right after an update the web container may still be starting.
      for _ in $(seq 1 60); do
        if [ "$(${podman} container inspect -f '{{.State.Running}}' simplelogin-web 2>/dev/null)" = true ]; then break; fi
        sleep 2
      done
      ${podman} exec -i simplelogin-web python -c "$(cat ${accountPy})" "$1"
    '';
  };

  containerUnits = map (n: "podman-${n}") [ "simplelogin-web" "simplelogin-email" "simplelogin-jobs" ];
in
{
  options.services.simplelogin = {
    domain = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "alias.example.com";
      description = ''
        The alias domain, also the web page's name.

        Under one of the mail server's domains, whose mail.<domain> its MX
        record then names. Its own DNS records: `mail-dns`. Private: set it
        in the host file from the vault.
      '';
    };

    users = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = lib.literalExpression ''{ "me@example.com" = { password = "…"; }; }'';
      description = ''
        The accounts, by address (its mailbox, also its login), each with its password.

        Only the addresses are read here (a name starting with _ is not
        one): the passwords never reach a build. Private: set it in the host
        file from the vault.
      '';
    };

    adminEmail = lib.mkOption {
      type = lib.types.str;
      default = if users != [ ] then lib.head users else "postmaster@${domain}";
      defaultText = lib.literalExpression "the first address in `users`";
      example = "me@example.com";
      description = ''
        Where SimpleLogin's own warnings go. Also shown as its support address.
      '';
    };

    image = lib.mkOption {
      type = lib.types.str;
      # v4.83.4 (2026-11-04). A newer one: the digest of a tag at
      # https://hub.docker.com/r/simplelogin/app-ci/tags
      default = "docker.io/simplelogin/app-ci@sha256:bdd5f39268acd60457d357c1541846a9651a3d7ee36a547ce8332356820eec25";
      description = ''
        SimpleLogin's image, pinned by digest.

        The database follows it by itself at the next start (5 above).
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = domainOk;
        message = ''
          simplelogin needs its alias domain: a bare name like "alias.example.com",
          under one of the mail domains, as services.simplelogin.domain, set
          in the host file from the vault.
        '';
      }
      {
        assertion = config.mailserver.enable or false;
        message = "simplelogin needs the mail server on the same host: import modules/server/mailserver too.";
      }
    ];

    # 1 above: Postfix hands the alias domain's mail to the email handler.
    services.mailserver.relayDomains.${domain} = {
      transport = "smtp:[127.0.0.1]:${toString emailPort}";
      web = true;
    };

    services.postgresql = {
      enable = true;
      ensureDatabases = [ "simplelogin" ];
      ensureUsers = [ { name = "simplelogin"; ensureDBOwnership = true; } ];
      # 2 above: root in the containers (no user namespace, so root here
      # too) is the simplelogin user, through the socket only.
      identMap = ''
        simplelogin root simplelogin
      '';
      authentication = ''
        local simplelogin simplelogin peer map=simplelogin
      '';
    };

    virtualisation.podman.enable = true;
    virtualisation.oci-containers = {
      backend = "podman";
      containers = {
        # One worker with 4 threads: one process's memory, enough for a
        # few people. Only on 127.0.0.1 (nginx is in front).
        simplelogin-web = common // {
          cmd = [ "gunicorn" "wsgi:app" "-b" "127.0.0.1:${toString webPort}" "-w" "1" "--threads" "4" "--timeout" "30" ];
        };
        # On every address of the machine (the image fixes it), shut to the
        # internet by the firewall; Postfix reaches it on 127.0.0.1.
        simplelogin-email = common // {
          cmd = [ "python" "email_handler.py" ];
        };
        simplelogin-jobs = common // {
          cmd = [ "python" "job_runner.py" ];
        };
      };
    };

    systemd.services = lib.genAttrs containerUnits (_: {
      requires = [ "simplelogin-setup.service" ];
      after = [ "simplelogin-setup.service" ];
    }) // {
      # 4 and 5 above, before the containers.
      simplelogin-setup = {
        description = "SimpleLogin: its secret key, its folders, and its database at the image's version";
        requires = [ "postgresql.service" "postgresql-setup.service" ];
        after = [ "postgresql.service" "postgresql-setup.service" "network-online.target" ];
        wants = [ "network-online.target" ];   # the first start pulls the image
        path = [ pkgs.openssl config.virtualisation.podman.package ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          StateDirectory = "simplelogin";
          StateDirectoryMode = "0700";
          UMask = "0077";
          TimeoutStartSec = "20min";   # the first pull is about 400 MB
        };
        script = ''
          mkdir -p ${stateDir}/pgp ${stateDir}/upload
          if [ ! -s ${secretFile} ]; then
            printf 'FLASK_SECRET=%s\n' "$(openssl rand -hex 32)" > ${secretFile}.new
            mv ${secretFile}.new ${secretFile}
          fi
          podman run --rm --replace --name simplelogin-setup --network=host \
            --env-file ${envFile} --env-file ${secretFile} \
            ${lib.concatMapStringsSep " " (v: "-v ${v}") volumes} \
            ${cfg.image} sh -c 'alembic upgrade head && python init_app.py'
        '';
      };

      # The web page's state under a matrix-server-* name, like every other
      # app here.
      matrix-server-simplelogin = {
        description = "Matrix alias for podman-simplelogin-web";
        bindsTo = [ "podman-simplelogin-web.service" ];
        after = [ "podman-simplelogin-web.service" ];
        wantedBy = [ "podman-simplelogin-web.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${pkgs.coreutils}/bin/true";
        };
      };
    };

    services.nginx = {
      recommendedProxySettings = true;   # the client's address (SimpleLogin's limits read it)
      virtualHosts.${domain} = {
        enableACME = true;
        forceSSL = true;
        locations."/".proxyPass = "http://127.0.0.1:${toString webPort}";
        extraConfig = ''
          client_max_body_size 10M;
          add_header Strict-Transport-Security "max-age=31536000" always;
        '';
      };
    };
    security.acme.acceptTerms = true;

    environment.systemPackages = [ accountCommand ];
  };
}
