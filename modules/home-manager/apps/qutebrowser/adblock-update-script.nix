# adblock-update-script — `matrix-adblock-update`: has the running qutebrowser
# download its adblock lists again when they need it. The systemd user timer
# qutebrowser-adblock-update runs it every 10 minutes (adblock.nix).
#
# Returns the program text; adblock.nix builds it with writePython3Bin, which
# runs flake8 over it at build time. Written without the two sequences a Nix
# '' string treats specially, so nothing here is escaped.
#
# dataDir: qutebrowser's data folder. updateDays: how old the lists may get.
# listsHash: changes whenever the configured lists do; the qutebrowser plugin
# writes down the one of the lists qutebrowser read (adblock-plugin/).
{ dataDir, updateDays, listsHash }:

''
"""matrix-adblock-update: has the running qutebrowser download its adblock
lists again when there are none yet, when they are old, or when the
configured lists changed.

It sends :adblock-update to qutebrowser's own command socket, so it never
starts a qutebrowser: with none running it does nothing. It asks at most once
an hour, so an offline machine is not asked again and again.

Which lists qutebrowser read last, its plugin writes into
matrix-adblock-lists.json once it read them all: a qutebrowser still running
with the lists from before a rebuild downloads those, and they do not count.
"""

import getpass
import hashlib
import json
import os
import socket
import sys
import time
from pathlib import Path

DATA_DIR = Path("${dataDir}")
MAX_AGE_DAYS = ${toString updateDays}
LISTS = "${listsHash}"
RETRY_SECONDS = 3600

CACHE = DATA_DIR / "adblock-cache.dat"
STAMP = DATA_DIR / "matrix-adblock-update.json"
READ = DATA_DIR / "matrix-adblock-lists.json"


def command_socket():
    """Where qutebrowser takes commands (qutebrowser/misc/ipc.py)."""
    runtime = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    name = "ipc-" + hashlib.md5(getpass.getuser().encode()).hexdigest()
    return os.path.join(runtime, "qutebrowser", name)


def load(path):
    """A JSON object from a file, or {}."""
    try:
        data = json.loads(path.read_text())
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def reason(now):
    """Why the lists need downloading, or None."""
    try:
        age = now - CACHE.stat().st_mtime
    except OSError:
        return "there are none yet"
    if age > MAX_AGE_DAYS * 86400:
        return f"they are {age / 86400:.0f} days old"
    if load(READ).get("lists") != LISTS:
        return "the configured lists were not read yet"
    return None


def main():
    now = time.time()
    stamp = load(STAMP)
    why = reason(now)
    asked = stamp.get("asked")
    if not isinstance(asked, (int, float)):
        asked = 0
    if why is None or now - asked < RETRY_SECONDS:
        return 0
    message = {
        "args": [":adblock-update"],
        "target_arg": None,
        "protocol_version": 1,
        "cwd": str(DATA_DIR),
    }
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(5)
            sock.connect(command_socket())
            sock.sendall((json.dumps(message) + "\n").encode())
    except OSError:
        return 0  # no qutebrowser running
    STAMP.write_text(json.dumps({"asked": now}) + "\n")
    print(f"Asked qutebrowser to update its adblock lists: {why}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
''
