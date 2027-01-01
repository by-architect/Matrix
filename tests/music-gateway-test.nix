# Run with nix-instantiate --store dummy:// --eval --strict tests/music-gateway-test.nix
let
  pkgs = import <nixpkgs> { };
  inherit (pkgs) lib;
  disk = "/mnt/local-storage-ssd";
  library = disk + "/Musics";
  system = import <nixpkgs/nixos/lib/eval-config.nix> {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      ../modules/server/music-gateway
      ../matrix/system/drive-automount
      {
        boot.isContainer = true;
        system.stateVersion = "26.11";
        users.users.owner.isNormalUser = true;
        fileSystems.${disk} = {
          device = "/dev/disk/by-label/music";
          fsType = "ext4";
          options = [ "nofail" "x-systemd.device-timeout=15s" ];
        };
        fileSystems."/mnt/backup" = { device = "/dev/disk/by-label/backup"; fsType = "ext4"; };
        services.drive-automount.drives = [ disk "/mnt/backup" ];
        services.music-gateway = { user = "owner"; requestUsers = [ "listener" ]; };
      }
    ];
  };
  cfg = system.config;
  fstab = cfg.environment.etc.fstab.text;
  direct = (system.extendModules { modules = [{
    services.drive-automount.drives = lib.mkForce [ ];
    fileSystems.${disk}.options = [ "x-systemd.automount" "x-systemd.idle-timeout=2min" ];
  }]; }).config;
  matrix = host: users: (system.extendModules { modules = [
    ../matrix/system/nx-vault
    {
      networking.hostName = host;
      programs.nx-vault.server = "server";
      services.music-gateway.requestUsers = lib.mkForce users;
    }
  ]; }).config;
  server = matrix "server" [ "owner" ];
  managed = name: server.systemd.units."${name}.service".text;
  login = managed "matrix-music-login";
  admin = managed "music-gateway-admin";
  client = managed "music-gateway";
  key = "EnvironmentFile=/var/lib/matrix-navidrome-key/environment";
  nav = cfg.services.navidrome;
  service = name: cfg.systemd.units."${name}.service".text;
  gateway = service "music-gateway";
  playlists = service "music-gateway-playlists";
  worker = service "music-gateway-fetch@";
  serve = service "music-gateway-tailscale";
  shortcut = programs: (import ../modules/home-manager/desktop/main/commands.nix {
    inherit lib pkgs;
    config = { inherit programs; };
  })."Mod+Shift+U".command;
  errors = map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions);
in
assert lib.assertMsg (errors == [ ]) (builtins.toJSON errors);
assert lib.hasInfix "x-systemd.automount" fstab;
assert lib.hasInfix "x-systemd.device-timeout=15s" fstab;
assert lib.count (lib.hasInfix "x-systemd.idle-timeout=") (lib.splitString "\n" fstab) == 1;
assert lib.elem "x-systemd.idle-timeout=2min" cfg.fileSystems."/mnt/backup".options;
assert lib.all (s: lib.elem "x-systemd.automount" s.fileSystems.${disk}.options
  && !lib.any (lib.hasPrefix "x-systemd.idle-timeout=") s.fileSystems.${disk}.options) [ cfg direct ];
assert !(cfg.systemd.services ? music-gateway-admin);
assert !((matrix "other" [ "owner" ]).systemd.services ? music-gateway-admin);
assert lib.hasInfix "User=owner" login && lib.hasInfix "StopWhenUnneeded=true" login;
assert lib.hasInfix "RuntimeDirectoryMode=0700" login && lib.hasInfix "PrivateNetwork=true" login;
assert lib.hasInfix "User=navidrome" admin && lib.hasInfix "IPAddressAllow=localhost" admin;
assert lib.hasInfix "LoadCredential=login:/run/matrix-music-login/login" admin;
assert lib.hasInfix "navidrome-admin.py" admin && lib.hasInfix "--nobanner" admin;
assert lib.hasInfix "matrix-navidrome-key.service" (managed "navidrome");
assert lib.hasInfix key (managed "navidrome") && lib.hasInfix key admin;
assert !lib.hasInfix "DevAutoCreateAdminPassword" (builtins.toJSON server.services.navidrome.settings);
assert lib.elem "music-gateway-admin.service" server.systemd.services.music-gateway.requires;
assert lib.elem "music-gateway-admin.service" server.systemd.services.music-gateway.after;
assert lib.hasInfix "LoadCredential=admin-user:/var/lib/music-gateway-admin/account" client;
assert !lib.hasInfix "matrix-music-login" client && !lib.hasInfix key client;
assert lib.all (users: !lib.hasInfix "admin-user:" (matrix "server" users).systemd.units."music-gateway.service".text)
  [ [ ] [ "only-this-listener" ] ];
assert nav.enable && !nav.openFirewall && nav.settings.MusicFolder == library;
assert nav.settings.Port == 4533 && nav.settings.Address == "127.0.0.1";
assert cfg.systemd.tmpfiles.settings.navidromeDirs.${library} == { };
assert lib.hasInfix "BindReadOnlyPaths=${library}" (service "navidrome");
assert lib.hasInfix "BindReadOnlyPaths=/var/lib/music-gateway-playlists:${library}/playlists" (service "navidrome");
assert lib.elem "music-gateway-playlists.service" cfg.systemd.services.navidrome.requires;
assert lib.elem "music-gateway-playlists.service" cfg.systemd.services.navidrome.after;
assert lib.hasInfix "User=navidrome" playlists && lib.hasInfix "ProtectSystem=strict" playlists;
assert lib.hasInfix "PathChanged=${library}/playlists" cfg.systemd.units."music-gateway-playlists.path".text;
assert !lib.any (p: lib.elem p [ 4533 4534 ]) cfg.networking.firewall.allowedTCPPorts;
assert lib.all (unit: lib.hasInfix "BindsTo=mnt-local\\x2dstorage\\x2dssd.mount" unit
  && lib.hasInfix "ConditionPathIsDirectory=${library}/Artists" unit)
  [ (service "navidrome") gateway worker ];
assert lib.hasInfix "User=music-gateway" gateway && lib.hasInfix "ProtectHome=true" gateway;
assert lib.hasInfix "ProtectSystem=strict" gateway && !lib.hasInfix "ReadWritePaths=${library}" gateway;
assert lib.hasInfix "User=owner" worker && lib.hasInfix "ReadWritePaths=${library}/Artists" worker;
assert lib.hasInfix "ProtectHome=tmpfs" worker && lib.hasInfix "StandardInput=socket" worker;
assert cfg.systemd.sockets.music-gateway-fetch.socketConfig.SocketMode == "0600";
assert cfg.services.tailscale.enable;
assert lib.hasInfix "tailscale serve --https=4534 http://127.0.0.1:4534" serve;
assert !lib.hasInfix "funnel" serve;
assert shortcut { } == "dms ipc call mediaPanel toggle";
assert shortcut { rmpc.host = "another"; } == "ghostty -e rmpc";
true
