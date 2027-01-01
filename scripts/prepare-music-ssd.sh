#!/usr/bin/env bash
# Run manually on mjolnir. Only the first run may format the NTFS partition.
set -euo pipefail

fail() { printf 'music-ssd: %s\n' "$*" >&2; exit 1; }
here=$(dirname "$(realpath "$0")")
if [[ ${1:-} == --on-mjolnir ]]; then
    shift
    [[ $# == 1 && $1 =~ ^/mnt/[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || fail "Pass the current SSD mount point."
    # Keep stdin attached to the terminal for sudo and the erase prompt.
    # Only these two public scripts travel with the SSH command.
    bundle=$(tar -C "$here" -cf - prepare-music-ssd.sh music-ssd.py | base64 -w0)
    exec ssh -t mjolnir "bash -c '
        set -euo pipefail
        work=\$(mktemp -d /tmp/matrix-music.XXXXXXXXXX)
        cleanup() {
            rm -f -- \"\$work/prepare-music-ssd.sh\" \"\$work/music-ssd.py\"
            rmdir -- \"\$work\"
        }
        trap cleanup EXIT
        trap \"exit 1\" HUP INT TERM
        printf %s $bundle | base64 -d | tar -C \"\$work\" -xf -
        bash \"\$work/prepare-music-ssd.sh\" $1
    '"
fi
[[ $# == 1 && $1 =~ ^/mnt/[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || fail "Pass the current SSD mount point."
mnt=$1
[[ $(uname -n) == mjolnir && $EUID != 0 ]] || fail "Run as the regular user on mjolnir."
[[ $mnt != /mnt/local-storage && $mnt != /mnt/local-storage-ssd && -d $mnt && ! -L $mnt ]] ||
    fail "Expected the original SSD mount directory."
tool="$here/music-ssd.py"
grep -q -- '--from-ntfs' "$tool" || fail "Copy the latest music-ssd.py beside this script."
for cmd in nx-vault sm rsync diff lsblk findmnt mountpoint; do
    command -v "$cmd" >/dev/null || fail "Missing $cmd."
done

src=/mnt/local-storage/Storage/Voice/Music
[[ -d $src/Artists && $(findmnt -rn -t noautofs -T "$src" -o TARGET) == /mnt/local-storage ]] ||
    fail "Original music disk unavailable."
[[ -n $(find "$src/Artists" -type f -size +0c -print -quit) ]] || fail "No original tracks found."
# Read the old UUID literally. It stops resolving after mkfs.
spec=$(findmnt --fstab -rn -M "$mnt" -o SOURCE,FSTYPE)
[[ $spec =~ ^(UUID=|/dev/disk/by-uuid/)([0-9A-Fa-f]{16})[[:space:]]ntfs(3|-3g)?$ ]] ||
    fail "Expected one NTFS entry by UUID in fstab."
old=${BASH_REMATCH[2]}
original=/dev/disk/by-uuid/$old
state="${XDG_STATE_HOME:-$HOME/.local/state}/matrix/music-ssd"
( umask 077; mkdir -p "$state" )
record="$state/$old"
guid='^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'
if [[ -f $record ]]; then
    read -r part new < "$record"
else
    [[ -b $original ]] || fail "The configured NTFS SSD is missing."
    part=$(lsblk -dnro PARTUUID "$original")
    new=$(cat /proc/sys/kernel/random/uuid)
fi
[[ $part =~ $guid && $new =~ $guid ]] || fail "Expected a GPT partition ID and an ext4 UUID."
dev=/dev/disk/by-partuuid/$part

check_partition() {
    local size source source_disk target_disk
    [[ -b $dev && $(lsblk -dnro TYPE "$dev") == part ]] || fail "SSD partition unavailable."
    size=$(lsblk -bdnro SIZE "$dev")
    (( size > 232 * 1024**3 && size < 234 * 1024**3 )) || fail "Unexpected SSD capacity."
    [[ $(lsblk -dnro PARTUUID "$dev") == "$part" ]] || fail "Partition ID changed."
    [[ -d $src/Artists && $(findmnt -rn -t noautofs -T "$src" -o TARGET) == /mnt/local-storage ]] ||
        fail "Original music disk unavailable."
    source=$(findmnt -rn -t noautofs -T "$src" -o SOURCE)
    source_disk=$(lsblk -dnro PKNAME "$source")
    target_disk=$(lsblk -dnro PKNAME "$dev")
    [[ -n $source_disk && -n $target_disk && $source_disk != "$target_disk" ]] ||
        fail "Expected the original library and SSD on separate disks."
}

check_original() {
    local mounts
    check_partition
    [[ $original -ef $dev && $(lsblk -dnro FSTYPE,UUID "$dev") == "ntfs $old" ]] ||
        fail "The original NTFS identity changed."
    [[ $(sudo blkid -p -o value -s UUID "$dev") == "$old" ]] || fail "NTFS UUID verification failed."
    mounts=$(lsblk -dnro MOUNTPOINTS "$dev")
    [[ -z $mounts ]] || fail "The NTFS partition must be unmounted."
    if mountpoint -q "$mnt"; then fail "Old mount point is busy."; fi
}

check_partition
if [[ -b $original ]]; then
    check_original
    command -v udevadm >/dev/null || fail "Missing udevadm."
    # A host with no ext filesystems may not have e2fsprogs in its profile.
    # Keep the mkfs.ext4 name (a link to mke2fs) and pass sudo the full path.
    if ! formatter=$(type -P mkfs.ext4); then
        printf 'Getting mkfs.ext4 from nixpkgs for this run...\n'
        package=$(nix build --no-link --print-out-paths nixpkgs#e2fsprogs.bin) ||
            fail "Could not obtain e2fsprogs from Nix. No formatting attempted."
        formatter="$package/bin/mkfs.ext4"
    fi
    [[ $formatter == /* && -x $formatter && -f $formatter ]] ||
        fail "Could not locate an executable mkfs.ext4. No formatting attempted."
    printf 'Testing 2 GiB of reads on the SSD before formatting...\n'
    sudo dd if="$dev" of=/dev/null bs=4M count=512 iflag=direct status=progress
    check_original
    lsblk -o NAME,SIZE,FSTYPE,UUID,PARTUUID,MOUNTPOINTS "$dev"
    printf 'Formatting %s as ext4 erases ALL files on this NTFS partition, including the partial music copy.\n' "$dev"
    printf 'Check the original library at %s and any other backups before continuing.\n' "$src"
    read -r -p "Type ERASE $old to continue: " answer </dev/tty
    [[ $answer == "ERASE $old" ]] || fail "Cancelled before formatting."
    if [[ ! -f $record ]]; then
        ( set -C; printf '%s %s\n' "$part" "$new" > "$record" )
    fi
    check_original
    sudo "$formatter" -m 1 -L MusicSSD -U "$new" "$dev"
    sudo udevadm settle
fi

# Never format an ext4 volume on retry. Match both saved IDs before mounting.
check_partition
[[ -f $record && /dev/disk/by-uuid/$new -ef $dev && $(lsblk -dnro FSTYPE "$dev") == ext4 ]] ||
    fail "Expected the recorded ext4 volume. Check the SSD before retrying."
mounts=$(lsblk -dnro MOUNTPOINTS "$dev")
if [[ -z $mounts ]]; then
    if mountpoint -q "$mnt"; then fail "Another volume occupies the mount point."; fi
    sudo mount -t ext4 "$dev" "$mnt"
elif [[ $mounts != "$mnt" ]]; then
    fail "The SSD is mounted elsewhere."
fi
[[ $(findmnt -rn -M "$mnt" -o UUID) == "$new" ]] || fail "Unexpected mounted filesystem."
export NX_VAULT_TOOL="$tool"
nx-vault "$mnt" --from-ntfs "$old" "$part"
systemctl --user stop matrix-storage-manager-music-lists.timer matrix-storage-manager-music-room.service
while systemctl --user is-active --quiet matrix-storage-manager-music-lists.service; do sleep 10; done
nx-vault "$mnt" --from-ntfs "$old" "$part" --apply
printf 'Review the saved settings. When ready, run sudo umount %q && matrix build\n' "$mnt"
