# vaultwarden — a password server for the Bitwarden apps, over HTTPS, in one of two ways:
#
#   on the tailnet (tailscaleServe; mjolnir): https://<machine>.<tailnet>.ts.net/vault,
#     for your own devices only, with Tailscale's certificate;
#   on a domain of its own (a machine on the open internet, like osiris):
#     https://<domain>, with nginx and a Let's Encrypt certificate.
#
# How it works:
#   1. NixOS's own Vaultwarden service keeps the vault in /var/lib/vaultwarden
#      (SQLite) and listens on 127.0.0.1:8222 only.
#   2. On the tailnet, `tailscale serve` passes https://<machine>.<tailnet>.ts.net/vault
#      on to it, through a small nginx on 127.0.0.1 that sends /vault on to
#      /vault/ (the web page needs the slash). It shares port 443 with what
#      else is served there (Synapse on mjolnir): each keeps its own path, and
#      only the tailnet's devices get in. No domain, DNS record or open port
#      is needed.
#      On a domain, nginx serves it at https://<domain>, with a Let's Encrypt
#      certificate it renews by itself. Port 80 is open for Let's Encrypt's
#      check and sends everything else on to https. Asked for any other name
#      (the bare address), nginx answers nothing.
#   3. No one can sign up. An account starts as an invitation on the admin
#      page; then that address creates its account. There is no mail, so an
#      invitation sends nothing. The accounts in the vault (login-server-vaultwarden-users)
#      are made that way by ~/Projects/MatrixProject/scripts/setup-server-vaultwarden-users.sh.
#   4. The admin page: on the tailnet, at <url>/admin, for your own devices,
#      behind the admin token. On a domain it is not on the internet: nginx
#      refuses /admin, and it is reached through SSH:
#        ~/Projects/MatrixProject/scripts/run-server-vaultwarden-admin.sh
#      which is ssh -N -L 8222:127.0.0.1:8222 root@<server>, then
#      http://localhost:8222/admin. The token is in the vault as an Argon2
#      hash only, so /nix/store, which every program can read, never holds
#      the token itself; that is in the project's secrets/ folder. With no
#      token in the vault the admin page is off.
#   5. On a domain, a wrong password, admin token or two-factor code is logged
#      with the address it came from, and fail2ban shuts out an address that
#      sends 5 of them in an hour, for an hour. On the tailnet every request
#      reaches Vaultwarden from tailscale serve and that nginx (127.0.0.1),
#      from your own devices; Vaultwarden's own limits on tries still hold.
#   6. Every night at 23:00 the vault is copied into /var/backup/vaultwarden.
#      The same disk: it helps after a bad update, not after a lost disk.
#      For a lost disk: every 15 minutes, when something changed, the vault
#      is copied into a bitwarden.com account (bitwarden-sync.nix), once
#      ~/Projects/MatrixProject/scripts/setup-server-vaultwarden-bitwarden.sh
#      has given this machine both accounts' logins.
#   7. importFrom moves another server's vault in, once: at Vaultwarden's
#      first start on a machine with no vault yet, the folder's files
#      (db.sqlite3, rsa_key.pem, attachments/, sends/) become the vault, and
#      the folder is renamed <folder>.imported-<time>, never read again. That
#      is how the vault came from osiris to mjolnir. Until the folder is
#      there, Vaultwarden does not start, rather than begin an empty vault
#      that would keep the import out.
#
# Change Vaultwarden's settings here (services.vaultwarden.config, its
# environment variables), not on the admin page: what that page saves goes
# into /var/lib/vaultwarden/config.json and wins over this file.
#
# Use it:      import it in a host: imports = [ …/modules/server/vaultwarden ];
#              on the tailnet: services.vaultwarden.tailscaleServe = true; and
#              dnsName, this machine's MagicDNS name, in the host file
# Settings:    in the host file, from the vault: adminToken (the token's Argon2
#              hash), and on a domain publicDomain
#              (like "vault.example.com", its DNS pointing at the machine):
#              ~/Projects/MatrixProject/scripts/setup-server-vaultwarden.sh
#              writes both. On a domain, the firewall in front of the machine
#              (Hetzner's) must let in ports 80 and 443 too.
{ config, pkgs, lib, ... }:
let
  cfg = config.services.vaultwarden;
  adminToken = cfg.adminToken;
  tailnet = cfg.tailscaleServe;
  # A bare name like vault.example.com. Anything else (none, https://…)
  # leaves nginx and the certificate out, so the build stops at the
  # assertion below instead of at a unit name made from it.
  domainOk = cfg.domain != null && builtins.match "([a-z0-9-]+\\.)+[a-z]{2,}" cfg.domain != null;

  # The address on the tailnet; port 443 needs no number in it.
  tailnetUrl = "https://${cfg.dnsName}"
    + lib.optionalString (cfg.tailscaleServePort != 443) ":${toString cfg.tailscaleServePort}"
    + cfg.tailscalePath;

  # Where NixOS's service keeps the vault (it picks the folder by the
  # machine's first release, as here).
  dataDir = "/var/lib/${if lib.versionOlder config.system.stateVersion "24.11" then "bitwarden_rs" else "vaultwarden"}";
  user = config.users.users.vaultwarden.name;
  group = config.users.groups.vaultwarden.name;

  # 7 above. Runs as root before Vaultwarden starts ("+" below), each start;
  # does something only while there is no vault yet.
  importScript = pkgs.writeShellScript "vaultwarden-import" ''
    set -eu
    data=${lib.escapeShellArg dataDir}
    from=${lib.escapeShellArg (toString cfg.importFrom)}
    PATH=${lib.makeBinPath [ pkgs.coreutils ]}
    # A vault is here: it is never overwritten.
    if [ -e "$data/db.sqlite3" ]; then exit 0; fi
    if [ ! -s "$from/db.sqlite3" ]; then
      for done in "$from".imported-*; do
        if [ -e "$done" ]; then
          echo "vaultwarden: $done was imported before, but $data has no vault now; not starting an empty one" >&2
          exit 1
        fi
      done
      echo "vaultwarden: waiting for the vault to import: $from/db.sqlite3 is not there yet" >&2
      exit 1
    fi
    cp -a "$from"/. "$data"/
    chown -R ${user}:${group} "$data"
    chmod -R u=rwX,go= "$data"
    mv "$from" "$from.imported-$(date +%Y%m%d-%H%M%S)"
    echo "vaultwarden: the vault from $from is imported" >&2
  '';
