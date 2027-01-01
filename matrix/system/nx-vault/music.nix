# Supply the server's own music gateway with the shared administrator.
# Other computers and standalone imports of the gateway get no vault access.
{ config, lib, options, pkgs, ... }:
let
  cfg = config.services.music-gateway;
  nav = config.services.navidrome;
  settings = (pkgs.formats.json { }).generate "navidrome.json" nav.settings;
  keyFile = "/var/lib/matrix-navidrome-key/environment";
  managedKey = nav.environmentFile == keyFile;
  private = {
    Type = "oneshot";
    UMask = "0077";
    NoNewPrivileges = true;
    ProtectHome = true;
    ProtectSystem = "strict";
    PrivateTmp = true;
    PrivateDevices = true;
    CapabilityBoundingSet = "";
    LimitCORE = 0;
  };
in
{
  config = lib.mkIf (options.services ? music-gateway
    && config.networking.hostName == config.programs.nx-vault.server) {
    # Navidrome must recover the password for Subsonic token authentication.
    # Its built-in default key is public. Keep a stable, machine-local key
    # outside the database and use it for both the server and its native CLI.
    services.navidrome.environmentFile = lib.mkDefault keyFile;
    systemd.services.matrix-navidrome-key = lib.mkIf managedKey {
      description = "Prepare the private Navidrome password encryption key";
      serviceConfig = private // {
        StateDirectory = "matrix-navidrome-key";
        StateDirectoryMode = "0700";
        PrivateNetwork = true;
      };
      script = ''
        set -eu
        cd "$STATE_DIRECTORY"
        if [ ! -e environment ]; then
          if [ -d /var/lib/music-gateway-admin ]; then
            echo "Restore the Navidrome encryption key from backup before starting." >&2
            exit 1
          fi
          key=$(${pkgs.openssl}/bin/openssl rand -hex 32)
          printf 'ND_PASSWORDENCRYPTIONKEY=%s\n' "$key" > environment.new
          mv environment.new environment
        fi
        ${pkgs.gnugrep}/bin/grep -qxE 'ND_PASSWORDENCRYPTIONKEY=[0-9a-f]{64}' environment
      '';
    };
    systemd.services.navidrome = lib.mkIf managedKey {
      requires = [ "matrix-navidrome-key.service" ];
      after = [ "matrix-navidrome-key.service" ];
    };

    # Only the vault owner opens the cache. systemd removes this temporary
    # directory as soon as the account setup unit exits, including on failure.
    systemd.services.matrix-music-login = {
      description = "Select the music administrator from the Matrix vault";
      unitConfig.StopWhenUnneeded = true;
      serviceConfig = private // {
        User = cfg.user;
        RemainAfterExit = true;
        RuntimeDirectory = "matrix-music-login";
        RuntimeDirectoryMode = "0700";
        PrivateNetwork = true;
      };
      script = ''
        set -eu
        vault=/run/matrix-vault/vault.json
        if [ ! -e "$vault" ]; then
          # After a reboot the in-memory cache is empty until the next pull.
          echo null > "$RUNTIME_DIRECTORY/login"
        else
          ${lib.getExe pkgs.jq} -ce -f ${./music-login.jq} "$vault" > "$RUNTIME_DIRECTORY/login" 2>/dev/null || {
            echo "Check login-server-admin in the Matrix vault." >&2
            exit 1
          }
        fi
      '';
    };
    systemd.services.music-gateway-admin = {
      description = "Configure the Navidrome administrator and verify Subsonic access";
      after = [ "navidrome.service" "matrix-music-login.service" ];
      requires = [ "navidrome.service" "matrix-music-login.service" ];
      serviceConfig = private // {
        User = nav.user;
        Group = nav.group;
        WorkingDirectory = "/var/lib/navidrome";
        ReadWritePaths = [ "/var/lib/navidrome" ];
        StateDirectory = "music-gateway-admin";
        StateDirectoryMode = "0700";
        LoadCredential = "login:/run/matrix-music-login/login";
        EnvironmentFile = lib.mkIf (nav.environmentFile != null) nav.environmentFile;
        TimeoutStartSec = "150s";
        IPAddressDeny = "any";
        IPAddressAllow = "localhost";
        ExecStart = "${pkgs.python3}/bin/python3 -IB ${../../../scripts/navidrome-admin.py} ${lib.getExe nav.finalPackage} --configfile ${settings} --nobanner";
      };
    };
    systemd.services.music-gateway = {
      after = [ "music-gateway-admin.service" ];
      requires = [ "music-gateway-admin.service" ];
      # The original installer allowed the library owner. Include the shared
      # admin with that default while respecting custom lists, including [].
      serviceConfig.LoadCredential = lib.mkIf (cfg.requestUsers == [ cfg.user ])
        "admin-user:/var/lib/music-gateway-admin/account";
    };
  };
}
