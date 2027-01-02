# music-gateway — Navidrome and MusicBrainz search over Tailscale.
#
# Use it:      import it in a host: imports = [ …/modules/server/music-gateway ];
# Set user to the library owner and requestUsers to their Navidrome login.
# The worker needs sm music fetch and the owner's Storage Manager state.
{ config, lib, pkgs, utils, ... }:
let
  cfg = config.services.music-gateway;
  mount = dirOf cfg.library;
  unit = "${utils.escapeSystemdPath mount}.mount";
  storage = config.home-manager.users.${cfg.user}.services.storage-manager or { };
  state = storage.statePath or "${config.users.users.${cfg.user}.home}/.local/state/matrix/storage-manager";
  sm = if storage ? package then "${storage.package}/bin/sm" else "/etc/profiles/per-user/${cfg.user}/bin/sm";
  python = pkgs.python3.withPackages (ps: [ ps.mutagen ps.waitress ]);
  source = lib.cleanSource ./.;
  guarded = {
    bindsTo = [ unit ];
    after = [ unit ];
    unitConfig = {
      RequiresMountsFor = cfg.library;
      ConditionPathIsMountPoint = mount;
      ConditionPathIsDirectory = "${cfg.library}/Artists";
    };
  };
  isolated = {
    NoNewPrivileges = true;
    ProtectSystem = "strict";
    ProtectKernelTunables = true;
    ProtectControlGroups = true;
    PrivateDevices = true;
    PrivateTmp = true;
    RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
    CapabilityBoundingSet = "";
  };
