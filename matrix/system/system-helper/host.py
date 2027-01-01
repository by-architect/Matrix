"""One request per systemd socket connection. Never interpret a command line."""

from collections import deque
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import socket
import subprocess
import sys


FIXED = {
    ("uptime",): ["uptime"],
    ("uname", "-r"): ["uname", "-r"],
    ("free", "-h"): ["free", "-h"],
    ("ps",): ["ps", "-eo", "pid,stat,pcpu,pmem,comm", "--sort=-pcpu"],
    ("df", "-h"): ["df", "-hl"],
    ("df", "-i"): ["df", "-il"],
    ("lsblk",): ["lsblk", "-o", "NAME,TYPE,SIZE,FSTYPE,FSUSE%,MOUNTPOINTS"],
    # Reading filesystem sizes here would also query network mounts.
    ("findmnt",): ["findmnt", "-o", "TARGET,FSTYPE"],
    ("journalctl", "--list-boots"): ["journalctl", "--no-pager", "--list-boots"],
    ("journalctl", "--disk-usage"): ["journalctl", "--no-pager", "--disk-usage"],
    ("matrix", "build", "--log"): ["matrix", "build", "--log"],
    ("matrix", "update", "--log"): ["matrix", "update", "--log"],
}

# Each worker accepts only these complete requests, including from a
# caller that bypasses the front end. No arbitrary path reaches a worker.
SERVER_DATA = "/Storage/Data/AppData/server"
STORAGE = {
    "du": (
        ("du", "/"), ("du", "/var/lib"), ("du", "/var/lib/docker"),
        ("du", "/var/lib/docker/containerd"), ("du", "server-data"),
        ("du", "/root"), ("du", "/opt"),
    ),
    "docker": (
        ("docker", "system", "df"), ("docker", "system", "df", "-v"),
        ("docker", "ps", "-a", "--size"), ("docker", "image", "ls", "-a"),
        ("docker", "volume", "ls"), ("docker", "builder", "du"),
    ),
    "btrfs": (
        ("btrfs", "filesystem", "usage", "/"), ("btrfs", "filesystem", "df", "/"),
        ("btrfs", "subvolume", "list", "/"), ("btrfs", "subvolume", "list", "-s", "/"),
        ("btrfs", "device", "stats", "/"),
    ),
    "nix": (
        ("nix-store", "--gc", "--print-roots"), ("nix-store", "--gc", "--print-dead"),
        ("nix-env", "--list-generations", "-p", "/nix/var/nix/profiles/system"),
    ),
    "lsof": (("lsof", "+L1"),),
}

# Nixup phones have no systemd or remote helper. Only literal, complete
# commands go to their login shell, with no substitutions from the request.
ANDROID = {
    ("uptime",): "/system/bin/uptime",
    ("uname", "-r"): "/system/bin/uname -r",
    ("free", "-h"): "/system/bin/free -h",
    ("df", "-h"): "/system/bin/df -h",
    ("logcat",): "/system/bin/logcat -d -t 200 '*:E'",
    ("du", "/storage/emulated/0"): "/system/bin/du -h -d 1 /storage/emulated/0",
    ("ls", "-l", "/dev/tun", "/dev/net/tun"): "/system/bin/ls -l /dev/tun /dev/net/tun",
}

