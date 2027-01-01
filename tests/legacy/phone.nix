{ config, lib, hostName, ... }@args:
let
  vault = import ../../matrix/helpers/vault.nix {};
  private = import ../../matrix/helpers/private-settings.nix { inherit vault; };
  net = (import ../../matrix/helpers/network-helper.nix {}).forHost "logos";
  card = args.matrixPaths.cardRoot or private.cardRoot;
in {
  imports = [
    ../../matrix/system/machine.nix
    ../../matrix/system/tailscale.nix
    ../../matrix/system/ssh.nix
  ];
  networking.hostName = "logos";
  matrix.machine = {
    system = "android";
    architecture = "aarch64";
    access = "all";
    syncthing.music.path = "${card}/Music";
  };
  programs.tailscale.authKey = vault."key-tailscale".key;
  services.ssh.privateKey = vault."ssh-main".key;
  android.adb.trustedKeys = lib.concatMap (m: lib.optional (m.adbKey != null) m.adbKey)
    (lib.attrValues net.reachedBy ++ [ net.self ]);
  android.playstore.tokenFile = private.play.playToken;
  android.backup.repository = "${card}/Backup/Seraph";
  android.backup.passwordFile = "/data/adb/nixup/secrets/backup-password";
  android.secrets.backup-password.text = vault."service-backup-logos".key;
  assertions = [{ assertion = config.android.backup.passwordFile == config.android.secrets.backup-password.path; }];
  services.mpd.musicDirectory = "${card}/Music";
  home-manager.users.${vault.host-logos.user} = {
    imports = [
      ../../matrix/home/zsh
      ../../matrix/home/ssh
    ];
  };
}
