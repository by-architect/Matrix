"""Copy the local Storage Manager library and prepare its SSD mount for the next build.

Run with NX_VAULT_TOOL="$PWD/scripts/music-ssd.py" nx-vault MOUNT [--apply].
The default is a preview. Rerun an interrupted copy with the same arguments.
"""
import argparse
import json
import os
from pathlib import Path
import re
import runpy
import socket
import subprocess
import sys

SCRIPT = Path(__file__).resolve()
REPO = SCRIPT.parents[1] if SCRIPT.parent.name == "scripts" else Path.home() / "Matrix"
SOURCE = Path("/mnt/local-storage/Storage/Voice/Music")
SSD = "/mnt/local-storage-ssd"
LIBRARY = SSD + "/Musics"
STORAGE = "matrix/home/storage-manager"
AUTO = "matrix/system/drive-automount"
DRIVE_MODULES = (AUTO, "matrix/system/drive-owner", "matrix/system/drive-recover")
NTFS_UUID = r"[0-9a-fA-F]{16}"
EXT4_UUID = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"


def previous_mount(partition, uuid, current, from_ntfs=None):
    """Only retire a single, unambiguous fstab entry for the mounted SSD."""
    # A reformat changes the filesystem UUID. Read the original fstab source
    # literally because findmnt --evaluate returns null for a missing UUID.
    flags = [] if from_ntfs else ["--evaluate"]
    entries = json.loads(output("findmnt", "--fstab", *flags, "--list", "--json",
                                "-o", "SOURCE,TARGET,FSTYPE"))["filesystems"]
    if from_ntfs:
        old, partuuid = from_ntfs
        if (not re.fullmatch(EXT4_UUID, uuid) or not re.fullmatch(NTFS_UUID, old)
                or not partuuid or output("lsblk", "-dnro", "PARTUUID", partition) != partuuid):
            raise ValueError("Expected ext4 on the original partition. Check the saved NTFS UUID and PARTUUID.")
        if Path("/dev/disk/by-uuid", old).exists():
            raise ValueError("The old NTFS volume is still present. Check the selected SSD.")
    matches = []
    for entry in entries:
        source, target = entry["source"] or "", entry["target"]
        if from_ntfs and source in ("UUID=" + old, "/dev/disk/by-uuid/" + old):
            if entry["fstype"] not in ("ntfs", "ntfs3", "ntfs-3g"):
                raise ValueError("The old mount does not specify NTFS.")
            matches.append(target)
            continue
        if source.startswith("/dev/"):
            source = os.path.realpath(source)
        if source in (partition, "UUID=" + uuid):
            if from_ntfs:
                raise ValueError("The partition already has a separate mount. Check findmnt --fstab.")
            matches.append(target)
        elif target in (current, SSD):
            raise ValueError("Another filesystem claims one of the SSD mount points.")
    if not matches and not from_ntfs:
        return None
    if (matches != [current] or current == "/mnt/local-storage"
            or not re.fullmatch(r"/mnt/[A-Za-z0-9][A-Za-z0-9._-]*", current)):
        raise ValueError("The SSD has an unexpected or duplicate fstab entry. Check findmnt --fstab.")
    return current


def update_options(doc, module, group, changes):
    """Edit individual JSONC values, retaining adjacent comments and other settings."""
    start = doc.members(doc.modules())[module][1]
    for key in ("options", "services", *group):
        start = doc.members(start)[key][1]
    fields = doc.members(start)
    edits = []
    missing = {}
    for name, value in changes.items():
        raw = json.dumps(value, ensure_ascii=False)
        if name in fields:
            _, first, last = fields[name]
            edits.append((first, last, raw))
        else:
            missing[name] = raw
    if missing:
        edits.append(doc.insert(start, 4 + len(group), missing, fields))
    text = doc.text
    for first, last, raw in sorted(edits, reverse=True):
        text = text[:first] + raw + text[last:]
    return type(doc)(text)


