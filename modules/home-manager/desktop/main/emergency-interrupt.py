"""Select one busy process for the desktop's emergency shortcuts."""

import argparse
import fcntl
import os
import signal
import subprocess
import sys
import time
from pathlib import Path
from typing import NamedTuple


PROC = Path("/proc")
WORKER = Path("/run/current-system/sw/bin/interrupt-nix-worker")
PROTECTED = {
    "hyprland", "start-hyprland", "niri", "umbriel", "xwayland", "xwayland-satell",
    "quickshell", "qs", "dms", "swayidle", "swaylock", "hyprlock", "systemd",
    "dbus-broker", "dbus-daemon", "pipewire", "wireplumber", "sshd", "tmux: server",
    "nix-daemon", "nixos-rebuild", "switch-to-confi", "matrix-build-wo",
}


class Process(NamedTuple):
    pid: int
    uid: int
    parent: int
    name: str
    start: int
    ticks: int
    pages: int


def read_process(pid):
    try:
        path = PROC / str(pid)
        uid = path.stat().st_uid
        # comm can contain spaces, newlines and closing parentheses.
        head, rest = (path / "stat").read_bytes().rsplit(b")", 1)
        name = head.split(b"(", 1)[1].decode(errors="replace")
        fields = rest.split()
        if fields[0] in (b"Z", b"X"):
            return None
        return Process(pid, uid, int(fields[1]), name, int(fields[19]),
                       int(fields[11]) + int(fields[12]), int(fields[21]))
    except (OSError, ValueError, IndexError):
        return None


def builders():
    if not WORKER.is_file():
        return {}
    accounts = {}
    for line in Path("/etc/passwd").read_text(errors="replace").splitlines():
        fields = line.split(":")
        name = fields[0]
        if (name.startswith("nixbld") and name[6:].isdigit() and len(fields) > 2
                and fields[2].isdigit() and int(fields[2]) > 0):
            accounts[int(fields[2])] = name
    return accounts


def eligible(p, uid, workers):
    # Nix wrappers can appear as e.g. .Hyprland-wrapp in the 15-byte comm.
    if p.name.lower().lstrip(".").split("-wrap")[0] in PROTECTED:
        return False
    if p.uid == uid:
        return True
    if p.uid not in workers:
        return False
    try:
        group = (PROC / str(p.pid) / "cgroup").read_text().strip()
        return "nix-daemon.service" in group.split("/")
    except OSError:
        return False


def snapshot(uid, workers):
    processes = {}
    for entry in PROC.iterdir():
        if not entry.name.isdecimal() or int(entry.name) <= 1:
            continue
        p = read_process(int(entry.name))
        if p and p.uid != 0 and (p.uid == uid or p.uid in workers):
            processes[p.pid] = p
    # Exclude the selector itself and its launch chain, including a terminal
    # running the command directly.
    pid = os.getpid()
    while pid in processes:
        pid = processes.pop(pid).parent
    return {pid: p for pid, p in processes.items() if eligible(p, uid, workers)}


def select(mode, uid, workers):
    current = snapshot(uid, workers)
    if mode == "memory":
        return max((p for p in current.values() if p.pages > 0),
                   key=lambda p: p.pages, default=None)

    # CPU time since the first snapshot, excluding reaped children and
    # processes whose PID has since been reused.
    time.sleep(0.35)
    best, most = None, 0
    for p in snapshot(uid, workers).values():
        old = current.get(p.pid)
        if old and (old.uid, old.start) == (p.uid, p.start) and p.ticks - old.ticks > most:
            best, most = p, p.ticks - old.ticks
    return best


def interrupt(p, workers):
    if p.uid in workers:
        subprocess.run(["/run/wrappers/bin/sudo", "-n", "-u", workers[p.uid], "--",
                        str(WORKER.resolve(strict=True)), str(p.pid), str(p.start)], check=True)
        return
    # Check again through /proc after pinning the target. Never fall back
    # to a new target if the winner has gone away or changed programs.
    fd = os.pidfd_open(p.pid)
    try:
        now = read_process(p.pid)
        if not now or (now.start, now.uid, now.name) != (p.start, p.uid, p.name):
            raise ProcessLookupError
        signal.pidfd_send_signal(fd, signal.SIGKILL)
    finally:
        os.close(fd)


def report(message):
    print(message)
    try:
        subprocess.run(["notify-send", "-u", "critical", "--", "Emergency interrupt", message], timeout=2)
    except (OSError, subprocess.TimeoutExpired):
        pass


def main():
    parser = argparse.ArgumentParser(prog="emergency-interrupt", description=(
        "Immediately send SIGKILL to one of your processes or a Nix build worker. Unsaved work can be lost."))
    parser.add_argument("mode", choices=("cpu", "memory"))
    parser.add_argument("--dry-run", action="store_true", help="show the selected process without stopping it")
    args = parser.parse_args()
    uid = os.getuid()
    if uid == 0:
        sys.exit("Run as the desktop user.")
    runtime = Path(os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{uid}"))
    with (runtime / "emergency-interrupt.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        workers = builders()
        target = select(args.mode, uid, workers)
        if not target:
            report("No eligible process was using that resource.")
            return
        name = "".join(c if c.isprintable() and c not in "<>&" else "?" for c in target.name)
        label = f"{name} (PID {target.pid}, {args.mode})"
        if args.dry_run:
            print(f"Would force-stop {label}")
            return
        try:
            interrupt(target, workers)
        except (OSError, subprocess.CalledProcessError):
            report(f"Could not stop {label}.")
            return 1
        report(f"Sent SIGKILL to {label}.")


if __name__ == "__main__":
    sys.exit(main())
