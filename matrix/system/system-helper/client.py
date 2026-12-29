"""Request one diagnostic. All permissions and argument checks live on the host."""

import json
import os
import socket
import sys


HELP = """Usage: system-helper hosts
       system-helper [--host NAME] COMMAND ...
       matrix build [NAME] --log
       matrix update [NAME] --log

Omit --host for this machine. Use only a name from 'system-helper hosts'.
Read the local host's ~/Matrix at /sandbox/Matrix (read-only), even when checking a peer.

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
Android commands
  uptime | uname -r | free -h | df -h | logcat | du /storage/emulated/0

For a failed service, try system-helper systemctl --failed, then system-helper journalctl -b -u UNIT.
For a full disk, start with system-helper df -h, then try system-helper gdu /var.
Run any fixes yourself in a separate terminal on the affected machine."""


def query(path, request):
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(90)
        connection.connect(path)
        connection.sendall(json.dumps(request).encode() + b"\n")
        with connection.makefile("rb") as stream:
            code, output = json.load(stream)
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
