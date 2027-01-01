"""Serve a single regular file from the local user's mount namespace."""

import json
import os
from pathlib import Path
import shutil
import stat
import sys


def open_file(path):
    if not isinstance(path, str) or not path.startswith("/"):
        raise ValueError("Expected an absolute host path.")

    # Pin the target without opening a device or waiting on a pipe. Reopen
    # that same inode read-only, even if a symlink changes in between.
    fd = os.open(path, os.O_PATH)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError("Expected a regular file.")
        # A /proc magic link can lead outside this service's private mounts.
        # Match the actual mount, including when a link points at a pseudo-file.
        info = Path(f"/proc/self/fdinfo/{fd}").read_text().splitlines()
        mount_id = next(line.split()[1] for line in info if line.startswith("mnt_id:"))
        with open("/proc/self/mountinfo", "rb") as mounts:
            for line in mounts:
                if line.startswith(mount_id.encode() + b" "):
                    if line.split(b" - ", 1)[1].split()[0] in (b"proc", b"sysfs"):
                        break
                    return open(f"/proc/self/fd/{fd}", "rb")
        raise ValueError("Expected a regular file on a visible filesystem.")
    finally:
        os.close(fd)


def serve(request, output):
    try:
        # JSON escapes can take up to six bytes per path byte.
        line = request.readline(6 * 4096 + 1)
        if not line.endswith(b"\n"):
            raise ValueError("Invalid file request.")
        source = open_file(json.loads(line))
    except (OSError, ValueError, RecursionError) as exc:
        # Never echo untrusted file names or terminal escapes in errors.
        error = exc.strerror if isinstance(exc, OSError) else str(exc)
        output.write(json.dumps([2, error]).encode() + b"\n")
        return
    with source:
        size = os.fstat(source.fileno()).st_size
        output.write(json.dumps([0, size]).encode() + b"\n")
        shutil.copyfileobj(source, output)


if __name__ == "__main__":
    serve(sys.stdin.buffer, sys.stdout.buffer)