# Both transports use the same fixed commands. Privilege belongs to one
# specific read on the phone. Never accept shell text, paths or flags here.
ANDROID_ROOT = {
    ("sm", "list-disks"): "/system/bin/sm list-disks",
    ("sm", "list-volumes", "all"): "/system/bin/sm list-volumes all",
    ("sm", "list-volumes", "public"): "/system/bin/sm list-volumes public",
    ("blkid", "/dev/block/mmcblk0p1"): "/system/bin/blkid /dev/block/mmcblk0p1",
    ("dmesg", "storage"): (
        "set -o pipefail; /system/bin/dmesg | /system/bin/grep -iE 'mmcblk|mmc[0-9]|exfat|fat-fs|I/O error'"
        " | /system/bin/tail -n 80"
    ),
    ("ip", "link", "show", "tailnet0"): "/system/bin/ip link show tailnet0",
    ("ip", "-4", "rule", "show"): "/system/bin/ip -4 rule show",
    ("ip", "-4", "route", "show", "table", "5255"): "/system/bin/ip -4 route show table 5255",
    ("ss", "-lnt"): "/system/bin/ss -lnt",
    ("nixup", "generation"): "/system/bin/cat /data/adb/nixup/generations/last",
    ("nixup", "apply"): (
        "set -o pipefail; /system/bin/grep -aE 'FAILED:|Generation [0-9]+' /data/adb/nixup/apply.log"
        " | /system/bin/tail -n 10"
    ),
    **{("nixup", "log", unit): f"/system/bin/tail -n 350 /data/adb/nixup/units/{unit}/log"
       for unit in ("tailnet-routes", "mpd", "syncthing", "syncthing-guard", "syncthing-init")},
}
ANDROID.update({words: "su -c " + shlex.quote(command) for words, command in ANDROID_ROOT.items()})

# Separate opt-in on the computer running this service. These fixed reads
# take no package, filename, display, PID or shell arguments from the caller.
SCREENSHOT = ("screenshot",)
SCREENSHOT_LIMIT = 16 * 1024 * 1024
ANDROID_UI = {
    SCREENSHOT: "/system/bin/screencap -p",
    ("launcher",): """
/system/bin/cmd package resolve-activity --brief --user 0 -a android.intent.action.MAIN -c android.intent.category.HOME
for app in dev.omalauncher de.mm20.launcher2.release; do
  echo "$app"
  /system/bin/dumpsys package "$app" | /system/bin/grep -E '^[[:space:]]*(versionName=|versionCode=|User 0:)' ||
    echo 'No package details'
done
/system/bin/wm size
/system/bin/wm density
""".strip(),
    ("omalauncher", "files"): r"""
for root in /data/user/0/dev.omalauncher /storage/emulated/0/Android/data/dev.omalauncher; do
  [ -d "$root" ] || continue
  /system/bin/find "$root" -maxdepth 10 \( -type d -name omalauncher -o \
    -type f \( -name '*.owl' -o -name layout.toml -o -name style.toml \) \) -print
done
""".strip(),
    ("omalauncher", "log"): r"""
uid=$(/system/bin/cmd package list packages -U --user 0 dev.omalauncher |
  /system/bin/sed -n 's/^package:dev[.]omalauncher uid:\([0-9][0-9]*\)$/\1/p')
case "$uid" in ''|*[!0-9]*) echo 'Cannot identify Omalauncher for user 0.'; exit 1 ;; esac
exec /system/bin/logcat -d -t 200 --uid="$uid" '*:W'
""".strip(),
}


def android_command(peer, words, *, adb=False):
    if words in ANDROID_UI:
        if peer.get("androidUi") is not True:
            raise ValueError("Android UI diagnostics are disabled for this phone on this computer.")
        command = ANDROID_UI[words]
        if adb and words == SCREENSHOT:
            return command  # Android's ADB shell can capture the display directly.
        return "su -c " + shlex.quote(command)
    if words not in ANDROID:
        raise ValueError(DENIED)
    return ANDROID[words]


UNIT = r"[a-zA-Z0-9][a-zA-Z0-9._@:-]{0,254}"
TIME = r"today|yesterday|[0-9]{4}-[0-9]{2}-[0-9]{2}( [0-9]{2}:[0-9]{2}(:[0-9]{2})?)?"
JOURNAL_VALUES = {
    "-u": UNIT, "-n": r"[1-9][0-9]{0,2}|1000",
    "-p": r"[0-7]|emerg|alert|crit|err|warning|notice|info|debug",
    "--since": TIME, "--until": TIME,
}
DENIED = "Unsupported diagnostic. See system-helper --help for the allowed forms."
OUTPUT_LIMIT = 256 * 1024
CHUNK_SIZE = 16 * 1024


