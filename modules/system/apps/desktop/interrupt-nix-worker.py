"""Run as the selected Nix build account. Only signal a live worker of that account."""

import os
import signal
import sys
from pathlib import Path


def interrupt(pid, start):
    if pid <= 1 or os.getuid() == 0:
        return False
    # Pin the task before checking it, even if the original PID is reused.
    fd = os.pidfd_open(pid)
    try:
        process = Path("/proc") / str(pid)
        if process.stat().st_uid != os.getuid():
            return False
        group = (process / "cgroup").read_text().strip().split("/")
        if "nix-daemon.service" not in group:
            return False
        fields = (process / "stat").read_bytes().rsplit(b")", 1)[1].split()
        if int(fields[19]) != start:
            return False
        signal.pidfd_send_signal(fd, signal.SIGKILL)
        return True
    finally:
        os.close(fd)


if __name__ == "__main__":
    try:
        if len(sys.argv) == 3 and interrupt(int(sys.argv[1]), int(sys.argv[2])):
            sys.exit(0)
    except (OSError, ValueError, IndexError):
        pass
    sys.exit("Cannot interrupt that Nix worker.")
