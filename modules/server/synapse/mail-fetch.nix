# mail-fetch — pulls mail from IMAP accounts into Postmoogle.
#
# How it works:
#   1. Postmoogle only receives mail on a public port 25, which this host
#      lacks. So each account is pulled over IMAP instead: by default a
#      service stays connected and the mail server tells it the moment a
#      message arrives (IMAP IDLE); with `idle = false` a timer polls.
#   2. Each message is handed to Postmoogle on 127.0.0.1, which posts it in
#      that mailbox's room as if it came from the internet.
#   3. Progress is saved in a small SQLite file, so a stopped run loses nothing.
#   4. The program's --print-setup flag prints the `!pm` commands each room needs.
#   5. `archive`: every message is also saved as a real mail file (one
#      Maildir per mailbox and folder), before it goes to Postmoogle.
#   6. `cleanup`: each night, what the archive lacks is saved, then mail that
#      matches a junk rule (verification codes, sign-in alerts, …) is moved
#      to the mailbox's Trash once old enough — only mail that is both in
#      Matrix and in the archive. Trash empties itself after 30 days.
#
# Use it:      import it in a host: imports = [ …/modules/server/synapse/mail-fetch.nix ];
# Settings:    accounts (fetch.accounts), in the host file, their passwords from the vault;
#              junk rules (cleanup.rules) in the host file.
{ config, pkgs, lib, ... }:
let

  mailFetch = import ./mail-fetch-script.nix { inherit pkgs; };
  # 3.14: the first Python whose imaplib can wait in IMAP IDLE.
  python = pkgs.python314;

  cfg = config.services.synapse.bridges.postmoogle.fetch;
  statePath = "${config.services.synapse.dataPath}/mail-fetch";

  localpart = address: lib.head (lib.splitString "@" address);
  domainOf = address: lib.last (lib.splitString "@" address);

  # Every domain the bridged mailboxes live in. Postmoogle only accepts a
  # recipient whose domain it was told to serve, so these have to line up or
  # every delivery is refused at RCPT TO. `domains` defaults to exactly this
  # further down, so a host that just lists accounts gets it right for free.
  accountDomains = lib.unique (lib.mapAttrsToList (_: a: a.domain) cfg.accounts);
  missingDomains = lib.subtractLists
    config.services.synapse.bridges.postmoogle.domains
    accountDomains;

  # Note: the account passwords land in the Nix store here, like the other
  # secrets in homeserver.yaml.
  fetchConfig = pkgs.writeText "mail-fetch.json" (builtins.toJSON {
    statePath = "${statePath}/state.db";
    maxPerRun = cfg.maxPerRun;
    delayMs = cfg.delayMs;
    maxMessageBytes = cfg.maxMessageBytes;

    # Postmoogle's SMTP port on the host: this runs as a normal service on
    # the host, not inside synapse-net, so the container alias would not work.
    postmoogle = {
      host = "127.0.0.1";
      port = config.services.synapse.bridges.postmoogle.smtpPort;
      # Senders in these domains are handed over under another address, see
      # envelope_sender in the script.
      inherit (config.services.synapse.bridges.postmoogle) domains;
    };

    accounts = lib.mapAttrs (_: a: {
      inherit (a) address mailbox domain folders imap smtp;
    }) cfg.accounts;

    archive = cfg.archive;
    cleanup = if cfg.cleanup.enable then {
      inherit (cfg.cleanup) dryRun;
      rules = map (r: { inherit (r) name from subject keepDays accounts; })
        (builtins.filter (r: r.enable) cfg.cleanup.rules);
    } else null;
  });

  # Saving what the archive lacks and cleaning out junk: one nightly run.
  tidy = cfg.archive != null || cfg.cleanup.enable;

  ruleType = lib.types.submodule {
    options = {
      name = lib.mkOption {
        type = lib.types.str;
        description = "What the rule is for, as it shows in the log.";
      };
      from = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "mailer-daemon@";
        description = "Regular expression for the sender, any case. Null: any sender.";
      };
      subject = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "verification code|doğrulama kodu";
        description = "Regular expression for the subject, any case. Null: any subject.";
      };
      keepDays = lib.mkOption {
        type = lib.types.ints.unsigned;
        description = "Days a matching mail stays in the mailbox before it goes to Trash.";
      };
      accounts = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Account names it applies to (as in `accounts`). Empty: every account.";
      };
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "false keeps the rule written down but unused.";
      };
    };
  };

  credentialsType = { defaultPort, tlsOption, tlsDefault }: parent:
    lib.types.submodule {
      options = {
        host = lib.mkOption {
          type = lib.types.str;
          example = "imap.gmail.com";
          description = "Server to connect to.";
        };

        port = lib.mkOption {
          type = lib.types.port;
          default = defaultPort;
          description = "Port to connect to.";
        };

        ${tlsOption} = lib.mkOption {
          type = lib.types.bool;
          default = tlsDefault;
          description = ''
            Encrypt the connection.

            For `ssl` (IMAP) it is encrypted from the first byte; for
            `starttls` (SMTP) it is upgraded after connecting.
          '';
        };

        username = lib.mkOption {
          type = lib.types.str;
          default = parent.address;
          defaultText = lib.literalExpression "the account's address";
          description = ''
            Login name.

            Defaults to the email address, which suits most providers.
          '';
        };

        password = lib.mkOption {
          type = lib.types.str;
          description = ''
            Password for this server.

            With two-factor login this is an app password: Gmail, for one,
            refuses the normal password over IMAP.
          '';
        };
      };
    };

  accountType = lib.types.submodule ({ config, ... }: {
    options = {
      address = lib.mkOption {
        type = lib.types.str;
        example = "you@example.com";
        description = "The account's full email address.";
      };

      mailbox = lib.mkOption {
        type = lib.types.str;
        default = localpart config.address;
        defaultText = lib.literalExpression "the local part of `address`";
        description = ''
          Postmoogle mailbox that gets this account's mail.

          The name given to `!pm mailbox` in its room. Defaults to the part of
          the address before the @, so the room owns the same address.
        '';
      };

      domain = lib.mkOption {
        type = lib.types.str;
        default = domainOf config.address;
        defaultText = lib.literalExpression "the domain part of `address`";
        description = ''
          Domain part of the Postmoogle address.

          Must be in `bridges.postmoogle.domains`, which by default lists
          exactly these.
        '';
      };

      folders = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "INBOX" ];
        example = [ "INBOX" "[Gmail]/All Mail" ];
        description = ''
          IMAP folders to pull from this account.

          INBOX only by default. On Gmail this skips, on purpose, mail that a
          filter has already moved under a label.
        '';
      };

      imap = lib.mkOption {
        type = credentialsType { defaultPort = 993; tlsOption = "ssl"; tlsDefault = true; } config;
        description = "Where to pull this account's mail from.";
      };

      smtp = lib.mkOption {
        type = lib.types.nullOr
          (credentialsType { defaultPort = 587; tlsOption = "starttls"; tlsDefault = true; } config);
        default = null;
        description = ''
          Outgoing mail server for replies from this account's room.

          Only used by `--print-setup`, which turns it into the `!pm relay`
          line to paste into the room. The fetcher itself never sends mail.
        '';
      };
    };
  });
