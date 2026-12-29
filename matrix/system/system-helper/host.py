"""One request per systemd socket connection. Never interpret a command line."""

from collections import deque
import json
import os
from pathlib import Path
import re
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

# Nixup phones have no systemd or remote helper. Only literal, complete
# commands go to their login shell, with no substitutions from the request.
ANDROID = {
    ("uptime",): "/system/bin/uptime",
    ("uname", "-r"): "/system/bin/uname -r",
    ("free", "-h"): "/system/bin/free -h",
    ("df", "-h"): "/system/bin/df -h",
    ("logcat",): "/system/bin/logcat -d -t 200 '*:E'",
    ("du", "/storage/emulated/0"): "/system/bin/du -h -d 1 /storage/emulated/0",
}

UNIT = r"[a-zA-Z0-9][a-zA-Z0-9._@:-]{0,254}"
TIME = r"today|yesterday|[0-9]{4}-[0-9]{2}-[0-9]{2}( [0-9]{2}:[0-9]{2}(:[0-9]{2})?)?"
JOURNAL_VALUES = {
    "-u": UNIT, "-n": r"[1-9][0-9]{0,2}|1000",
    "-p": r"[0-7]|emerg|alert|crit|err|warning|notice|info|debug",
    "--since": TIME, "--until": TIME,
}
DENIED = "Unsupported diagnostic. See system-helper --help for the allowed forms."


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


def disk_usage(program, path):
    # A scan must not activate /mnt/ssh-* or follow a link into another
    # host. Check each component before touching the next one.
    skip = {"/proc", "/sys", "/dev", "/run"}
    for line in Path("/proc/self/mountinfo").read_text().splitlines():
        mount, fs = line.split(" - ", 1)
        if fs.split()[0] in ("autofs", "fuse.sshfs", "nfs", "nfs4", "cifs"):
            skip.add(mount.split()[4].replace(r"\040", " "))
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


def run(cmd, data=b""):
    # Keep the end of long logs, including the worker's exit status. Pass
    # neither the socket itself nor a caller-controlled environment to tools.
    env = {"PATH": os.environ["PATH"], "HOME": os.environ["HOME"], "LANG": "C.UTF-8",
           "XDG_RUNTIME_DIR": f"/run/user/{os.getuid()}", "SYSTEMD_COLORS": "0", "NO_COLOR": "1"}
    chunks = deque(maxlen=16)
    with subprocess.Popen(["timeout", "-k", "2", "65", *cmd], env=env, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as proc:
        with proc.stdin:
            proc.stdin.write(data)
        total = 0
        while chunk := proc.stdout.read(16384):
            chunks.append(chunk)
            total += len(chunk)
        code = proc.wait()
    output = b"".join(chunks)
    if total > len(output):
        output = b"[Earlier output omitted]\n" + output
    if code == 124:
        output += b"\nDiagnostic timed out.\n"
    return code, output.decode(errors="replace")


def remote(peer, command, data=b""):
    # Ignore login configuration, shared masters, agents and forwarding.
    # The only target values come from the host's Nix configuration.
    return run(["ssh", "-F", "/dev/null", "-T", "-oBatchMode=yes", "-oConnectTimeout=5",
                "-oStrictHostKeyChecking=yes", "-oUpdateHostKeys=no", "-oClearAllForwardings=yes",
                "-oIdentitiesOnly=yes", "-oIdentityAgent=none", "-i", os.environ["HOME"] + "/.ssh/id_rsa",
                "-p", str(peer["sshPort"]), "--", peer["user"] + "@" + peer["ip"], command], data)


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
            if tuple(words) not in ANDROID:
                raise ValueError(DENIED)
            return remote(peer, ANDROID[tuple(words)])
    # Reject unsupported requests before opening SSH. The destination runs
    # these checks again with its own tools and filesystem.
    cmd = None if words == ["report"] else diagnostic(words)
    if peer:
        return remote(peer, "/run/current-system/sw/bin/matrix-system-helper-local",
                      json.dumps(request).encode() + b"\n")
    if cmd is None:
        return report(config["name"])
    if cmd[0] in ("du", "gdu"):
        cmd = disk_usage(*cmd)
    return run(cmd)


def serve(config, stream):
    try:
        line = stream.readline(4097)
        if len(line) > 4096 or not line.endswith(b"\n"):
            raise ValueError(DENIED)
        return dispatch(config, json.loads(line))
    except (OSError, ValueError, RecursionError) as exc:
        return 2, f"system-helper: {exc}\n"


if __name__ == "__main__":
    code, text = serve(json.loads(Path(sys.argv[1]).read_text()), sys.stdin.buffer)
    # Log lines and file names must not issue terminal control sequences.
    print(json.dumps([code, re.sub(r"[\x00-\x08\x0b-\x1f\x7f-\x9f]", "", text)]))