in
{
  # An autofs expiry stops every service bound to the mount, even during a
  # scan in a private mount namespace. Keep on-demand mounting and nofail,
  # but remove the idle timer from this disk after all options are merged.
  imports = [ {
    options.fileSystems = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule ({ name, ... }: {
        options.options = lib.mkOption {
          apply = opts: if name == mount then
            lib.filter (opt: !lib.hasPrefix "x-systemd.idle-timeout=" opt) opts
          else opts;
        };
      }));
    };
  } ];

  options.services.music-gateway = {
    user = lib.mkOption {
      type = lib.types.nonEmptyStr;
      description = "Library owner who runs the isolated Storage Manager worker.";
    };
    library = lib.mkOption {
      type = lib.types.strMatching "/[a-zA-Z0-9_/-]+/[a-zA-Z0-9_-]+";
      default = "/mnt/local-storage-ssd/Musics";
      description = "Music directory immediately below a dedicated mount with Artists and playlists.";
    };
    requestUsers = lib.mkOption {
      type = lib.types.listOf lib.types.nonEmptyStr;
      default = [ ];
      description = "Navidrome logins allowed to search MusicBrainz and request missing tracks.";
    };
    httpsPort = lib.mkOption {
      type = lib.types.port;
      default = 4534;
      description = "Tailscale Serve HTTPS port for OpenSubsonic clients.";
    };
  };

  config = {
    assertions = [
      {
        assertion = mount != "/" && (config.fileSystems.${mount}.enable or false);
        message = "Declare the music-gateway disk in fileSystems before enabling the gateway.";
      }
      {
        assertion = cfg.user != "root" && (config.users.users.${cfg.user}.isNormalUser or false);
        message = "Set services.music-gateway.user to the Storage Manager user.";
      }
    ];
    services.tailscale.enable = true;
    services.navidrome = {
      enable = true;
      openFirewall = false;
      settings = {
        Address = "127.0.0.1";
        Port = 4533;
        MusicFolder = cfg.library;
        AutoImportPlaylists = true;
        PlaylistsPath = "playlists";
        Scanner.WatcherWait = "2s";
        EnableSharing = false;
        LogLevel = "warn";
      };
    };
    # The native module normally creates MusicFolder at boot, even when
    # its parent is an unplugged nofail disk. Only use an existing tree.
    systemd.tmpfiles.settings.navidromeDirs.${cfg.library} = lib.mkForce { };
    # Keep MPD's root-relative M3U files on disk. Navidrome resolves paths
    # from the playlist directory and tracks imports by absolute filename.
    systemd.services.music-gateway-playlists = guarded // {
      description = "Prepare folder-relative playlists for Navidrome";
      serviceConfig = isolated // {
        Type = "oneshot";
        User = config.services.navidrome.user;
        Group = config.services.navidrome.group;
        StateDirectory = "music-gateway-playlists";
        StateDirectoryMode = "0700";
        ProtectHome = true;
        PrivateNetwork = true;
        ExecStart = "${python}/bin/python3 -IB ${source}/playlists.py ${cfg.library}/playlists";
      };
    };
    systemd.paths.music-gateway-playlists = {
      wantedBy = [ "navidrome.service" ];
      after = [ unit ];
      bindsTo = [ unit ];
      pathConfig.PathChanged = "${cfg.library}/playlists";
    };
    systemd.services.navidrome = lib.mkMerge [
      guarded
      {
        after = [ "music-gateway-playlists.service" ];
        requires = [ "music-gateway-playlists.service" ];
        serviceConfig.BindReadOnlyPaths = [
          "/var/lib/music-gateway-playlists:${cfg.library}/playlists"
        ];
      }
    ];

    users.groups.music-gateway = { };
    users.users.music-gateway = { isSystemUser = true; group = "music-gateway"; };
    systemd.services.music-gateway = lib.mkMerge [
      guarded
      {
        description = "OpenSubsonic music search and playback";
        wantedBy = [ "multi-user.target" ];
        after = [ "navidrome.service" "music-gateway-fetch.socket" ];
        requires = [ "navidrome.service" "music-gateway-fetch.socket" ];
        environment = {
          MUSIC_LIBRARY = cfg.library;
          MUSIC_USERS = builtins.toJSON cfg.requestUsers;
          SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
        };
        serviceConfig = isolated // {
          ExecStart = "${python}/bin/python3 -EsB ${source}/gateway.py";
          User = "music-gateway";
          StateDirectory = "music-gateway";
          StateDirectoryMode = "0700";
          ProtectHome = true;
          WorkingDirectory = cfg.library;
          Restart = "on-failure";
          RestartSec = 5;
        };
      }
    ];

    systemd.sockets.music-gateway-fetch = {
      listenStreams = [ "/run/music-gateway-fetch.sock" ];
      socketConfig = {
        SocketUser = "music-gateway";
        SocketMode = "0600";
        Accept = true;
        MaxConnections = 1;
      };
    };
    systemd.services."music-gateway-fetch@" = guarded // {
      description = "Verify and publish one music recording";
      path = [ pkgs.ffmpeg pkgs.yt-dlp ];
      environment = {
        HOME = "/tmp";
        SM_STATE_DIR_OVERRIDE = state;
        SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      };
      serviceConfig = isolated // {
        ExecStart = "${python}/bin/python3 -EsB ${source}/acquire.py ${cfg.library} ${sm}";
        User = cfg.user;
        StandardInput = "socket";
        StandardOutput = "socket";
        StandardError = "journal";
        RuntimeMaxSec = 450;
        ProtectHome = "tmpfs";
        BindPaths = [ state ];
        ReadWritePaths = [ "${cfg.library}/Artists" state ];
        WorkingDirectory = cfg.library;
        UMask = "0022";
      };
    };

    # A foreground Serve session owns just this port and goes away on stop.
    systemd.services.music-gateway-tailscale = {
      description = "Serve the music API over HTTPS on the tailnet";
      wantedBy = [ "multi-user.target" ];
      after = [ "tailscaled.service" "music-gateway.service" ];
      wants = [ "tailscaled.service" ];
      requires = [ "music-gateway.service" ];
      serviceConfig = {
        ExecStart = "${config.services.tailscale.package}/bin/tailscale serve --https=${toString cfg.httpsPort} http://127.0.0.1:4534";
        Restart = "always";
        RestartSec = 10;
      };
    };
  };
}
