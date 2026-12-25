# mailserver — your own mail server, for addresses on your domains.
#
# It receives, keeps and sends their mail. Simple NixOS Mailserver (the
# nixos-mailserver flake input) does the work, with the programs most mail
# servers on the internet run:
#   Postfix    takes mail from other servers (port 25) and from your apps
#              (465, logged in), and delivers what you send
#   Dovecot    keeps every mailbox (/var/vmail) and gives it to the apps
#              over IMAP (993)
#   Rspamd     scores every message for spam, learns from what you move to
#              Junk, and signs what you send with DKIM
#   Roundcube  the webmail, at https://<hostName>
#
# How it works:
#   1. Domains, addresses, aliases and forwards are private, so a host reads
#      them from the vault: the item matrix-mail-server, its field settings (all of
#      them as JSON: { domains, hostName, accounts, aliases, forwards }). An
#      address has a password hash (`mkpasswd -s`), never the password: the
#      plain one is in the project's secrets folder, outside this repo
#      (~/Projects/MatrixProject/scripts/make-mail-account.sh writes both).
#   2. Each domain is reached at its own mail.<domain> (its MX, its apps), so
#      no domain's DNS names another. The machine itself is hostName (its
#      greeting and reverse DNS; mail.<first domain> unless given). One
#      certificate holds all those names: Let's Encrypt through nginx on port
#      80, once they point here. While the domains are placeholders (example.com,
#      .test and other names no authority signs) a self-signed one stands in,
#      and nothing asks Let's Encrypt.
#   3. postmaster@ and abuse@ every domain reach that domain's first address
#      (by name), unless the settings give them to someone.
#   4. The mail ports (25, 465, 587, 993) and the web ports (80, 443) are opened on
#      the public network card only (publicInterface), so tailscale's
#      tailnetOnly cannot close them and nothing else becomes public. Sieve
#      (4190, mail filters) stays local: the webmail uses it.
#   5. DKIM keys are made on first start in /var/dkim and never leave this
#      machine. `mail-dns` prints every DNS record each domain needs (MX, SPF,
#      DKIM, DMARC, the names the apps ask) and checks which are in place.
#   6. Names are looked up by kresd, a resolver of the mail server's own:
#      spam blocklists refuse to answer shared resolvers, and DANE (delivery
#      encrypted to a key published with DNSSEC) needs one that validates.
#      So systemd-resolved is off wherever this runs.
#   7. Thunderbird (desktop and Android) sets an address up by itself: it asks
#      autoconfig.<domain>, which this machine answers with the servers.
#   8. Password guessing on the mail ports and the webmail is shut out by
#      fail2ban, on a host that runs it.
#   9. A domain can also be handed to another program here instead of
#      mailboxes (relayDomains: SimpleLogin's aliases, modules/server/simplelogin):
#      Postfix takes its mail, Rspamd checks it and signs what is sent from
#      it with a DKIM key of its own, and `mail-dns` lists its records too.
#
# Use it:      import it in a host: imports = [ …/modules/server/mailserver ];
#              and give that host mailserver.stateVersion = 5; once, like
#              system.stateVersion (the release its mail was first set up with).
# Settings:    domains, hostName, accounts, aliases, forwards, in the host file (from the vault)
# DNS:         `mail-dns` on the server prints and checks the records.
{ config, pkgs, lib, inputs, ... }:

let
  cfg = config.services.mailserver;

  domainOf = address: lib.last (lib.splitString "@" address);

  # The first domain. "invalid" only while there is none, so the build stops
  # at the assertion below that says so, not somewhere deeper.
  mainDomain = if cfg.domains == [ ] then "invalid" else lib.head cfg.domains;

  # Names no certificate authority will ever sign (RFC 2606 and 6761): the
  # placeholders a fresh mail server starts with.
  reserved = [ "example.com" "example.net" "example.org" "example" "test" "invalid" "localhost" ];
  isPlaceholder = name: lib.any (r: name == r || lib.hasSuffix ".${r}" name) reserved;
  placeholders = builtins.filter isPlaceholder ([ cfg.hostName ] ++ cfg.domains);

  # Each domain's own name for the mail apps and other mail servers,
  # mail.<domain>, so a domain's DNS and its apps never name another one.
  # They all point at this machine, and its one certificate holds them all.
  mailNameOf = d: "mail.${d}";
  # A relay domain's MX (9 above): mail.<the mail domain it is under>, a name
  # already pointing here and in the certificate (alias.example.com →
  # mail.example.com); else the server's own name.
  relayMxOf = d:
    let parents = builtins.filter (p: lib.hasSuffix ".${p}" d) cfg.domains;
    in if parents != [ ] then mailNameOf (lib.head parents) else cfg.hostName;
  aliasNames = builtins.filter (n: n != cfg.hostName) (lib.unique (map mailNameOf cfg.domains));
  autoconfigNames = lib.optionals cfg.autoconfig (map (d: "autoconfig.${d}") cfg.domains);
  certificateNames = [ cfg.hostName ] ++ aliasNames ++ autoconfigNames;

  # The self-signed stand-in (acme = false). Made on the machine, never in
  # the store; made again when the names change.
  certificateDir = "/var/lib/mail-certificate";
  certificateFile = "${certificateDir}/cert.pem";
  keyFile = "${certificateDir}/key.pem";
  selfSigned = {
    sslCertificate = certificateFile;
    sslCertificateKey = keyFile;
  };

  # Every address that is already somebody's, so postmaster@ and abuse@ are
  # only added where nothing else has them.
  takenAddresses = lib.attrNames cfg.accounts
    ++ lib.concatMap (a: a.aliases) (lib.attrValues cfg.accounts)
    ++ lib.attrNames cfg.aliases
    ++ lib.attrNames cfg.forwards;
  firstAccountOf = domain:
    let onDomain = builtins.filter (a: domainOf a == domain) (lib.attrNames cfg.accounts);
    in if onDomain != [ ] then lib.head onDomain else lib.head (lib.attrNames cfg.accounts);
  roleAliases = lib.optionalAttrs (cfg.accounts != { }) (lib.listToAttrs (lib.concatMap
    (domain: map (role: lib.nameValuePair "${role}@${domain}" (firstAccountOf domain))
      (builtins.filter (role: !(lib.elem "${role}@${domain}" takenAddresses)) [ "postmaster" "abuse" ]))
    cfg.domains));

  # Mozilla's autoconfig, one answer per domain, as Thunderbird (and
  # Thunderbird for Android) ask https://autoconfig.<domain>/mail/config-v1.1.xml:
  # that domain's own mail.<domain>. %EMAILADDRESS% is filled in by the app:
  # the login is the full address.
  autoconfigXml = d: pkgs.writeText "config-v1.1-${d}.xml" ''
    <?xml version="1.0" encoding="UTF-8"?>
    <clientConfig version="1.1">
      <emailProvider id="${d}">
        <domain>${d}</domain>
        <displayName>${d} mail</displayName>
        <displayShortName>${d}</displayShortName>
        <incomingServer type="imap">
          <hostname>${mailNameOf d}</hostname>
          <port>993</port>
          <socketType>SSL</socketType>
          <authentication>password-cleartext</authentication>
          <username>%EMAILADDRESS%</username>
        </incomingServer>
        <outgoingServer type="smtp">
          <hostname>${mailNameOf d}</hostname>
          <port>465</port>
          <socketType>SSL</socketType>
          <authentication>password-cleartext</authentication>
          <username>%EMAILADDRESS%</username>
        </outgoingServer>
      </emailProvider>
    </clientConfig>
  '';

  publicPorts = [ 25 465 587 993 80 443 ];

  # The PHP the webmail runs on is told to skip the certificate check only
  # while the certificate is the self-signed stand-in.
  roundcubeTls = lib.optionalString (!cfg.acme) ''
    $config['imap_conn_options'] = ['ssl' => ['verify_peer' => false, 'verify_peer_name' => false]];
    $config['smtp_conn_options'] = ['ssl' => ['verify_peer' => false, 'verify_peer_name' => false]];
    $config['managesieve_conn_options'] = ['ssl' => ['verify_peer' => false, 'verify_peer_name' => false]];
  '';

  # `mail-dns`: the DNS records every mail domain here needs, and which of
  # them are in place (5 above). This module's values first, then the
  # script (./mail-dns-script.nix: its --help is there too). shellcheck
  # checks it at build time, and it runs with errexit, nounset and pipefail.
  mailDns = pkgs.writeShellApplication {
    name = "mail-dns";
    runtimeInputs = with pkgs; [ coreutils dnsutils iproute2 gnugrep gnused gawk ];
    text = ''
      MAIL_HOST="${cfg.hostName}"
      MAIL_DOMAINS="${lib.concatStringsSep " " cfg.domains}"
      DKIM_DIR="${config.mailserver.dkim.keyDirectory}"
      DKIM_SELECTOR="${config.mailserver.dkim.defaults.selector}"
      PUBLIC_INTERFACE="${if cfg.publicInterface == null then "" else cfg.publicInterface}"
      AUTOCONFIG=${if cfg.autoconfig then "1" else "0"}
      PLACEHOLDERS="${lib.concatStringsSep " " placeholders}"
      RELAY_DOMAINS="${lib.concatStringsSep " " (lib.mapAttrsToList
        (d: r: "${d},${r.mx},${if r.web then "1" else "0"}") cfg.relayDomains)}"
    '' + import ./mail-dns-script.nix { };
  };

  accountType = lib.types.submodule {
    options = {
      hashedPassword = lib.mkOption {
        type = lib.types.str;
        example = "$y$j9T$…";
        description = ''
          The password's hash, never the password: `mkpasswd -s` (yescrypt).

          It reaches the Nix store, which every program on the machine can
          read; a hash of a long random password is safe there. The plain
          password stays in the project's secrets folder.
        '';
      };

      aliases = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "info@example.com" "@example.org" ];
        description = ''
          More addresses delivered to this one, which it may also send as.

          "@example.org" is every address of that domain (a catch-all that
          can send too).
        '';
      };

      quota = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "10G";
        description = "How much mail this address may keep; null is no limit.";
      };

      sendOnly = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Only sends: mail to it is refused (a noreply@ address).";
      };
    };
  };
