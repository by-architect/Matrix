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
      {
        boot.isContainer = true;
        system.stateVersion = "26.11";
        users.users.owner.isNormalUser = true;
        fileSystems.${disk} = {
          device = "/dev/disk/by-label/music";
          fsType = "ext4";
          options = [ "nofail" "x-systemd.automount" ];
        };
        services.music-gateway = { user = "owner"; requestUsers = [ "listener" ]; };
      }
    ];
  };
  cfg = system.config;
  nav = cfg.services.navidrome;
  service = name: cfg.systemd.units."${name}.service".text;
  gateway = service "music-gateway";
  worker = service "music-gateway-fetch@";
  serve = service "music-gateway-tailscale";
  shortcut = programs: (import ../modules/home-manager/desktop/main/commands.nix {
    inherit lib pkgs;
    config = { inherit programs; };
  })."Mod+Shift+U".command;
  errors = map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions);
in
assert lib.assertMsg (errors == [ ]) (builtins.toJSON errors);
assert nav.enable && !nav.openFirewall && nav.settings.MusicFolder == library;
assert nav.settings.Port == 4533 && nav.settings.Address == "127.0.0.1";
assert cfg.systemd.tmpfiles.settings.navidromeDirs.${library} == { };
assert lib.hasInfix "BindReadOnlyPaths=${library}" (service "navidrome");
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