def configure(vault, doc, uuid, uid, gid, previous=None):
    fs_type = "ext4" if re.fullmatch(EXT4_UUID, uuid) else "ntfs3"
    if fs_type == "ntfs3" and not re.fullmatch(NTFS_UUID, uuid):
        raise ValueError("Expected an NTFS or ext4 volume UUID.")
    modules = doc.data["modules"]
    if doc.data.get("version") != 2 or not modules.get(STORAGE, {}).get("enabled"):
        raise ValueError("Expected a migrated host with Storage Manager enabled.")
    music = modules[STORAGE]["options"]["services"]["storage-manager"]["music"]
    changes = {"artistsPath": LIBRARY + "/Artists", "playlistsPath": LIBRARY + "/playlists"}
    for key, suffix in (("artistsPath", "Artists"), ("playlistsPath", "playlists")):
        if music.get(key) not in (None, "", str(SOURCE / suffix), changes[key]):
            raise ValueError(f"Review storage-manager.music.{key} before changing the library.")
    paths = music.get("libraryPaths")
    if paths is not None:
        changes["libraryPaths"] = [
            str(Path(LIBRARY) / Path(p).relative_to(SOURCE)) if Path(p).is_relative_to(SOURCE) else p
            for p in paths
        ]
    doc = update_options(doc, STORAGE, ("storage-manager", "music"), changes)

    source = doc.data["hostNix"]
    device = "/dev/disk/by-uuid/" + uuid
    if SSD in source or uuid.lower() in source.lower():
        if f'fileSystems."{SSD}"' in source and f'device = "{device}";' in source:
            return doc
        raise ValueError("An existing mount needs review in main/host.")
    if previous == SSD:
        raise ValueError("The SSD is already configured at the destination. Review main/host.")
    if not source.rstrip().endswith("}"):
        raise ValueError("Expected main/host to end in a Nix attribute set.")

    # A null drive list may inherit other disks from main/host. Preserve it.
    options = ["nofail", "x-systemd.device-timeout=15s"]
    if fs_type == "ntfs3":
        options.extend([f"uid={uid}", f"gid={gid}", "umask=022"])
    automount = False
    for path in DRIVE_MODULES:
        spec = modules.get(path, {})
        service = path.split("/")[-1]
        drives = spec.get("options", {}).get("services", {}).get(service, {}).get("drives")
        if not spec.get("enabled") or drives is None:
            continue
        if path == AUTO:
            automount = True
        elif previous not in drives:
            continue
        updated = [drive for drive in drives if drive != previous]
        if SSD not in updated:
            updated.append(SSD)
        if updated != drives:
            doc = update_options(doc, path, (service,), {"drives": updated})
    if not automount:
        options.extend(["x-systemd.automount", "x-systemd.idle-timeout=2min"])
    # NixOS filters disabled filesystems before generating fstab. Leave the
    # original hardware declaration intact for older system generations.
    mount = f'\n  fileSystems."{previous}".enable = false;\n' if previous else ""
    mount += f'''
  fileSystems."{SSD}" = {{
    device = "{device}";
    fsType = "{fs_type}";
    options = [ {" ".join(map(json.dumps, options))} ];
  }};
'''
    return vault.apply_host_nix(doc, source.rstrip()[:-1].rstrip() + "\n" + mount + "}\n")


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def check_disks(mount, repair_copy=False):
    # Access the source before checking for the real filesystem behind autofs.
    if not (SOURCE / "Artists").is_dir() or not any((SOURCE / "Artists").iterdir()):
        raise ValueError("No populated Artists directory on the source.")
    if output("findmnt", "-rn", "-t", "noautofs", "-o", "TARGET", "-T", str(SOURCE)) != "/mnt/local-storage":
        raise ValueError("The source library is not on /mnt/local-storage.")
    os.chdir(mount)  # Pin the target mount throughout the copy.
    fs_type = output("findmnt", "-rn", "-t", "noautofs", "-o", "FSTYPE", "-M", str(Path.cwd()))
    if fs_type not in ("ntfs3", "ext4"):
        raise ValueError("Expected the mounted NTFS or ext4 SSD.")
    device = output("findmnt", "-rn", "-t", "noautofs", "-o", "SOURCE", "-M", str(Path.cwd()))
    size = int(output("lsblk", "-bdnro", "SIZE", device))
    if not 232 * 2**30 < size < 234 * 2**30 or SOURCE.stat().st_dev == os.stat(".").st_dev:
        raise ValueError("Expected a separate 233 GiB target partition.")
    uuid = output("lsblk", "-dnro", "UUID", device)
    pattern = EXT4_UUID if fs_type == "ext4" else NTFS_UUID
    if not re.fullmatch(pattern, uuid) or not os.path.samefile(device, "/dev/disk/by-uuid/" + uuid):
        raise ValueError("Could not identify the SSD by UUID.")
    target = Path("Musics")
    if target.is_symlink() or (target.exists() and (not target.is_dir() or target.is_mount())):
        raise ValueError("Expected a regular Musics directory on the SSD.")
    allowed = {target}
    if fs_type == "ext4":
        allowed.add(Path("lost+found"))
        if target.exists() and not os.access(target, os.W_OK):
            raise ValueError("The ext4 Musics folder must be writable by the Matrix user.")
    if repair_copy:
        if not target.is_dir():
            raise ValueError("No partial Musics copy found on this SSD.")
    elif any(p not in allowed for p in Path(".").iterdir()):
        raise ValueError("Expected an empty SSD or an earlier Musics copy.")
    return uuid, device


