{ lib, ... }@args:
let
  vault = import ../../matrix/helpers/vault.nix {};
  user = vault.host-nebuchadnezzar.user;
  home = args.matrixPaths.home or "/home/${user}";
  homeOf = args.matrixPaths.homeOf or (name: "/home/${vault."host-${name}".user}");
  private = import ../../matrix/helpers/private-settings.nix { inherit vault; };
in {
  imports = [
    ../../matrix/system/machine.nix
    ../../matrix/system/tailscale.nix
    ../../matrix/system/matrix
    ../../modules/system/hardware/common/zram.nix
    ../../modules/system/apps/virt-manager
    ../../modules/system/apps/miracast
  ];
  networking.hostName = "nebuchadnezzar";
  matrix.machine = {
    access = "all";
    sync.hotspotHost = "logos";
    sync.pairs = [{
      name = "pictures";
      interval = "1h";
      source.path = "${home}/Pictures";
      target = { host = "mjolnir"; path = "${homeOf "mjolnir"}/Storage/Pictures"; };
    }];
    syncthing.documents.path = "${home}/Documents/";
    logs.logPaths = [{ name = "sync"; path = "${home}/.local/share/matrix/nebuchadnezzar-sync_backup_logs.json"; }];
    logs.loggerTargets = [{ name = "sample"; selector = "-t sample"; path = "${home}/sample"; }];
  };
  users.users.${user}.password = vault.host-nebuchadnezzar.password;
  programs.tailscale.authKey = vault."key-tailscale".key;
  programs.virt-manager.user = user;
  programs.miracast.user = user;
  programs.wifi.networks = vault.json "config-wifi" "networks";
  services.sudo.sets = vault.json "config-sudo_rules" "sets";
  services.matrix.cleanAbovePercent = 94;
  home-manager.users.${user} = {
    imports = [
      ../../modules/home-manager/apps/glab
    ];
    programs.home-manager.enable = true;
    programs.glab.token = vault."key-gitlab".key;
    home.homeDirectory = home;
    services.git-sync.repos = [
      { name = "Matrix"; url = "https://github.com/by-architect/Matrix"; branch = "main"; fastForwardOnly = true; path = "${home}/Matrix"; interval = "30min"; }
      { name = "Flutter"; url = private.services.extraGitUrl; }
    ];
  };
}
