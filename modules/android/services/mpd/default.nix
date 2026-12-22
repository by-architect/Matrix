# mpd — MPD, the music player daemon, run on the phone by Nixup (not the MPD app).
#
# How it works:
#   1. A Nixup unit, systemd.services.mpd, runs mpd (pkgs.mpd) as root: started with each build and at boot,
#      and again whenever it stops. Its database and state are in /var/lib/mpd (on the phone:
#      /data/adb/nixup/var/lib/mpd), its log in /data/adb/nixup/units.
#   2. It plays the music folder only while it is on the phone's storage, which Android mounts once the phone
#      is first unlocked after it starts (and an SD card can be taken out). The unit says so to Nixup
#      (unitConfig.RequiresMountsFor), which starts it once the music is there, waiting quietly till then, and
#      starts it again in a fresh view when the music comes after its start, or stops it to wait when it goes
#      away: a view of the phone takes no mount made after it, and in one without the storage MPD found every
#      song "No such file or directory" (2026-11-03).
#   3. It listens on 127.0.0.1 only, so Wi-Fi and mobile networks cannot reach it; Nixup's Tailscale passes
#      the tailnet's connections on to it. The PCs reach it at the phone's tailnet address, port 6600, as
#      they did the app (rmpc, mpd-mpris, and the music mirror on mjolnir, which asks it to update).
#   4. Sound:
#        "phone"     the phone's own speakers, headphones or Bluetooth, through Android's sound system: the output
#                    "Phone" hands the sound (MPD's "pipe" output, raw PCM) to Nixup's own player, its engine's
#                    audio-out, which plays it as media, so the phone's media volume applies too. No other app
#                    is needed. A second output, "Snapcast" on port 1704, starts off: `matrix voice logos to
#                    <pc>` turns it on and Phone off, so the music plays on that PC instead, and `matrix voice
#                    back` turns them back.
#        "snapcast"  only that Snapcast server on port 1704; the Snapcast app (imported here) plays it, with the
#                    server set to 127.0.0.1, and `matrix voice logos to <pc>` stops the app.
#        "httpd"     an MP3 stream on port 8000; any player app opens http://127.0.0.1:8000
#        "none"      no sound: a library and a queue only
#      A PC on the tailnet reaches the Snapcast output at phone:1704; MPD takes listeners only while it plays.
#      The volume is MPD's own, so a client's volume control works with every one of them; on "phone" the
#      phone's media volume applies too.
#
# Use it: import it in a phone's hosts/<name>/default.nix. It replaces the MPD app (modules/android/apps/mpd):
# both want port 6600, so a phone has one of them.
{ config, lib, pkgs, ... }:
let
  inherit (lib) mkOption types;
  cfg = config.services.mpd;

  # Where Nixup keeps the unit's state (StateDirectory below), as MPD sees it.
  dataDir = "/var/lib/mpd";

  yesNo = value: if value then "yes" else "no";

  # MPD's Snapcast server; "enabled" is its state on a first start only: MPD keeps each output's state after.
  snapcastOutput = enabled: ''
    audio_output {
      type            "snapcast"
      name            "Snapcast"
      bind_to_address "127.0.0.1"
      port            "${toString cfg.output.port}"
      format          "${cfg.output.format}"
      mixer_type      "software"
      enabled         "${yesNo enabled}"
    }
  '';

  outputs = {
    # matrix voice finds the outputs by these names: "Phone" and "Snapcast".
    # Nixup's player (its module's engine, audio-out) plays what MPD writes, as Android media.
    phone = ''
      audio_output {
        type            "pipe"
        name            "Phone"
        command         "CLASSPATH=''${NIXUP_MODULE:-/data/adb/modules/nixup}/app.apk exec /system/bin/app_process /system/bin dev.nixup.manager.engine.Main audio-out --format=${cfg.output.format}"
        format          "${cfg.output.format}"
        mixer_type      "software"
      }
      ${snapcastOutput false}
    '';
    snapcast = snapcastOutput true;
    httpd = ''
      audio_output {
        type            "httpd"
        name            "HTTP stream"
        bind_to_address "127.0.0.1"
        port            "${toString cfg.output.port}"
        encoder         "lame"
        bitrate         "320"
        format          "${cfg.output.format}"
        always_on       "yes"
        tags            "yes"
        mixer_type      "software"
      }
    '';
    none = ''
      audio_output {
        type "null"
        name "No sound"
      }
    '';
  };

  # mpd.conf's text: the unit writes it on the phone at each start. Nixup fetches only what
  # cache.nixos.org has, so a file made here (writeText) could never reach the phone.
  configText = ''
    music_directory     "${cfg.musicDirectory}"
    playlist_directory  "${cfg.playlistDirectory}"
    db_file             "${dataDir}/database"
    state_file          "${dataDir}/state"
    sticker_file        "${dataDir}/sticker.sql"
    bind_to_address     "${cfg.network.listenAddress}"
    port                "${toString cfg.network.port}"
    auto_update         "${yesNo cfg.autoUpdate}"
    restore_paused      "yes"
    filesystem_charset  "UTF-8"
    # No Avahi on a phone: with zeroconf on, MPD logged "Failed to create Avahi client" every minute.
    zeroconf_enabled    "no"

    ${outputs.${cfg.output.type}}
    ${cfg.extraConfig}
  '';
