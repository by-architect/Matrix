# bitwarden-sync — a copy of the vault in a bitwarden.com account, kept up
# to date by itself: the backup on another company's servers that the
# nightly copy on the same disk (default.nix, 6) is not. Part of the
# vaultwarden module (default.nix imports it).
#
# How it works:
#   1. Every 15 minutes (`interval`) a service reads the Vaultwarden account
#      with the Bitwarden command-line app (bw) and, when anything changed
#      (or a day went by), makes the bitwarden.com account hold the same:
#      new items created, changed ones changed, deleted ones moved to
#      bitwarden.com's trash (kept there 30 days). bitwarden-sync.py says
#      exactly how; attachments and Sends are not copied.
#   2. It needs both accounts' master passwords and bitwarden.com's API key.
#      They go into no Nix store: they are a file in the main user's home
#      here (`credentialsFile`, only that user can read it), which systemd
#      hands to the service alone (LoadCredential). The service runs as a
#      user of its own, made for each run, and keeps only bw's logins and
#      what it last copied, in /var/lib/vaultwarden-bitwarden.
#   3. Until that file is there the service does nothing (it is skipped, not
#      failed). When the file is written, the first copy starts at once.
#      ~/Projects/MatrixProject/scripts/setup-server-vaultwarden-bitwarden.sh
#      writes it, from the vault (login-server-vaultwarden-bitwarden, login-server-vaultwarden-users).
#   4. It reads Vaultwarden at its own address (services.vaultwarden.url,
#      https on the tailnet or the domain), not at 127.0.0.1:8222: the
#      Bitwarden app refuses any address that is not https.
#
# Settings:    user, the main user whose home holds credentialsFile, in the host file
# See it:      journalctl -u matrix-server-vaultwarden-bitwarden
# Run it now:  sudo systemctl start matrix-server-vaultwarden-bitwarden
{ config, pkgs, lib, ... }:
let
  cfg = config.services.vaultwarden.bitwardenSync;
  vw = config.services.vaultwarden;
  unit = "matrix-server-vaultwarden-bitwarden";

  # What reaches Vaultwarden in front of it: tailscale serve on the tailnet,
  # nginx on a domain.
  frontUnits = if vw.tailscaleServe
    then [ "tailscaled.service" "matrix-server-vaultwarden-tailscale-serve.service" ]
    else [ "nginx.service" ];
in
{
  options.services.vaultwarden.bitwardenSync = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Keep a copy of the vault in a bitwarden.com account.

        Nothing happens until credentialsFile is there, so it is on by
        default: setup-server-vaultwarden-bitwarden.sh starts it.
      '';
    };

    user = lib.mkOption {
      type = lib.types.str;
      description = "The main user, whose home holds credentialsFile. Set it in the host file.";
    };

    credentialsFile = lib.mkOption {
      type = lib.types.str;
      default = "${config.users.users.${cfg.user}.home}/.config/matrix/vaultwarden-bitwarden.json";
      defaultText = lib.literalExpression ''"<user's home>/.config/matrix/vaultwarden-bitwarden.json"'';
      description = ''
        The two accounts' logins, as JSON, readable by its owner only.

        { "source": { "email", "password", "clientId"?, "clientSecret"? },
          "target": { "server", "email", "password", "clientId", "clientSecret" } }
        setup-server-vaultwarden-bitwarden.sh writes it from the vault.
        Not in the Nix store: those are the master passwords of the vault.
      '';
    };

    interval = lib.mkOption {
      type = lib.types.str;
      default = "*:0/15";
      example = "hourly";
      description = ''
        How often to look for changes, as a systemd calendar time.

        A look that finds nothing changed takes a few seconds and does not
        reach bitwarden.com; a full check runs at least once a day anyway.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.${unit} = {
      description = "Copy the Vaultwarden vault into the bitwarden.com account";
      after = [ "vaultwarden.service" "network-online.target" ] ++ frontUnits;
      wants = [ "vaultwarden.service" "network-online.target" ] ++ frontUnits;
      unitConfig.ConditionPathExists = cfg.credentialsFile;
      environment.HOME = "/var/lib/vaultwarden-bitwarden";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.escapeShellArgs [
          "${pkgs.python3}/bin/python3" "-I" "${./bitwarden-sync.py}"
          "--credentials" "%d/accounts"
          "--source-url" vw.url
          "--state" "/var/lib/vaultwarden-bitwarden"
          "--bw" "${pkgs.bitwarden-cli}/bin/bw"
        ];
        LoadCredential = "accounts:${cfg.credentialsFile}";
        DynamicUser = true;
        StateDirectory = "vaultwarden-bitwarden";
        StateDirectoryMode = "0700";
        UMask = "0077";
        # The first copy creates every item one by one.
        TimeoutStartSec = "2h";
        Nice = 10;
        IOSchedulingClass = "idle";
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" "AF_NETLINK" ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        LockPersonality = true;
        SystemCallArchitectures = "native";
        CapabilityBoundingSet = "";
      };
    };

    systemd.timers.${unit} = {
      description = "Look for vault changes to copy to bitwarden.com";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.interval;
        Persistent = true;
        RandomizedDelaySec = "1min";
      };
    };

    # 3 above: the first copy as soon as the logins are written, and again
    # whenever they change.
    systemd.paths.${unit} = {
      description = "Copy the vault to bitwarden.com when its logins are written";
      wantedBy = [ "paths.target" ];
      pathConfig.PathChanged = cfg.credentialsFile;
    };
  };
}