def journal(args):
    cmd = ["journalctl", "--no-pager", "--quiet"]
    while args:
        flag, *args = args
        if flag in cmd:
            raise ValueError(DENIED)
        if flag in ("-k", "--user"):
            cmd.append(flag)
        elif flag == "-b":
            boot = args.pop(0) if args and re.fullmatch(r"0|-[1-9][0-9]?", args[0]) else "0"
            cmd.extend(["-b", boot])
        elif flag in JOURNAL_VALUES and args and re.fullmatch(JOURNAL_VALUES[flag], args[0]):
            cmd.extend([flag, args.pop(0)])
        else:
            raise ValueError(DENIED)
    if "-n" not in cmd:
        cmd.extend(["-n", "100"])
    return cmd


def diagnostic(words):
    if tuple(words) in FIXED:
        return FIXED[tuple(words)]
    program, *args = words
    if program == "journalctl":
        return journal(args)
    if program == "systemctl":
        user = args[:1] == ["--user"]
        action = args[1:] if user else args
        if action in (["--failed"], ["list-jobs"], ["list-timers"]) or (
                len(action) == 2 and action[0] == "status" and re.fullmatch(UNIT, action[1])):
            return ["systemctl", "--no-pager", "--no-ask-password", *args]
    if program == "systemd-analyze" and args in (["time"], ["blame"], ["critical-chain"]):
        return ["systemd-analyze", "--no-pager", *args]
    if program in ("du", "gdu") and len(args) == 1:
        path = args[0]
        if (re.fullmatch(r"/|/(home|var|nix|boot|mnt|tmp|opt|srv)(/[a-zA-Z0-9._ +@-]+)*/?", path)
                and ".." not in path.split("/")):
            return [program, path]
    raise ValueError(DENIED)


def excluded_mounts():
    # A scan must not activate /mnt/ssh-* or follow a link into another
    # host. Check each component before touching the next one.
    skip = {"/proc", "/sys", "/dev", "/run"}
    for line in Path("/proc/self/mountinfo").read_text().splitlines():
        mount, fs = line.split(" - ", 1)
        if fs.split()[0] in ("autofs", "nfs", "nfs4", "cifs", "smb3", "9p") or fs.startswith("fuse."):
            skip.add(re.sub(r"\\([0-7]{3})", lambda m: chr(int(m[1], 8)), mount.split()[4]))
    return skip


def disk_usage(program, path):
    skip = excluded_mounts()
    here = Path("/")
    for part in Path(path).parts[1:]:
        here /= part
        if str(here) in skip or here.is_symlink() or not here.is_dir():
            raise ValueError("Choose an existing local directory without symbolic links.")
    if program == "du":
        return ["du", "-x", "-h", "--max-depth=1", *("--exclude=" + p for p in sorted(skip)), "--", path]
    return ["gdu", "--config-file", "/dev/null", "--no-delete", "--no-spawn-shell",
            "--no-view-file", "--non-interactive", "--no-progress", "--no-color",
            "--no-cross", "--max-cores", "2", "--ignore-dirs", ",".join(sorted(skip)), "--", path]