in
{
  # The Snapcast app plays the "snapcast" output, and other machines' sound for `matrix voice`.
  imports = [ ../../apps/snapcast ];

  options.services.mpd = {
    package = lib.mkPackageOption pkgs "mpd" { };

    musicDirectory = mkOption {
      type = types.str;
      default = "/storage/emulated/0/Music";
      example = "/storage/ABCD-1234/Music";
      description = "The music library: a full path on the phone (an SD card is /storage/<its id>).";
    };

    playlistDirectory = mkOption {
      type = types.str;
      default = "${cfg.musicDirectory}/playlists";
      defaultText = lib.literalExpression ''"''${musicDirectory}/playlists"'';
      description = "Where MPD keeps its saved playlists (the music mirror copies them here too).";
    };

    network.listenAddress = mkOption {
      type = types.str;
      default = "127.0.0.1";
      description = ''
        Address MPD listens on. 127.0.0.1 is the phone only, and the tailnet through Nixup's Tailscale;
        "any" opens it to every network the phone is on, with no password.
      '';
    };

    network.port = mkOption {
      type = types.port;
      default = 6600;
      description = "Port MPD listens on (the PCs' rmpc and mpd-mpris use 6600).";
    };

    autoUpdate = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Watch the music folder and update the library by itself. Off: the music mirror asks for an update
        after each copy, and watching a big library on the phone's storage costs battery.
      '';
    };

    output = {
      type = mkOption {
        type = types.enum [ "phone" "snapcast" "httpd" "none" ];
        default = "phone";
        description = ''
          How the sound leaves MPD: "phone" (the phone's own speakers, through Nixup's player), "snapcast" (the
          Snapcast app plays it), "httpd" (a stream any player app opens) or "none" (no sound).
        '';
      };

      port = mkOption {
        type = types.port;
        default = if cfg.output.type == "httpd" then 8000 else 1704;
        defaultText = lib.literalExpression ''8000 for "httpd", else 1704'';
        description = "Port of the output's server (the Snapcast one for \"phone\"), on 127.0.0.1 (and the tailnet).";
      };

      format = mkOption {
        type = types.str;
        default = "48000:16:2";
        description = "Sound sent to the output, as rate:bits:channels.";
      };
    };

    extraConfig = mkOption {
      type = types.lines;
      default = "";
      example = ''
        replaygain "album"
      '';
      description = "More lines for mpd.conf, in MPD's own words.";
    };
  };

  config = {
    systemd.services.mpd = {
      description = "MPD, the music player daemon";
      wantedBy = [ "multi-user.target" ];          # with each build and at boot
      # The music's storage (2. above): Nixup starts it once that is there, and keeps it in a view that has it.
      unitConfig.RequiresMountsFor = [ cfg.musicDirectory cfg.playlistDirectory ];
      script = ''
        cat > ${dataDir}/mpd.conf <<'MPD_CONF'
        ${configText}
        MPD_CONF
        ${lib.optionalString (cfg.output.type == "phone") ''
          # The state of an MPD that had only the Snapcast output (no Phone in it yet): the Snapcast output
          # starts off, as on a first start, so the music plays here.
          state=${dataDir}/state
          if [ -f "$state" ] && ! grep -q '^audio_device_state:.:Phone$' "$state"; then
            sed -i '/^audio_device_state:.:Snapcast$/d' "$state"
          fi
        ''}
        exec ${cfg.package}/bin/mpd --no-daemon --stderr ${dataDir}/mpd.conf
      '';
      serviceConfig = {
        Type = "simple";
        Restart = "always";
        RestartSec = 10;
        StateDirectory = "mpd";                    # /var/lib/mpd: the database, the queue, the stickers
      };
    };

    # The Snapcast app keeps playing with the screen off.
    android.apps."de.badaix.snapcast".battery = lib.mkDefault "unrestricted";
  };
}
