"""Request one diagnostic. All permissions and argument checks live on the host."""

import json
import os
import re
import shutil
import socket
import sys
import tempfile


HELP = """Usage: system-helper hosts
       system-helper read /absolute/host/path
       system-helper [--host NAME] COMMAND ...
       matrix build [NAME] --log
       matrix update [NAME] --log

Omit --host for this machine. Use only a name from 'system-helper hosts'.
Edit the selected checkout under /sandbox/Projects/Matrix/branches in matrix shell config.
Read the local host's ~/Matrix at /sandbox/Matrix (read-only), even when checking a peer.

Local files
  read PATH    Print the path of a private, read-only copy in the shell's /tmp.
    Use an absolute path to a regular file readable by the host user, including
    files on mounted devices under /run/user/UID/matrix-path-picker. No --host.
    Remove the copy after use. Files may contain sensitive data.

NixOS commands
  report    Show failed units, disk use and suggested commands to run yourself.
  journalctl [--user] [-b [0|-1|...]] [-k] [-u UNIT] [-p PRIORITY] [-n 1..1000]
             [--since 'YYYY-MM-DD HH:MM:SS'] [--until 'YYYY-MM-DD HH:MM:SS']
  journalctl --list-boots | --disk-usage
  systemctl [--user] --failed | list-jobs | list-timers | status UNIT
  systemd-analyze time | blame | critical-chain
  uptime | uname -r | free -h | ps | df -h | df -i | lsblk | findmnt
  du /absolute/directory | gdu /absolute/directory
  matrix build --log | matrix update --log

Read-only storage checks on this NixOS host or an allowed NixOS peer
  du [-xhd1] PATH    Count protected files one level down on the same filesystem.
    PATH can be /, /var/lib, /var/lib/docker, /var/lib/docker/containerd,
    /root, /opt or server-data (the host user's ~/Storage/Data/AppData/server).
    Other du paths and all gdu scans run with normal permissions.
  docker system df | docker system df -v
  docker ps -a --size | docker image ls -a | docker volume ls | docker builder du
  btrfs filesystem usage / | btrfs filesystem df /
  btrfs subvolume list / | btrfs subvolume list -s / | btrfs device stats /
  nix-store --gc --print-roots | nix-store --gc --print-dead
  nix-env --list-generations -p /nix/var/nix/profiles/system
  lsof +L1

Android commands over SSH: system-helper --host PHONE COMMAND ...
For an existing ADB connection: system-helper --host PHONE adb COMMAND ...
  uptime | uname -r | free -h | df -h | logcat | du /storage/emulated/0
  ls -l /dev/tun /dev/net/tun
  adb devices | adb get-state    Only the selected phone. USB needs adbSerial in its host note.

Android UI checks for phones listed in matrix.systemHelper.androidUi (SSH or existing ADB)
  launcher             Home activity, launcher versions, screen size and density for user 0
  omalauncher files    Locate configuration directories and OWL and layout/style files
  omalauncher log      Recent warnings and errors from Omalauncher's UID
  screenshot           Capture the visible display once. Prints a private temporary PNG path.
  Example: system-helper --host PHONE adb screenshot
Screenshots can contain private information. Keep them out of the checkout and shared logs.

Fixed Android root checks over either connection (the helper supplies su -c)
  sm list-disks | sm list-volumes all | sm list-volumes public
  blkid /dev/block/mmcblk0p1 | dmesg storage
  ip link show tailnet0 | ip -4 rule show | ip -4 route show table 5255 | ss -lnt
  nixup generation | nixup apply | nixup log UNIT
  UNIT: tailnet-routes, mpd, syncthing, syncthing-guard, syncthing-init
  Example: system-helper --host PHONE adb nixup log tailnet-routes
Use only an already authorized phone. No raw adb shell, su or sudo commands.

For a failed service, try system-helper systemctl --failed, then system-helper journalctl -b -u UNIT.
For a full disk, try system-helper df -h, system-helper du /var/lib and system-helper docker system df.
Run live repairs yourself in a separate terminal on the affected machine."""


def save_copy(stream, path, size):
    suffix = os.path.splitext(path)[1]
    if not re.fullmatch(r"\.[a-zA-Z0-9]{1,16}", suffix):
        suffix = ""
    with tempfile.NamedTemporaryFile(dir="/tmp", prefix="system-helper-", suffix=suffix,
                                     delete=False) as copy:
        try:
            shutil.copyfileobj(stream, copy)
            if copy.tell() != size:
                raise ValueError("Incomplete or changed host file.")
            copy.flush()
            os.fchmod(copy.fileno(), 0o400)
        except BaseException:
            os.unlink(copy.name)
            raise
    print(copy.name)
    return 0


def query(path, request):
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(90)
        connection.connect(path)
        connection.sendall(json.dumps(request).encode() + b"\n")
        with connection.makefile("rb") as stream:
            code, output = json.loads(stream.readline())
            if isinstance(request, str):
                if code:
                    raise ValueError(output)
                return save_copy(stream, request, output)
            if isinstance(output, int):
                if (code or request[1:] not in (["screenshot"], ["adb", "screenshot"])
                        or not 0 < output <= 16 * 1024 * 1024):
                    raise ValueError("Unexpected binary diagnostic.")
                data = stream.read(output)
                if len(data) != output or not data.startswith(b"\x89PNG\r\n\x1a\n"):
                    raise ValueError("Incomplete screenshot.")
                with tempfile.NamedTemporaryFile(dir="/tmp", prefix="system-helper-", suffix=".png",
                                                 delete=False) as image:
                    image.write(data)
                print(image.name)
                return 0
    sys.stdout.write(output)
    return code


def main(program, args):
    if program == "matrix-system-helper-local":
        # The fixed SSH destination can only ask its own local service.
        # Verify the destination even if several hosts share a host key.
        target, *words = json.loads(sys.stdin.buffer.readline(4097))
        if target != socket.gethostname():
            raise ValueError("Wrong destination for this diagnostic.")
        return query("/var/lib/matrix-system-helper/check.sock", ["", *words])

    if program == "matrix":
        args = ["matrix", *args]
    if args in ([], ["help"], ["--help"], ["-h"], ["matrix", "--help"]):
        print(HELP)
        return 0
    if args[0] == "read":
        if len(args) != 2 or not os.path.isabs(args[1]):
            raise ValueError("Usage: system-helper read /absolute/host/path")
        return query("/sandbox/.system-helper/read.sock", args[1])
    host = ""
    if args[0] == "--host" and len(args) >= 3:
        _, host, *args = args
    elif len(args) == 4 and args[:2] in (["matrix", "build"], ["matrix", "update"]) and args[3] == "--log":
        host = args.pop(2)
    return query("/sandbox/.system-helper/check.sock", [host, *args])


if __name__ == "__main__":
    try:
        sys.exit(main(os.path.basename(sys.argv[0]), sys.argv[1:]))
    except (OSError, ValueError, TypeError) as exc:
        sys.exit(f"system-helper: {exc}")