def screen_result(code, data):
    if code:
        return code, "Screen capture failed. Check the phone connection and capture permissions.\n"
    if not data.startswith(b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR") or not data.endswith(b"\0\0\0\0IEND\xaeB\x60\x82"):
        raise ValueError("Invalid or incomplete PNG screenshot.")
    return 0, bytes(data)


def run(cmd, data=b"", *, worker=None, cwd=None, screenshot=False):
    # Keep the end of long logs, including the worker's exit status. Pass
    # neither the socket itself nor a caller-controlled environment to tools.
    env = {"PATH": os.environ["PATH"], "LANG": "C.UTF-8", "SYSTEMD_COLORS": "0", "NO_COLOR": "1"}
    if worker is None:
        env.update(HOME=os.environ["HOME"], XDG_RUNTIME_DIR=f"/run/user/{os.getuid()}")
    elif worker == "docker":
        env.update(HOME="/tmp", DOCKER_CONFIG="/tmp/.docker", DOCKER_HOST="unix:///run/docker.sock",
                   BUILDX_BUILDER="default")
    elif worker == "nix":
        # Query the running daemon. Never try to open a writable local store.
        env.update(HOME="/tmp", NIX_REMOTE="daemon")
    chunks = deque(maxlen=OUTPUT_LIMIT // CHUNK_SIZE)
    with subprocess.Popen(["timeout", "-k", "2", "65", *cmd], env=env, cwd=cwd, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL if screenshot else subprocess.STDOUT) as proc:
        with proc.stdin:
            proc.stdin.write(data)
        if screenshot:
            image = proc.stdout.read(SCREENSHOT_LIMIT + 1)
            if len(image) > SCREENSHOT_LIMIT:
                raise ValueError("Screenshot exceeds 16 MiB.")
            return screen_result(proc.wait(), image)
        total = 0
        while chunk := proc.stdout.read(CHUNK_SIZE):
            chunks.append(chunk)
            total += len(chunk)
        code = proc.wait()
    output = b"".join(chunks)
    if total > len(output):
        output = b"[Earlier output omitted]\n" + output
    if code == 124:
        output += b"\nDiagnostic timed out.\n"
    return code, output.decode(errors="replace")


def scan_size(target):
    path = os.environ["HOME"] + SERVER_DATA if target == "server-data" else target
    skip = excluded_mounts() | {"/var/lib/matrix-vault"}
    # Pin each component. A rename or symlink swap in the user's home
    # between validation and du must not redirect a privileged scan.
    flags = os.O_DIRECTORY | os.O_NOFOLLOW | os.O_PATH
    fd = os.open("/", flags)
    here = Path("/")
    try:
        for part in Path(path).parts[1:]:
            here /= part
            if str(here) in skip:
                raise ValueError("Choose a local directory without automatic mounts.")
            child = os.open(part, flags, dir_fd=fd)
            os.close(fd)
            fd = child
        exclude = ["--exclude=./" + str(Path(p).relative_to(here)) for p in sorted(skip)
                   if Path(p).is_relative_to(here)]
        code, output = run(["du", "-x", "-h", "--max-depth=1", *exclude, "--", "."],
                           worker="du", cwd=f"/proc/self/fd/{fd}")
    finally:
        os.close(fd)
    # Restore the requested path in each row, including the total for /.
    output = re.sub(r"(?m)^(\S+\t)\.(/|$)",
                    lambda m: m[1] + (path.rstrip("/") + "/" if m[2] else path), output)
    # Expanding thousands of relative names can exceed the original limit.
    raw = output.encode()
    if len(raw) > OUTPUT_LIMIT:
        output = "[Earlier output omitted]\n" + raw[-OUTPUT_LIMIT:].decode(errors="replace")
    return code, output


def storage_check(kind, words):
    if not isinstance(words, list) or tuple(words) not in STORAGE[kind]:
        raise ValueError(DENIED)
    if kind == "du":
        return scan_size(words[1])
    # Avoid name lookups when listing deleted files still held open.
    if kind == "lsof":
        words = ["lsof", "-nP", "+L1"]
    return run(words, worker=kind)


def storage_request(words, home):
    if words[:-1] in (["du"], ["du", "-xhd1"]):
        path = words[-1]
        if path == home + SERVER_DATA:
            path = "server-data"
        words = ["du", path]
    for kind, allowed in STORAGE.items():
        if tuple(words) in allowed:
            return kind, words
    return None


def query_storage(kind, words):
    # The group-only sockets are outside the directory mounted in the shell.
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(70)
        connection.connect(f"/run/matrix-system-helper-{kind}.sock")
        connection.sendall(json.dumps(words).encode() + b"\n")
        with connection.makefile("rb") as stream:
            # JSON can escape one byte as six characters.
            code, output = json.loads(stream.readline(8 * OUTPUT_LIMIT))
    return code, output


def remote(peer, command, data=b"", *, screenshot=False):
    # Ignore login configuration, shared masters, agents and forwarding.
    # The only target values come from the host's Nix configuration.
    return run(["ssh", "-F", "/dev/null", "-T", "-oBatchMode=yes", "-oConnectTimeout=5",
                "-oStrictHostKeyChecking=yes", "-oUpdateHostKeys=no", "-oClearAllForwardings=yes",
                "-oIdentitiesOnly=yes", "-oIdentityAgent=none", "-i", os.environ["HOME"] + "/.ssh/id_rsa",
                "-p", str(peer["sshPort"]), "--", peer["user"] + "@" + peer["ip"], command],
               data, screenshot=screenshot)


def adb_read(stream, size):
    data = stream.read(size)
    if len(data) != size:
        raise ValueError("Incomplete response from the local ADB server.")
    return data


def adb_request(stream, command):
    data = command.encode()
    stream.write(f"{len(data):04x}".encode() + data)
    stream.flush()
    if adb_read(stream, 4) != b"OKAY":
        raise ValueError("Local ADB request failed. Check the selected phone's connection and authorization.")


def adb_server():
    # ADB's CLI can start or replace a daemon. Only query the existing
    # host server, with no device handles or ADB socket in the sandbox.
    try:
        return socket.create_connection(("127.0.0.1", 5037), timeout=15)
    except ConnectionRefusedError:
        raise ValueError("No ADB server on this computer. Use the SSH checks or run adb devices on the host.")


def adb_check(peer, words):
    if words not in (("devices",), ("get-state",)):
        command = android_command(peer, words, adb=True)
    with adb_server() as conn, conn.makefile("rwb") as stream:
        adb_request(stream, "host:devices")
        size = adb_read(stream, 4)
        if not re.fullmatch(rb"[0-9a-fA-F]{4}", size):
            raise ValueError("Invalid ADB device list.")
        devices = adb_read(stream, int(size, 16)).decode(errors="replace")

    # Even a single USB device may belong to someone else. Resolve the
    # requested peer from its host record and never return other serials.
    matches = {}
    for row in devices.splitlines():
        serial, _, state = row.partition("\t")
        if serial == f"{peer['ip']}:{peer.get('adbPort', 5555)}":
            kind = "network"
        elif (re.fullmatch(r"[a-zA-Z0-9._-]{1,128}", serial)
              and hashlib.sha256(serial.encode()).hexdigest() == peer.get("adbSerialHash")):
            kind = "usb"
        else:
            continue
        if kind in matches:
            raise ValueError("Ambiguous ADB device.")
        matches[kind] = (serial, state if state in ("device", "unauthorized", "offline", "recovery",
                                                     "sideload", "bootloader") else "unavailable")
    if words == ("devices",):
        return 0, "".join(f"{kind}\t{state}\n" for kind, (_, state) in matches.items()) or "No matching device.\n"
    for kind in ("usb", "network"):
        serial, state = matches.get(kind, ("", ""))
        if state == "device":
            break
    else:
        raise ValueError("No authorized ADB connection for this phone. Check its network address or configured USB serial.")
    if words == ("get-state",):
        return 0, "device\n"

    with adb_server() as conn, conn.makefile("rwb") as stream:
        adb_request(stream, "host:transport:" + serial)
        adb_request(stream, "shell,v2,raw:" + command)
        # ADB shell v2 frames contain a stream ID and a little-endian size.
        output = bytearray()
        omitted = False
        while True:
            header = adb_read(stream, 5)
            channel, size = header[0], int.from_bytes(header[1:], "little")
            if channel == 3 and size == 1:
                code = adb_read(stream, 1)[0]
                if words == SCREENSHOT:
                    return screen_result(code, output)
                return code, ("[Earlier output omitted]\n" if omitted else "") + output.decode(errors="replace")
            if words == SCREENSHOT:
                if channel == 1:
                    if size > SCREENSHOT_LIMIT - len(output):
                        raise ValueError("Screenshot exceeds 16 MiB.")
                    output.extend(adb_read(stream, size))
                    continue
                if channel == 2 and size <= OUTPUT_LIMIT:
                    adb_read(stream, size)  # Keep stderr out of the PNG.
                    continue
                raise ValueError("Invalid ADB shell response.")
            if channel not in (1, 2) or size > OUTPUT_LIMIT:
                raise ValueError("Invalid ADB shell response.")
            output.extend(adb_read(stream, size))
            if len(output) > OUTPUT_LIMIT:
                del output[:-OUTPUT_LIMIT]
                omitted = True


def report(name):
    # Give the operator useful next steps even on machines without a model.
    # Only validated unit names can enter a suggested command.
    status, units = run(["systemctl", "--failed", "--plain", "--full", "--no-legend", "--no-pager"])
    space, disks = run(["df", "-hl"])
    advice = []
    if not status:
        for line in units.splitlines():
            fields = line.split()
            if len(fields) >= 3 and fields[2] == "failed" and re.fullmatch(UNIT, fields[0]):
                advice.append(f"journalctl -b -u {fields[0]} -n 80 --no-pager")
    if not advice:
        advice.append("journalctl -b -p err -n 80 --no-pager")
    if not space and re.search(r"\s(?:9[0-9]|100)%\s", disks):
        advice.extend(["df -ih", "journalctl --disk-usage"])
    text = [f"Failed units on {name}", units.rstrip() or ("Check failed" if status else "None"),
            "", "Local storage", disks.rstrip(), "",
            f"Suggested checks to run yourself on {name}", *advice]
    return status or space, "\n".join(text) + "\n"


def dispatch(config, request):
    if (not isinstance(request, list) or not 2 <= len(request) <= 24
            or not all(isinstance(word, str) and word.isprintable() for word in request)):
        raise ValueError(DENIED)
    host, *words = request
    peers = config["reachable"]
    if not host and words == ["hosts"]:
        rows = [config["name"] + " (local, nixos)"]
        rows.extend(f"{name} ({peer['system']})" for name, peer in sorted(peers.items()))
        return 0, "\n".join(rows) + "\n"
    peer = None
    if host and host != config["name"]:
        if host not in peers:
            raise ValueError("Unknown or inaccessible host. See system-helper hosts.")
        peer = peers[host]
        if peer["system"] == "android":
            # Phone builds leave their logs on the computer that built them.
            if words == ["matrix", "build", "--log"]:
                return run(["matrix", "build", host, "--log"])
            if words[0] == "adb":
                return adb_check(peer, tuple(words[1:]))
            return remote(peer, android_command(peer, tuple(words)), screenshot=tuple(words) == SCREENSHOT)
    # Reject unsupported requests before opening SSH. The destination runs
    # these checks again with its own tools and filesystem.
    storage = storage_request(words, "/home/" + peer["user"] if peer else os.environ["HOME"])
    cmd = None if storage or words == ["report"] else diagnostic(words)
    if peer:
        return remote(peer, "/run/current-system/sw/bin/matrix-system-helper-local",
                      json.dumps(request).encode() + b"\n")
    if storage:
        return query_storage(*storage)
    if cmd is None:
        return report(config["name"])
    if cmd[0] in ("du", "gdu"):
        cmd = disk_usage(*cmd)
    return run(cmd)


def serve(config, stream, *, worker=None):
    try:
        line = stream.readline(4097)
        if len(line) > 4096 or not line.endswith(b"\n"):
            raise ValueError(DENIED)
        request = json.loads(line)
        if worker is not None:
            return storage_check(worker, request)
        return dispatch(config, request)
    except (OSError, ValueError, RecursionError) as exc:
        return 2, f"system-helper: {exc}\n"


if __name__ == "__main__":
    if sys.argv[1] == "--storage":
        code, text = serve(None, sys.stdin.buffer, worker=sys.argv[2])
    else:
        code, text = serve(json.loads(Path(sys.argv[1]).read_text()), sys.stdin.buffer)
    if isinstance(text, bytes):
        # A size header followed by the exact PNG bytes. Never mix images with log text.
        print(json.dumps([code, len(text)]), flush=True)
        sys.stdout.buffer.write(text)
    else:
        # Log lines and file names must not issue terminal control sequences.
        print(json.dumps([code, re.sub(r"[\x00-\x08\x0b-\x1f\x7f-\x9f]", "", text)]))
