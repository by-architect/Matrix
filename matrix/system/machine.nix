# machine — what kind of machine this is: what it runs, its processor, its battery and its network, and what the
# other machines need to know of it: who it may reach, its Syncthing folders, its sync pairs and backups, its logs.
#
# How it works:
#   1. The host file sets matrix.machine. The flake reads it to pick how to build the machine, and the other
#      machines read it to treat this one right (a phone, a laptop on battery, one on mobile data):
#      matrix/helpers/machines.nix takes it straight out of the host file, without building this machine.
#      So it is written in plain values: no config, pkgs, lib or anything else the host file computes.
#   2. system: "nixos" (a NixOS machine), "android" (a phone, configured by Nixup) or "nix" (Nix on another
#      Linux, its user's Home Manager alone). architecture: its processor; with it the flake builds for
#      <architecture>-linux (x86_64-linux, aarch64-linux).
#   3. batteryExist, consumableNetwork and sync say when sync pairs, backups and Syncthing may run on it, and
#      from the other machines toward it: on battery not below sync.minBatteryPercent (nor at all with
#      sync.continueOnBattery = false). A laptop on a named hotspot follows the phone's network rules.
#   4. access: the machines this one may reach (matrix/helpers/network-helper.nix): "all", "none", or a list
#      of machines by name. A machine lets in only the machines that may reach it.
#   5. syncthing: its Syncthing folders, by id. A folder syncs between every machine that lists the same id,
#      each at its own path (matrix/home/syncthing).
#   6. sync.pairs and sync.backups: the rsync pairs and borg backups it runs; every machine's `matrix sync`
#      shows them (matrix/home/sync-backup-manager).
#   7. logs: its named logs and the journal logs it copies into files; `matrix log <name>` reads them on it
#      from every machine (matrix/system/matrix).
#   Paths in them are written out in full, so a host file gives them from its let (its home, from the vault).
#
# Use it:      import it in a host: imports = [ …/matrix/system/machine.nix ];   then matrix.machine = { … };
{ lib, ... }:
{
  options.matrix.machine = {
    system = lib.mkOption {
      type = lib.types.enum [ "nixos" "android" "nix" ];
      default = "nixos";
      description = ''
        What the machine runs: NixOS, Android (a phone, configured by Nixup), or Nix on another Linux.

        The flake builds it as nixosConfigurations, nixupConfigurations or
        homeConfigurations.<name> by it.
      '';
    };

    architecture = lib.mkOption {
      type = lib.types.enum [ "x86_64" "aarch64" "armv7l" "i686" ];
      default = "x86_64";
      description = ''
        The machine's processor: x86_64 (a PC), aarch64 (64-bit ARM: phones, Apple and ARM servers).

        The flake builds a NixOS or Nix machine for <architecture>-linux.
      '';
    };

    batteryExist = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether the machine runs on a battery (a laptop, a phone).";
    };

    consumableNetwork = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether the machine can be on mobile data (a phone, or a laptop on a phone's hotspot).

        With it, the sync options below control mobile data, Data Saver and hotspot use.
      '';
    };

    access = lib.mkOption {
      type = lib.types.either (lib.types.enum [ "all" "none" ]) (lib.types.listOf lib.types.str);
      default = "none";
      example = [ "mjolnir" ];
      description = ''
        The machines this one may reach: "all" (every machine), "none", or a list of machines by name.

        Reaching a machine is everything one machine starts toward another:
        logging in over SSH, its home in the file manager (/mnt/ssh-<name>),
        ssh-<name> and matrix build <name>, sync pairs, adb, matrix monitor and
        health. A machine lets in only the machines that may reach it.
        "all" logs in with the vault's ssh-main and joins the tailnet as you;
        any other machine logs in with ssh-<its name> (when the vault has
        it) and joins the tailnet as a guest, tagged tag:<its name>.
      '';
    };

    sudoReaders = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "laptop" ];
      description = ''
        Machines whose fingerprint readers may approve sudo here over SSH.

        Import matrix/system/fingerprint-sudo on both NixOS machines.
        Only trusted machines with access to this one can supply a reader.
        Run `matrix vault create-key fingerprint-sudo` on the reader before
        rebuilding this machine.
      '';
    };

    sync = {
      continueOnMobileData = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether sync pairs, backups and Syncthing run while it is on mobile data.";
      };
      pauseOnDataSaver = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Pause sync when Android's Data Saver is enabled, including on Wi-Fi.";
      };
      maxMobileSyncBytes = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        example = 1073741824;
        description = ''
          Largest pending rsync run or Syncthing folder change allowed on mobile data, in bytes.
          Larger transfers wait for an unmetered network. null removes the size limit.
        '';
      };
      hotspotHost = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "logos";
        description = ''
          Android host whose Data Saver and mobile sync rules to use on its Wi-Fi hotspot.
          The active Wi-Fi name must match the host name, ignoring case.
        '';
      };
      continueOnBattery = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether sync pairs and backups run while it is on battery.";
      };
      minBatteryPercent = lib.mkOption {
        type = lib.types.ints.between 0 100;
        default = 0;
        description = "Below this battery level, sync pairs and backups wait for the charger.";
      };

      pairs = lib.mkOption {
        type = lib.types.listOf (lib.types.attrsOf lib.types.anything);
        default = [ ];
        example = lib.literalExpression ''
          [
            {
              name = "laptop-pictures-to-server";
              source = { path = "/home/alice/Pictures"; };
              target = { host = "server"; path = "/home/bob/Pictures"; };
              interval = "1h";
            }
          ]
        '';
        description = ''
          The rsync pairs this machine runs: each copies a source folder or file to a target.

          source and target: { path; } on this machine, { host; path; } on
          another one (host: its name, hosts/<name>), which this one must
          be able to reach (access). interval: a systemd time span ("1h"),
          or "inotify:<fallback>" to copy as soon as files change. The rest
          (move, deleteTarget, requireMount, silent, ignore, …) is what
          services.sync-backup-manager.pairs describes, which checks each
          pair when this machine is built. Every machine's `matrix sync
          config` shows them.
        '';
      };

      backups = lib.mkOption {
        type = lib.types.listOf (lib.types.attrsOf lib.types.anything);
        default = [ ];
        description = ''
          The borg backups this machine runs: each archives source into the borg repository every interval.

          Old archives are pruned to keep. Every field:
          services.sync-backup-manager.backups, which checks each backup
          when this machine is built. Every machine's `matrix sync config`
          shows them.
        '';
      };
    };

    syncthing = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          path = lib.mkOption {
            type = lib.types.str;
            description = "Where this machine keeps the folder.";
          };
          ignore = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            example = [ "/**/.git" ];
            description = ''
              Patterns this machine leaves out of the folder, written to its `.stignore`.

              Always ignore .git in a folder that holds repositories: Syncthing
              copies it while two machines write to it and leaves conflict
              files inside, which corrupts the repository. Code moves by git.
              (?d) in front of a pattern lets Syncthing delete those ignored
              files when their folder is deleted on another machine; only for
              what can be fetched again (cloned reference repos).
            '';
          };
          requireMount = lib.mkOption {
            type = lib.types.str;
            default = "";
            example = "/mnt/local-storage";
            description = ''
              The drive the folder is on: a rebuild sets the folder up only while that drive is mounted.

              Without it, a rebuild with the drive away would make the folder
              on the root disk under the mount point, and Syncthing would read
              every file missing there as deleted, on every machine. The
              folder's .stfolder and .stignore stay on the drive, so a rebuild
              without it changes nothing.
            '';
          };
          fatDrive = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Whether the folder is on an exFAT or FAT drive, which keeps no permissions and rounds file times.

              Syncthing then ignores permissions there and takes times up to 2
              seconds apart as the same, so neither reads as a change at every
              scan.
            '';
          };
        };
      });
      default = { };
      example = lib.literalExpression ''{ claude = { path = "/home/alice/.claude/"; ignore = [ "/.credentials.json" ]; }; }'';
      description = ''
        This machine's Syncthing folders, by id.

        A folder syncs between every machine that lists the same id, each at
        its own path, when the two may reach each other both ways (access)
        and each has the other's device id. Each machine leaves out what its
        own ignore says.
      '';
    };

    logs = {
      logPaths = lib.mkOption {
        type = lib.types.listOf (lib.types.attrsOf lib.types.str);
        default = [ ];
        example = [ { name = "sync-backup"; path = "/home/alice/.local/share/matrix/laptop-sync_backup_logs.json"; } ];
        description = ''
          This machine's named logs: `matrix log <name>` reads the file at path on it, from every machine.

          Written out in full: the file is at exactly this path on this
          machine. services.matrix.logPaths takes this machine's own.
        '';
      };

      loggerTargets = lib.mkOption {
        type = lib.types.listOf (lib.types.attrsOf lib.types.str);
        default = [ ];
        example = [ { name = "login"; selector = "-t sshd"; path = "/home/alice/.local/share/matrix/laptop-login.json"; } ];
        description = ''
          Journal logs matrix-logger copies into files here: the lines selector picks (journalctl -t, -p or -u) go to path.

          Each one is readable as `matrix log <name>` from every machine.
          services.matrix.logger.targets takes this machine's own.
        '';
      };
    };
  };
}
