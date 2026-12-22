# sms-bridge — the phone half of the SMS bridge: this phone's texts in Matrix, and Matrix's back out.
#
# How it works:
#   1. A service of the phone's own, as root (sms_phone.py): it reads each new text from Android's SMS
#      database, read-only (nothing the Messages app or Android notices), and hands it to the bridge
#      (modules/server/synapse/sms.nix) over the tailnet. What was there before its first start stays out.
#   2. It asks the bridge for the texts written in Matrix (the question stays open until there is one, so the
#      bridge never has to reach the phone) and has the phone's own SMS app send them: every default SMS app has
#      a service that sends a text without asking (the dialer's "answer the call with a message"), which only the
#      system may start, and root may (`am startservice`). No app is installed for it: the text is in the SMS
#      app's conversation as if typed there, and the app splits a long one itself.
#   3. A text it sent is matched in the database and reported as sent (or failed), not posted again; one typed
#      on the phone itself is posted as yours.
#   4. The bridge knows the phone by its name (networking.hostName) and the phones' key, made from the bridge's
#      appservice token (appserviceToken, from the vault): it reaches the phone as a secret only root can read.
#
# Use it: import it in a phone's hosts/<name>/default.nix, and set services.sms-bridge.server, and
#         services.sms-bridge.appserviceToken from the vault.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.sms-bridge;

  # The phones' key: made the same way by the bridge (modules/server/synapse/sms.nix).
  key = builtins.hashString "sha256" "matrix-sms-phones:${cfg.appserviceToken}";

  # A small file the phone builds itself (Nixup), like any other script of a config.
  program = pkgs.writeText "sms-phone.py" (builtins.readFile ./sms_phone.py);
in
{
  options.services.sms-bridge = {
    server = lib.mkOption {
      type = lib.types.str;
      example = "http://100.64.0.12:8090";
      description = ''
        The bridge's address: http://<the machine that runs modules/server/synapse/sms.nix>:<its port>.

        A tailnet address, which every app and service of the phone reaches (tailnet-routes).
      '';
    };

    device = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      defaultText = lib.literalExpression "config.networking.hostName";
      description = ''
        The name the bridge knows this phone by.

        The bridge's deviceOwners uses it to give this phone's rooms to someone other than the admin.
      '';
    };

    pollSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 2;
      description = ''
        How often to look at the SMS database for a new text, in seconds.

        Only its files' times are looked at; it is read when they changed.
      '';
    };

    appserviceToken = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        The bridge's appservice token (its as_token), which the phones' key is made from.

        The same token the bridge's machine has. Private: set it in the host
        file from the vault.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = cfg.appserviceToken != "";
        message = ''
          services.sms-bridge needs services.sms-bridge.appserviceToken (the bridge's appservice token, set in
          the host file from the vault): the phones' key is made from it, the same way the bridge makes it.
        '';
      }
    ];

    android.secrets.sms-bridge-key.text = key;

    systemd.services.sms-bridge = {
      description = "This phone's texts in Matrix (the SMS bridge)";
      wantedBy = [ "multi-user.target" ];
      after = [ "tailnet-routes.service" ];
      # As root: Android's SMS database and the SMS app's send service are root's (and the system's) to reach.
      script = ''
        exec ${pkgs.python3}/bin/python3 -I ${program} \
          --server ${lib.escapeShellArg cfg.server} \
          --device ${lib.escapeShellArg cfg.device} \
          --key-file ${config.android.secrets.sms-bridge-key.path} \
          --state /var/lib/sms-bridge \
          --poll-seconds ${toString cfg.pollSeconds}
      '';
      serviceConfig = {
        StateDirectory = "sms-bridge";
        Restart = "always";
        RestartSec = 10;
      };
    };
  };
}
