# drive-owner — gives the main user ownership of external drives.
#
# How it works:
#   1. exFAT, FAT and NTFS drives store no owners, so it adds uid=<user> to
#      their mount options (this needs a fixed uid: users.users.<user>.uid
#      in the host).
#   2. Linux drives (ext4, btrfs, …) keep real owners, so a boot job waits for
#      the drive to mount and gives it to the user, once.
#   3. It can also give /mnt itself (not what is inside) to the user.
#
# Why: backups and syncs run as the user, so they must be able to write there.
#
# Use it:      import it in a host: imports = [ …/matrix/system/drive-owner ];
#              with its drives: services.drive-owner.drives = [ "/mnt/my-drive" ];
{ config, pkgs, lib, ... }:

let
  net = (import ../../helpers/network-helper.nix { }).forHost config.networking.hostName;   # every machine's address; net.self is this one
  cfg = config.services.drive-owner;
  user = net.self.user;
  uid = config.users.users.${user}.uid;
  gid = config.users.groups.users.gid;

  # File systems that cannot store an owner per file.
  noOwnerTypes = [ "exfat" "vfat" "msdos" "ntfs" "ntfs3" ];
  fsTypeOf = drive: config.fileSystems.${drive}.fsType or "";
  noOwners = drive: builtins.elem (fsTypeOf drive) noOwnerTypes;

  # "/mnt/local-storage" -> "matrix-mnt-local-storage-owner"
  unitName = drive:
    "matrix-${lib.replaceStrings [ "/" ] [ "-" ] (lib.removePrefix "/" drive)}-owner";
in
{
  options.services.drive-owner = {
    drives = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "/mnt/local-storage" ];
      description = ''
        Mount points to give to the main user.

        Each must be a drive listed in fileSystems (usually by
        /etc/nixos/hardware-configuration.nix). Only whole drives nothing
        else claims — never a Nextcloud data drive or an sshfs mount.
      '';
    };

    umask = lib.mkOption {
      type = lib.types.str;
      default = "022";
      description = ''
        File permissions on exFAT/FAT/NTFS drives, as a umask.

        For example 022: the user may write, everyone may read; 077: only the
        user.
      '';
    };

    ownMountRoot = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Make /mnt itself belong to the user (not what is inside).";
    };
  };

  config = {
    # A drive listed here must already be in fileSystems (usually from
    # hardware-configuration.nix); otherwise NixOS stops with "fileSystems.
    # <drive>.fsType ... has no value defined".
    assertions =
      map
        (drive: {
          assertion = !(noOwners drive) || uid != null;
          message = ''
            services.drive-owner: ${drive} is ${fsTypeOf drive}, which
            stores no owners, so the owner goes into its mount options — and
            that needs a fixed user id. Set users.users.<user>.uid in the host (see `id -u`).
          '';
        })
        cfg.drives;

    # exFAT/FAT/NTFS: the owner is a mount option. Added after the options
    # from hardware-configuration.nix, and the kernel keeps the last uid=/gid=
    # it reads, so these win.
    fileSystems = lib.genAttrs cfg.drives (drive: {
      options = lib.mkIf (noOwners drive && uid != null)
        (lib.mkAfter [ "uid=${toString uid}" "gid=${toString gid}" "umask=${cfg.umask}" ]);
    });

    systemd.tmpfiles.rules = lib.optionals cfg.ownMountRoot [
      "d /mnt 0755 ${user} users -"
    ];

    # Linux file systems: a one-time recursive chown once the drive mounts.
    systemd.services = lib.listToAttrs (map
      (drive: {
        name = unitName drive;
        value = {
          description = "Give ${user} ownership of ${drive}";
          wantedBy = [ "multi-user.target" ];
          # Wait for the mount: a tmpfiles rule cannot, and chowning the empty
          # folder under an unmounted drive would change the wrong thing.
          unitConfig.RequiresMountsFor = drive;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          path = with pkgs; [ coreutils util-linux ];
          script = ''
            if ! mountpoint -q ${lib.escapeShellArg drive}; then
              echo "${drive} is not mounted; refusing to chown the bare mountpoint"
              exit 0
            fi

            # A full chown of a big drive is slow, so only once: after the
            # first full pass the top folder belongs to the user.
            if [ "$(stat -c %U ${lib.escapeShellArg drive})" = "${user}" ]; then
              exit 0
            fi

            echo "taking ownership of ${drive} for ${user}..."
            chown -R ${user}:users ${lib.escapeShellArg drive}
          '';
        };
      })
      (builtins.filter (drive: !(noOwners drive)) cfg.drives));
  };
}