in
{
  imports = [ ./postmoogle.nix ];   # what it plugs into

  options.services.synapse.bridges.postmoogle.fetch = {
    accounts = lib.mkOption {
      type = lib.types.attrsOf accountType;
      default = { };
      example = lib.literalExpression ''
        {
          disroot = {
            address = "you@disroot.org";
            imap = { host = "disroot.org"; password = vault."<item>".password; };
            smtp = { host = "disroot.org"; password = vault."<item>".password; };
          };
        }
      '';
      description = ''
        Mail accounts this host pulls, each under a short name.

        The name is used in the state database and in logs. Set in the host
        file, each password from the vault. Give each account to one
        host only, or every message arrives twice.
      '';
    };

    idle = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Wait for new mail instead of polling for it.

        Each folder keeps a connection open in IMAP IDLE, so the mail server
        tells the moment a message arrives and it shows in Matrix within a
        second or two. It logs in once per folder, not on every poll, which
        also keeps Gmail from locking the account. A lost connection is
        opened again by itself. false polls with a timer (`interval`,
        `refresh`) instead.
      '';
    };

    interval = lib.mkOption {
      type = lib.types.str;
      default = "5min";
      description = ''
        How often to poll, as a systemd time span.

        Only with `idle = false`. Counted from the start of each poll. Not
        used when `refresh` is set.
      '';
    };

    refresh = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "1s";
      description = ''
        Pause after each poll ends, as a systemd time span.

        Only with `idle = false`. Null keeps `interval`; when set, it
        replaces `interval`. Counted from
        the end of a poll, so slow polls never pile up. "1s" makes new mail
        show up almost at once. Each run logs in to every account again, and
        Gmail may lock an account that logs in too often; that shows up as
        login failures.
      '';
    };

    maxPerRun = lib.mkOption {
      type = lib.types.ints.positive;
      default = 200;
      description = ''
        Messages delivered per account per run.

        Keeps the first run, which walks years of old mail, from flooding
        Synapse: the backlog drains one batch per run. Progress is saved per
        message, so a stopped run loses nothing.
      '';
    };

    delayMs = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 250;
      description = ''
        Pause between messages, in milliseconds.

        Keeps Synapse responsive during a big backfill. 0 means no pause.
      '';
    };

    archive = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/home/alice/Documents/Mail";
      description = ''
        Folder that keeps every fetched message as a real mail file.

        One Maildir per mailbox and folder (<this>/<address>/<folder>/cur/),
        one file per message, the original exactly as the server had it:
        any mail program opens it. A new message is saved before it goes to
        Postmoogle; the nightly run saves the older ones. Null: no archive.
      '';
    };

    cleanup = {
      enable = lib.mkEnableOption "moving junk mail to Trash each night (needs `archive`)";

      rules = lib.mkOption {
        type = lib.types.listOf ruleType;
        default = [ ];
        description = ''
          What counts as junk, first match wins.

          A mail matching a rule goes to Trash once it is older than the
          rule's keepDays, and only once it is in Matrix and in the archive.
        '';
      };

      onCalendar = lib.mkOption {
        type = lib.types.str;
        default = "*-*-* 03:30:00";
        description = ''
          When the nightly run starts, as a systemd calendar time.

          It first saves what the archive lacks, then cleans. Missed runs
          (machine off) happen once when it is back on.
        '';
      };

      dryRun = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Only log what would be moved; move nothing.

          The archive is still filled. To try rules by hand:
          journalctl -u matrix-server-synapse-mail-tidy.
        '';
      };
    };

    maxMessageBytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 26214400; # 25 MiB
      description = ''
        Skip messages larger than this many bytes.

        Synapse would reject the attachment anyway, and the message would be
        retried on every run forever. Skipped messages are noted, with a
        reason, in the state database.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = cfg.accounts != { };
        message = ''
          postmoogle.fetch is enabled on ${config.networking.hostName} but
          `fetch.accounts` is empty, so there is nothing to pull. Point it at
          the accounts this host should bridge, for example:

            fetch.accounts.disroot = { address = "…"; imap = { host = "…"; password = "…"; }; };
        '';
      }
      {
        assertion = !cfg.cleanup.enable || cfg.archive != null;
        message = ''
          postmoogle.fetch.cleanup needs `fetch.archive`: mail is only ever
          moved out of a mailbox once it is saved there.
        '';
      }
      {
        assertion = builtins.all (r: r.from != null || r.subject != null) cfg.cleanup.rules;
        message = ''
          A mail-cleanup rule has neither `from` nor `subject`, so it would
          match every mail. Give each rule at least one of them.
        '';
      }
      {
        assertion = missingDomains == [ ];
        message = ''
          postmoogle.fetch has accounts in ${lib.concatStringsSep ", " missingDomains}
          but bridges.postmoogle.domains does not list ${
            if lib.length missingDomains == 1 then "that domain" else "those domains"
          }. Postmoogle refuses any recipient outside the domains it serves,
          so every message for those accounts would be rejected at RCPT TO
          and nothing would ever reach Matrix.

          `domains` defaults to the domains of the configured accounts, so the
          simplest fix is to stop setting it by hand. Otherwise set:

            bridges.postmoogle.domains = [ ${
              lib.concatMapStringsSep " " (d: ''"${d}"'') accountDomains
            } ];
        '';
      }
    ];

    # Derived rather than repeated in the host file: these two always have to
    # agree, and a host that lists its accounts has already said everything
    # needed to work them out. mkDefault so a host can still override.
    services.synapse.bridges.postmoogle.domains = lib.mkDefault accountDomains;

    systemd.tmpfiles.rules = [
      "d ${statePath} 0750 ${config.services.synapse.user} users -"
    ] ++ lib.optional (cfg.archive != null)
      "d ${cfg.archive} 0755 ${config.services.synapse.user} users -";

    systemd.services."matrix-server-synapse-mail-fetch" = {
      description = "Pull IMAP mail into Postmoogle";
      # With idle it runs all the time; without, the timer below starts it.
      wantedBy = lib.mkIf cfg.idle [ "multi-user.target" ];
      # Only ordering, not a requirement: Postmoogle being down is a reason
      # for this run to fail and be retried on the next tick, not a reason for
      # the timer to stop firing.
      after = [ "docker-matrix-server-synapse-postmoogle.service" "network-online.target" ];
      wants = [ "network-online.target" ];

      serviceConfig = (if cfg.idle then {
        Type = "simple";
        ExecStart = "${python}/bin/python3 ${mailFetch} --config ${fetchConfig} --watch";
        # It reconnects by itself; this only covers the program dying.
        Restart = "always";
        RestartSec = "10s";
      } else {
        Type = "oneshot";
        # A stuck IMAP connection must not hold the unit forever, or the timer
        # never fires again. (RuntimeMaxSec is ignored for Type=oneshot.)
        TimeoutStartSec = "30min";
        ExecStart = "${python}/bin/python3 ${mailFetch} --config ${fetchConfig}";
      }) // {
        # Runs as the host user so the state database is owned by a human who
        # can read it without sudo. Nothing here needs root: it makes two
        # outbound connections and writes one SQLite file.
        User = config.services.synapse.user;
        Group = "users";
      };
    };

    # The nightly run: save what the archive lacks (all of it, the first
    # time), then move junk to Trash. A first run over years of mail can take
    # a while; later ones only fetch headers.
    systemd.services."matrix-server-synapse-mail-tidy" = lib.mkIf tidy {
      description = "Save mail into the archive and move junk to Trash";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${python}/bin/python3 ${mailFetch} --config ${fetchConfig} --tidy";
        TimeoutStartSec = "12h";
        User = config.services.synapse.user;
        Group = "users";
        # Second to the mail fetcher, which delivers new mail meanwhile.
        Nice = 10;
        IOSchedulingClass = "idle";
        # A night without the internet (no name resolution from 01:00 to
        # 05:00 on 2026-12-02) left it failed until the next night: it tries
        # again every half hour, six times at most (startLimit below).
        Restart = "on-failure";
        RestartSec = "30min";
      };
      startLimitIntervalSec = 4 * 3600;
      startLimitBurst = 6;
    };

    systemd.timers."matrix-server-synapse-mail-tidy" = lib.mkIf tidy {
      description = "Nightly mail archive and junk cleanup";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.cleanup.onCalendar;
        Persistent = true;
      };
    };

    systemd.timers."matrix-server-synapse-mail-fetch" = lib.mkIf (!cfg.idle) {
      description = "Poll the bridged IMAP mailboxes";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        # Let the containers settle after a reboot before the first poll.
        OnBootSec = "3min";
        # Without this a machine that was off through several intervals fires
        # every missed run at once the moment it boots.
        Persistent = false;
        Unit = "matrix-server-synapse-mail-fetch.service";
      } // (if cfg.refresh != null then {
        # Measured from the unit going inactive, so this is the pause between
        # one poll ending and the next beginning rather than the period of
        # the polls themselves.
        OnUnitInactiveSec = cfg.refresh;
        # Needed for a short refresh: systemd's default accuracy is a minute,
        # so a "1s" timer would otherwise fire up to a minute late.
        AccuracySec = "1s";
      } else {
        OnUnitActiveSec = cfg.interval;
      });
    };
  };
}