in
{
  imports = [ inputs.nixos-mailserver.nixosModules.default ];

  options.services.mailserver = {
    domains = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "example.com" "example.org" ];
      description = ''
        The domains this machine takes mail for.

        Their MX records must point at hostName (`mail-dns` prints them). The
        first is the main one: hostName is under it, and reports come from it.
      '';
    };

    hostName = lib.mkOption {
      type = lib.types.str;
      default = "mail.${mainDomain}";
      defaultText = lib.literalExpression ''"mail.<first domain>"'';
      example = "mail.example.com";
      description = ''
        The server's own name: how it greets other mail servers.

        One name for the machine, whatever the domain: the reverse DNS of its
        addresses (set in the Hetzner Console) must give it back, or big
        providers file the mail as spam, and it shows in the headers of
        every mail sent. Each domain's apps and MX use its own
        mail.<domain>; all of them, and this one, point here.
      '';
    };

    accounts = lib.mkOption {
      type = lib.types.attrsOf accountType;
      default = { };
      example = lib.literalExpression ''
        {
          "me@example.com" = {
            hashedPassword = "$y$j9T$…";
            aliases = [ "info@example.com" ];
          };
        }
      '';
      description = ''
        Every mailbox: its address (also the login) and password hash.
      '';
    };

    aliases = lib.mkOption {
      type = lib.types.attrsOf (lib.types.either lib.types.str (lib.types.listOf lib.types.str));
      default = { };
      example = { "team@example.com" = [ "me@example.com" "you@example.com" ]; };
      description = ''
        Addresses delivered to one or more of the accounts, which may send as
        them. postmaster@ and abuse@ each domain are added by themselves.
      '';
    };

    forwards = lib.mkOption {
      type = lib.types.attrsOf (lib.types.either lib.types.str (lib.types.listOf lib.types.str));
      default = { };
      example = { "old@example.com" = "someone@elsewhere.net"; };
      description = ''
        Addresses whose mail is passed on, to any address (here or
        elsewhere). Unlike an alias, nobody can send as them.
      '';
    };

    relayDomains = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule ({ name, ... }: {
        options = {
          transport = lib.mkOption {
            type = lib.types.str;
            example = "smtp:[127.0.0.1]:20381";
            description = ''
              Where Postfix hands the domain's mail (transport(5)): a program
              on this machine that takes it over SMTP.
            '';
          };

          web = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              The domain is a web page here too. `mail-dns` then lists its A
              record.
            '';
          };

          mx = lib.mkOption {
            type = lib.types.str;
            default = relayMxOf name;
            defaultText = lib.literalExpression ''"mail.<the mail domain it is under>", else hostName'';
            example = "mail.example.com";
            description = ''
              The name its MX record points at. Already pointing here and in
              the certificate.
            '';
          };
        };
      }));
      default = { };
      example = { "alias.example.com" = { transport = "smtp:[127.0.0.1]:20381"; web = true; }; };
      description = ''
        Domains whose mail another program here takes, not a mailbox.

        For SimpleLogin's aliases (modules/server/simplelogin, which sets
        it). Postfix accepts their mail and hands it on; Rspamd checks it
        first, and signs what is sent from them with DKIM (a key of their
        own in /var/dkim). `mail-dns` prints their records.
      '';
    };

    publicInterface = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "enp1s0";
      description = ''
        The network card that faces the internet.

        The mail and web ports are opened on it alone, which tailscale's
        tailnetOnly leaves open. null opens them on every card, which
        tailnetOnly would close again (the build stops if both are set).
      '';
    };

    acme = lib.mkOption {
      type = lib.types.bool;
      default = placeholders == [ ];
      defaultText = lib.literalExpression "true, unless a domain or hostName is a placeholder (example.com, .test, …)";
      description = ''
        Get the certificate from Let's Encrypt (HTTP-01 on port 80).

        Needs hostName (and autoconfig.<domain>, which get their own
        certificates) pointing here, and port 80 open in the Hetzner firewall.
        false: a self-signed certificate, made on the machine; the apps then
        warn about it once.
      '';
    };

    webmail = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Roundcube, the webmail, at https://<hostName>.

        Logs in with an address and its password, and keeps mail filters and
        away replies on the server (sieve), which the phone and desktop apps
        follow too.
      '';
    };

    autoconfig = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Answer the mail apps' setup question at autoconfig.<domain>.

        With it, Thunderbird (desktop and Android) needs only the address and
        password. Each domain needs an autoconfig CNAME record (`mail-dns`).
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = mailDns;
      readOnly = true;
      internal = true;
      description = "The built mail-dns command.";
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = cfg.domains != [ ];
          message = ''
            services.mailserver has no domain. Put at least one into
            the host file (services.mailserver.domains; osiris reads them from the vault).
          '';
        }
        {
          assertion = !((config.programs.tailscale.tailnetOnly or false) && cfg.publicInterface == null);
          message = ''
            services.mailserver.publicInterface is null on a tailnetOnly host:
            tailnetOnly closes the mail ports on every card again. Name the
            internet card (the host file sets it from the vault).
          '';
        }
      ]
      ++ lib.mapAttrsToList (address: _: {
        assertion = lib.elem (domainOf address) cfg.domains;
        message = "services.mailserver: the account ${address} is on a domain that is not in `domains`.";
      }) cfg.accounts
      ++ map (address: {
        assertion = lib.elem (domainOf address) cfg.domains;
        message = "services.mailserver: ${address} (an alias or forward) is on a domain that is not in `domains`.";
      }) (lib.attrNames cfg.aliases ++ lib.attrNames cfg.forwards
          ++ lib.concatMap (a: a.aliases) (lib.attrValues cfg.accounts))
      ++ map (d: {
        assertion = !(lib.elem d cfg.domains);
        message = "services.mailserver: ${d} is in both `domains` (mailboxes) and `relayDomains` (handed on): one or the other.";
      }) (lib.attrNames cfg.relayDomains);

      mailserver = {
        enable = true;
        fqdn = cfg.hostName;
        inherit (cfg) domains forwards;
        accounts = lib.mapAttrs (_: a: { inherit (a) hashedPassword aliases quota sendOnly; }) cfg.accounts;
        aliases = roleAliases // cfg.aliases;

        # The ports are opened below, on the public card only.
        openFirewall = false;

        # Sending on 587 too (STARTTLS), next to 465 (TLS from the first
        # byte): Postmoogle, the Matrix mail bridge on mjolnir, sends its
        # replies only that way, and so do some older apps.
        listeners.submission.enable = true;

        # Filters and away replies, kept on the server; the webmail edits
        # them over ManageSieve (4190, not opened to the internet).
        listeners.manageSieve.enable = true;

        # ClamAV would want more memory than a small server has (1.5 GB);
        # Rspamd catches spam without it.
        virusScanning = false;

        # A DKIM key for each relay domain too (9 above): Rspamd signs what
        # their program sends through Postfix from 127.0.0.1.
        dkim.domains = lib.mapAttrs (_: _: { }) cfg.relayDomains;
      };

      # The relay domains (9 above): accepted for, then handed to their
      # program instead of a mailbox (transport_maps wins over Dovecot).
      services.postfix.settings.main.relay_domains = lib.attrNames cfg.relayDomains;
      services.postfix.transport = lib.concatStringsSep "\n"
        (lib.mapAttrsToList (d: r: "${d} ${r.transport}") cfg.relayDomains);

      # Prefer IPv4 when sending: big providers check IPv6 senders harder
      # (reverse DNS on the very address), and IPv4 is the one set up first.
      # Mail still arrives over both, and IPv6 is used when a server has no
      # IPv4.
      services.postfix.settings.main.smtp_address_preference = lib.mkDefault "ipv4";

      # Since 26.11 the mail server no longer starts kresd for us.
      # Keep lookups local for spam checks and DNSSEC (see 6 above).
      services.kresd.enable = true;
      services.resolved.enable = lib.mkForce false;

      # This machine reaches its own servers by hostName (the webmail logs
      # in there), whatever public DNS says yet.
      networking.hosts = {
        "127.0.0.1" = [ cfg.hostName ];
        "::1" = [ cfg.hostName ];
      };

      networking.firewall = if cfg.publicInterface == null
        then { allowedTCPPorts = publicPorts; }
        else { interfaces.${cfg.publicInterface}.allowedTCPPorts = publicPorts; };

      services.nginx = {
        enable = true;
        recommendedTlsSettings = lib.mkDefault true;
        recommendedOptimisation = lib.mkDefault true;
        recommendedGzipSettings = lib.mkDefault true;
        virtualHosts = {
          # Asked by an address or a name not served here (scanners): no
          # answer, and on 443 no certificate either, so they learn nothing.
          "_" = {
            default = true;
            rejectSSL = true;
            locations."/".return = "444";
          };

          # The webmail (Roundcube adds its pages), at the server's name and
          # every domain's mail.<domain>, and the names Let's Encrypt checks
          # for the mail server's one certificate (the aliases go into it).
          ${cfg.hostName} = {
            enableACME = cfg.acme;
            forceSSL = true;
            serverAliases = aliasNames;
          }
          // lib.optionalAttrs (!cfg.acme) selfSigned
          // lib.optionalAttrs (!cfg.webmail) { locations."/".return = "404"; };
        }
        // lib.listToAttrs (lib.optionals cfg.autoconfig (map (d: lib.nameValuePair "autoconfig.${d}" ({
          # Its own certificate, so a domain whose autoconfig record is not
          # there yet cannot hold up the mail server's.
          enableACME = cfg.acme;
          # Answers on plain HTTP too: older apps ask that first.
          addSSL = true;
          locations."= /mail/config-v1.1.xml".alias = autoconfigXml d;
          locations."/".return = "404";
        } // lib.optionalAttrs (!cfg.acme) selfSigned)) cfg.domains));
      };

      services.roundcube = lib.mkIf cfg.webmail {
        enable = true;
        hostName = cfg.hostName;
        plugins = [ "managesieve" "archive" "zipdownload" ];
        dicts = with pkgs.aspellDicts; [ en tr ];
        # In MB; Postfix's limit is in bytes.
        maxAttachmentSize = config.mailserver.messageSizeLimit / 1024 / 1024;
        extraConfig = ''
          $config['imap_host'] = "ssl://${cfg.hostName}:993";
          $config['smtp_host'] = "ssl://${cfg.hostName}:465";
          $config['smtp_user'] = "%u";
          $config['smtp_pass'] = "%p";
          $config['managesieve_host'] = "ssl://${cfg.hostName}:${toString config.mailserver.listeners.manageSieve.port}";
          $config['product_name'] = "${mainDomain} mail";
          # Every login, good or failed, in the journal (-t roundcube).
          $config['log_logins'] = true;
          ${roundcubeTls}
        '';
      };

      # Password guessing: an address that fails 5 logins in 10 minutes is
      # shut out (for longer each time, when bantime-increment is on).
      # Logins through the webmail reach Dovecot from 127.0.0.1, which is
      # never banned; the webmail's own jail catches those by their real address.
      services.fail2ban.jails = lib.mkIf config.services.fail2ban.enable ({
        postfix-sasl.settings = {
          filter = "postfix[mode=auth]";
          port = "25,465,587";
          maxretry = 5;
        };
        # fail2ban's own dovecot filter misses Dovecot 2.4 twice: it reads
        # the unit's old name (dovecot2.service), and 2.4 says "Login
        # aborted: … (auth failed, …) (auth_failed):" where 2.3 said
        # "Disconnected (auth failed, …):". This one keeps its rules and
        # adds the new line. Its own name: a dovecot.conf of ours would
        # collide with fail2ban's in /etc/fail2ban/filter.d.
        dovecot-login = {
          filter = {
            INCLUDES.before = "dovecot.conf";
            Definition = {
              failregex = lib.concatStringsSep "\n            " [
                "%(known/failregex)s"
                ''^Login aborted: [^(]* \((?:auth failed, \d+ attempts(?: in \d+ secs)?|tried to use (?:disabled|disallowed) \S+ auth|proxy dest auth failed)\) \([^)]*\):(?: user=<<F-USER>[^>]*</F-USER>>,)?(?: method=\S+,)? rip=<HOST>(?:[^>]*(?:, session=<\S+>)?)\s*$''
              ];
              journalmatch = "_SYSTEMD_UNIT=dovecot.service";
            };
          };
          settings = {
            port = "993,4190";
            maxretry = 5;
          };
        };
      } // lib.optionalAttrs cfg.webmail {
        # fail2ban's roundcube-auth reads only "IMAP Error: Login failed"
        # from the journal; this Roundcube writes "Failed login for … from
        # <address> in session …" (log_logins). Both are caught here. The
        # address is the last "from" on the line, so a user name cannot
        # plant another one.
        roundcube-login = {
          filter = {
            INCLUDES.before = "common.conf";
            Definition = {
              _daemon = "roundcube";
              failregex = lib.concatStringsSep "\n            " [
                ''^%(__prefix_line)s(?:<\w+> )?Failed login for .* from <HOST> in session \S+(?: \(error: -?\d+\))?\s*$''
                ''^%(__prefix_line)s(?:<\w+> )?IMAP Error: Login failed for .* from <HOST>\. .*$''
              ];
              journalmatch = "SYSLOG_IDENTIFIER=roundcube";
            };
          };
          settings = {
            port = "80,443";
            maxretry = 5;
          };
        };
      });

      environment.systemPackages = [ cfg.package ];
    }

    (lib.mkIf cfg.acme {
      security.acme.acceptTerms = true;
      # nginx's certificate for hostName (enableACME above), shared with
      # Postfix and Dovecot, which are reloaded when it is renewed.
      mailserver.x509.useACMEHost = cfg.hostName;
    })

    (lib.mkIf (!cfg.acme) {
      mailserver.x509 = {
        certificateFile = certificateFile;
        privateKeyFile = keyFile;
      };

      systemd.services.mail-certificate = {
        description = "Self-signed certificate for the mail server (placeholder domains)";
        wantedBy = [ "multi-user.target" ];
        before = [ "postfix.service" "dovecot.service" "nginx.service" ];
        requiredBy = [ "postfix.service" "dovecot.service" "nginx.service" ];
        path = [ pkgs.openssl ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          StateDirectory = "mail-certificate";
          StateDirectoryMode = "0755";
          UMask = "0077";
        };
        # Made once, and again when the names change. The key is read by
        # root (Postfix and Dovecot load it before they drop root) and by
        # the nginx group: nginx tests its config as its own user first.
        # Set on every start, so an older key gets it too.
        script = ''
          names=${lib.escapeShellArg (lib.concatStringsSep "," certificateNames)}
          if ! { [ -s ${keyFile} ] && [ -s ${certificateFile} ] \
            && [ "$(cat ${certificateDir}/names 2>/dev/null)" = "$names" ]; }; then
            openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
              -subj ${lib.escapeShellArg "/CN=${cfg.hostName}"} \
              -addext ${lib.escapeShellArg "subjectAltName=${lib.concatMapStringsSep "," (n: "DNS:${n}") certificateNames}"} \
              -keyout ${keyFile}.new -out ${certificateFile}.new
            chmod 0644 ${certificateFile}.new
            mv ${keyFile}.new ${keyFile}
            mv ${certificateFile}.new ${certificateFile}
            printf '%s' "$names" > ${certificateDir}/names
          fi
          chgrp ${config.services.nginx.group} ${keyFile}
          chmod 0640 ${keyFile}
        '';
      };
    })
  ];
}