def copy_music(repair_copy, ext4=False):
    # Lost writes can leave an apparently complete file with the right size
    # and timestamp. Only an explicit recovery may replace such files.
    if ext4 and not Path("Musics").exists():
        subprocess.run(["sudo", "install", "-d", "-m", "0755", "-o", str(os.getuid()),
                        "-g", str(os.getgid()), "./Musics"], check=True)
    prefix = [] if ext4 or os.access(".", os.W_OK) else ["sudo"]
    policy = "--checksum" if repair_copy else "--ignore-existing"
    subprocess.run([*prefix, "rsync", "-rt", policy, "--info=progress2",
                    "--", str(SOURCE) + "/", "./Musics/"], check=True)
    subprocess.run([*prefix, "sync", "-f", "./Musics"], check=True)
    print("Checking every file against the original library...", flush=True)
    subprocess.run([*prefix, "diff", "-qr", "--no-dereference", "--", str(SOURCE), "./Musics"], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mount", type=Path, help="Current mount point of the empty SSD")
    parser.add_argument("--apply", action="store_true", help="Copy, verify and save the host settings")
    parser.add_argument("--repair-copy", action="store_true",
                        help="After filesystem repair, checksum the partial copy and replace differing files")
    parser.add_argument("--from-ntfs", nargs=2, metavar=("OLD_UUID", "PARTUUID"),
                        help="Use an already reformatted ext4 partition. Supply both IDs recorded before formatting.")
    args = parser.parse_args()
    if socket.gethostname() != "mjolnir" or os.geteuid() == 0:
        raise ValueError("Run this on mjolnir as its regular Matrix user.")
    uuid, partition = check_disks(args.mount, args.repair_copy)
    migration = runpy.run_path(str(REPO / "scripts/migrate-hosts.py"))
    os.environ["NIX_PATH"] = "nixpkgs=" + str(migration["resolve_nixpkgs"](REPO))
    vault = migration["load_vault"](REPO)
    try:
        opened = vault.primary("config")[3]
        _, found = vault.named_items(opened, "host-mjolnir")
        if len(found) != 1:
            raise ValueError("Expected one mjolnir host note.")
        item_id, item = found[0]
        vault.check_note(item_id, item)
        doc = vault.host_document(item, {})
        if doc.data["user"]["name"] != output("id", "-un"):
            raise ValueError("Run as mjolnir's configured Matrix user.")
        previous = previous_mount(partition, uuid, str(Path.cwd()), args.from_ntfs)
        if args.repair_copy and not previous:
            raise ValueError("Recovery needs the SSD mounted at its original fstab location.")
        changed = configure(vault, doc, uuid, os.getuid(), os.getgid(), previous)
        if changed.text == doc.text:
            print("The SSD settings are already saved.")
            return
        active = json.loads(output("sm", "music", "--help", "--json"))
        paths = {p["name"]: p["path"] for p in active["paths"]}
        if paths["install to"] != str(SOURCE / "Artists") or paths.get("playlists") not in (
                None, "", str(SOURCE / "playlists")):
            raise ValueError("The running Storage Manager uses a different library. Check sm music -h.")
        vault.check_host(changed.data)
        edited = {path: spec for path, spec in changed.data["modules"].items()
                  if path == STORAGE or spec != doc.data["modules"][path]}
        vault.config_options(REPO, "mjolnir", machine=changed.data["machine"], check=edited)
        if previous:
            print(f"At activation, replace the persistent mount at {previous} with {SSD}.")
        if args.repair_copy:
            print("Checksum the partial copy and replace differing files under Musics with the originals.")
        print(f"Copy {SOURCE}/ to {Path.cwd()}/Musics/ and use {LIBRARY} after activation.", flush=True)
        if not args.apply:
            print("Preview only. Repeat with --apply to copy and save.")
            return
        copy_music(args.repair_copy, ext4=bool(re.fullmatch(EXT4_UUID, uuid)))
        if check_disks(".", args.repair_copy) != (uuid, partition):
            raise ValueError("SSD identity changed during verification. Host settings unchanged.")
        # A large copy can outlive the login. Keep the original revision for
        # save_config's concurrency check, even when renewing the session.
        server, entry, device, _, token, key = vault.primary("config")
        vault.save_config(server, entry, device, token, key, item_id, item, changed)
        print("Verified the copy and saved mjolnir's settings. Originals are intact.")
    except vault.Failure as error:
        raise ValueError(str(error)) from None


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"music-ssd: {error}")
