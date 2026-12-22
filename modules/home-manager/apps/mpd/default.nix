# mpd — the MPD music player daemon, running on this machine.
#
# How it works:
#   1. Runs MPD for your user, reachable from this machine only.
#   2. Plays through PipeWire, and also feeds /tmp/mpd.fifo for visualizers.
#   3. Installs mpc and ncmpcpp, and turns on mpd-mpris for the media keys.
#   4. For the MPD on the phone, see services/mpd-mpris instead.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/mpd ];
{ config, pkgs, lib, ... }:

let
  cfg = config.programs.mpd;
in
{
  options.programs.mpd = {
    musicDirectory = lib.mkOption {
      type = lib.types.str;
      default = "${config.home.homeDirectory}/Music";
      description = "Where the music library lives. Playlists go in its playlists folder.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 6600;
      description = "Port MPD listens on, bound to localhost.";
    };
  };

  config = {
    home.packages = with pkgs; [
      mpc
      ncmpcpp
    ];

    services.mpd = {
      enable = true;
      musicDirectory = cfg.musicDirectory;
      playlistDirectory = "${cfg.musicDirectory}/playlists";
      dataDir = "${config.home.homeDirectory}/.config/mpd";
      network = {
        listenAddress = "127.0.0.1";
        port = cfg.port;
      };
      extraConfig = ''
        audio_output {
          type "pipewire"
          name "PipeWire Sound Server"
        }

        audio_output {
          type "fifo"
          name "Visualizer"
          path "/tmp/mpd.fifo"
          format "44100:16:2"
        }

        auto_update "yes"
        restore_paused "yes"
      '';
    };

    services.mpd-mpris.enable = true;
  };
}