in
{
  # 6 above: the copy in a bitwarden.com account.
  imports = [ ./bitwarden-sync.nix ];

  # No ../common.nix: the vault stays where NixOS's service keeps it, and a
  # public server gets nothing it does not use.
  options.services.vaultwarden = {
    tailscaleServe = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Serve it on the tailnet only, at https://<this machine>.<tailnet>.ts.net/vault.

        `tailscale serve` passes that address on to Vaultwarden (through a
        small nginx on 127.0.0.1, tailnetProxyPort), with Tailscale's own
        certificate: no domain, DNS record or open port, and only the
        tailnet's devices (the phone, the laptop) reach it. For a machine
        that is on the tailnet but not the open internet (mjolnir). Off: a
        domain of its own (publicDomain), with nginx and Let's Encrypt.
      '';
    };

    dnsName = lib.mkOption {
      type = lib.types.str;
      example = "mjolnir.tail1234.ts.net";
      description = "This machine's MagicDNS name, its address on the tailnet (tailscaleServe). Set it in the host file.";
    };

    publicDomain = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "vault.example.com";
      description = ''
        Its domain on the open internet, whose DNS points at this machine.

        Used when tailscaleServe is off: it becomes services.vaultwarden.domain
        (by default), served by nginx with a Let's Encrypt certificate. Private:
        set it in the host file from the vault.
      '';
    };

    adminToken = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        The admin page's token as an Argon2 hash ($argon2id$…), never the token itself.

        /nix/store, which every program can read, holds it, so only the hash
        goes here. Empty: the admin page is off. Private: set it in the host
        file from the vault.
      '';
    };

    tailscaleServePort = lib.mkOption {
      type = lib.types.port;
      default = 443;
      description = ''
        HTTPS port on the tailnet: 443, 8443 or 10000.

        The only ports Tailscale offers HTTPS on. Shared with what else is
        served on it (Synapse has 443 on mjolnir): each keeps its own path.
      '';
    };

    tailscalePath = lib.mkOption {
      type = lib.types.str;
      default = "/vault";
      description = ''
        The path of the address on the tailnet, like "/vault".

        Vaultwarden serves everything under it, so it can share a port with
        other apps. Changing it later changes the server address every
        Bitwarden app has to be given.
      '';
    };

    url = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = if tailnet then tailnetUrl else if domainOk then "https://${cfg.domain}" else "";
      defaultText = lib.literalExpression ''"https://<machine>.<tailnet>.ts.net/vault" on the tailnet, else "https://<domain>"'';
      description = "The server address to give the Bitwarden apps.";
    };

    tailnetProxyPort = lib.mkOption {
      type = lib.types.port;
      default = 8223;
      description = ''
        Port of the small nginx between tailscale serve and Vaultwarden, on
        the tailnet (127.0.0.1 only).

        It sends <path> on to <path>/ and passes everything else to
        Vaultwarden as it is.
      '';
    };

    importFrom = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/home/<user>/vaultwarden-import";
      description = ''
        A folder with another server's vault, moved in at the first start.

        Its files (db.sqlite3, rsa_key.pem, attachments/, sends/) become the
        vault while this machine has none yet, and the folder is then renamed
        <folder>.imported-<time>. A vault already here is never touched.
        Until the folder is there Vaultwarden does not start, so it never
        begins an empty vault that would keep the import out. Take the
        database with `sqlite3 db.sqlite3 ".backup …"` while the other server's
        Vaultwarden is stopped.
      '';
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Open ports 80 and 443 in the firewall, on a domain.

        Port 80 too: Let's Encrypt checks the domain there before it gives
        the certificate, and plain http is sent on to https. Nothing is
        opened on the tailnet (tailscaleServe).
      '';
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = tailnet || domainOk;
          message = ''
            vaultwarden needs its domain: a bare name like "vault.example.com", whose
            DNS points at this machine, as services.vaultwarden.publicDomain, set
            in the host file from the vault. ~/Projects/MatrixProject/scripts/setup-server-vaultwarden.sh
            writes it, with the admin token. Or serve it on the tailnet:
            services.vaultwarden.tailscaleServe = true;
          '';
        }
        {
          assertion = adminToken == "" || lib.hasPrefix "$argon2" adminToken;
          message = ''
            services.vaultwarden.adminToken must be the
            token's Argon2 hash ($argon2id$…), not the token: /nix/store would
            hold it for every program to read. setup-server-vaultwarden.sh makes both.
          '';
        }
        {
          assertion = !tailnet || builtins.elem cfg.tailscaleServePort [ 443 8443 10000 ];
          message = ''
            services.vaultwarden.tailscaleServePort must be 443, 8443 or 10000:
            Tailscale offers HTTPS on no other port.
          '';
        }
        {
          assertion = !tailnet || builtins.match "(/[A-Za-z0-9._-]+)+" cfg.tailscalePath != null;
          message = ''
            services.vaultwarden.tailscalePath must be a path like "/vault": a
            leading slash, none at the end, and not "/" alone (the port is
            shared with other apps).
          '';
        }
        {
          assertion = !tailnet || config.services.tailscale.enable;
          message = ''
            services.vaultwarden.tailscaleServe needs Tailscale on this machine:
              imports = [ …/matrix/system/tailscale.nix ];
          '';
        }
      ];

      services.vaultwarden = {
        enable = true;
        domain = lib.mkDefault (if tailnet then null else cfg.publicDomain);
        configureNginx = domainOk && !tailnet;      # nginx in front, Vaultwarden on 127.0.0.1:8222
        backupDir = lib.mkDefault "/var/backup/vaultwarden";
        config = {
          SIGNUPS_ALLOWED = lib.mkDefault false;      # accounts come from the admin page only (3 above)…
          INVITATIONS_ALLOWED = lib.mkDefault false;  # …not from organization owners either
        } // lib.optionalAttrs (adminToken != "") {
          ADMIN_TOKEN = adminToken;                   # the hash; Vaultwarden checks the token against it
        } // lib.optionalAttrs tailnet {
          # With the path in it: Vaultwarden serves everything under /vault,
          # on its own port too.
          DOMAIN = tailnetUrl;
          ROCKET_ADDRESS = "127.0.0.1";
          ROCKET_PORT = lib.mkDefault 8222;
          ENABLE_WEBSOCKET = true;                    # live sync to the apps, on the same port
        };
      };

      # 7 above. "+": as root, outside the service's sandbox, which keeps it
      # out of the home folders.
      systemd.services.vaultwarden.serviceConfig.ExecStartPre =
        lib.mkIf (cfg.importFrom != null) [ "+${importScript}" ];

      # nixpkgs names the real unit vaultwarden. This empty unit mirrors its
      # state under a matrix-server-* name, like every other app here.
      systemd.services.matrix-server-vaultwarden = {
        description = "Matrix alias for vaultwarden";
        bindsTo = [ "vaultwarden.service" ];
        after = [ "vaultwarden.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${pkgs.coreutils}/bin/true";
        };
      };
    }

    # 2 above, on the tailnet. Idempotent, and it leaves the other paths on
    # the port alone (Synapse's "/"). The certificate is fetched on the first
    # request, so the very first load can take a few seconds.
    (lib.mkIf tailnet {
      systemd.services.matrix-server-vaultwarden-tailscale-serve = {
        description = "Serve Vaultwarden over HTTPS on the tailnet";
        after = [ "tailscaled.service" "vaultwarden.service" ];
        wants = [ "tailscaled.service" ];
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        # One mapping, <path> and everything below it, to the nginx below.
        # tailscale serve cannot keep <path> and <path>/ apart (setting one
        # deletes the other), nor answer with a redirect itself.
        script = ''
          ${config.services.tailscale.package}/bin/tailscale serve --bg \
            --https=${toString cfg.tailscaleServePort} --set-path=${cfg.tailscalePath} \
            http://127.0.0.1:${toString cfg.tailnetProxyPort}${cfg.tailscalePath}
        '';
      };

      # <path> alone (no slash at the end, as people type it) must not reach
      # Vaultwarden: it answers with the web page, whose files are loaded by
      # relative names, which without that slash point at the port's root
      # (Synapse) and fail, leaving a blank page with a spinner. So nginx
      # sends it on to <path>/ (a relative Location: the address stays the
      # tailnet one), and passes everything else to Vaultwarden unchanged,
      # the apps' live sync (websockets) too. Nothing but tailscale serve,
      # on this machine, talks to it.
      services.nginx = {
        enable = true;
        virtualHosts.vaultwarden-tailnet = {
          listen = [ { addr = "127.0.0.1"; port = cfg.tailnetProxyPort; } ];
          extraConfig = ''
            absolute_redirect off;
            client_max_body_size 525M;
          '';
          locations."= ${cfg.tailscalePath}".return = "301 ${cfg.tailscalePath}/";
          locations."${cfg.tailscalePath}/" = {
            proxyPass = "http://127.0.0.1:${toString cfg.config.ROCKET_PORT}";
            proxyWebsockets = true;
            # Tailscale's X-Forwarded-* headers (https, the device's tailnet
            # address) pass on as they came, not nginx's own.
            recommendedProxySettings = false;
            extraConfig = "proxy_set_header Host $host;";
          };
        };
      };
    })

    # 2, 4 and 5 above, on a domain.
    (lib.mkIf (!tailnet) {
      services.nginx = lib.mkIf domainOk {
        # Passes the client's address on (X-Real-IP): Vaultwarden's login
        # limits and fail2ban would see only nginx's 127.0.0.1 without it.
        recommendedProxySettings = true;
        recommendedTlsSettings = true;
        recommendedOptimisation = true;
        recommendedGzipSettings = true;

        # forceSSL and the proxy to Vaultwarden come from NixOS's module.
        virtualHosts.${cfg.domain} = {
          enableACME = true;                          # the Let's Encrypt certificate
          locations."/admin".return = "404";          # only through the SSH tunnel (4 above)
          extraConfig = ''
            client_max_body_size 525M;
            add_header Strict-Transport-Security "max-age=31536000" always;
          '';
        };

        # Any other name, the bare address above all: no answer, and over https
        # not even the certificate, which would name the domain.
        virtualHosts."_" = {
          default = true;
          rejectSSL = true;
          locations."/".return = "444";
        };
      };

      security.acme.acceptTerms = true;               # Let's Encrypt's terms, for the certificate

      networking.firewall.allowedTCPPorts = lib.optionals cfg.openFirewall [ 80 443 ];

      # Vaultwarden writes to the journal; the first "IP:" on a line is the
      # client's (a made-up user name can only add more after it).
      services.fail2ban = {
        enable = true;
        jails.vaultwarden = {
          filter.Definition = {
            failregex = ''^.*?(?:Username or (?:password|access code) is incorrect\. Try again\.|Invalid admin token\.|Invalid TOTP code! Server time: .* UTC) IP: <ADDR>(?:\. Username: .*)?$'';
            ignoreregex = "";
            journalmatch = "_SYSTEMD_UNIT=vaultwarden.service";
          };
          settings = {
            port = "http,https";
            maxretry = 5;
            findtime = "1h";
            bantime = "1h";
          };
        };
      };
    })
  ];
}
