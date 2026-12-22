# mpd-mpris — media keys and players control an MPD on another machine.
#
# How it works:
#   1. Runs mpd-mpris, pointed at the MPD of the host you name (e.g. the phone).
#   2. Its address is `address`, which the host file sets from the vault.
#   3. Sets MPD_HOST and MPD_PORT, so `mpc` talks to that MPD too.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/services/mpd-mpris ];
{ config, pkgs, lib, hostName, ... }:

let
  cfg = config.services.mpd-mpris;
  address = cfg.address;
  port = toString cfg.port;
in
{
  options.services.mpd-mpris = {
    host = lib.mkOption {
      type = lib.types.str;
      example = "logos";
      description = ''
        The machine that runs the MPD, by its name: the one this machine must
        be allowed to reach, named in the service's description. Its address
        is `address`.
      '';
    };

    address = lib.mkOption {
      type = lib.types.str;
      example = "100.64.0.2";
      description = ''
        The address of `host`, the machine that runs the MPD: its Tailscale
        address. Set it in the host file (from the vault).
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 6600;
      description = "Port the remote MPD listens on.";
    };
  };

  config = {
    home.packages = with pkgs; [ mpd-mpris mpc ];

    systemd.user.services.mpd-mpris-remote = {
      Unit = {
        Description = "MPRIS bridge for MPD on ${cfg.host}";
        After = [ "network.target" ];
      };

      Service = {
        Type = "simple";
        ExecStart = "${pkgs.mpd-mpris}/bin/mpd-mpris --host ${address} --port ${port}";
        Restart = "always";
        RestartSec = 10;
        # The phone is not always reachable, and an unreachable phone is not a
        # reason to stop trying — it is the normal state of a phone.
        StartLimitBurst = 0;
      };

      Install.WantedBy = [ "default.target" ];
    };

    # So `mpc` and anything else reading the conventional variables act on the
    # remote daemon without being told each time.
    home.sessionVariables = {
      MPD_HOST = address;
      MPD_PORT = port;
    };
  };
}
