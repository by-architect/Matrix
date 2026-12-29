"""Send one copy of stdin to each available clipboard, including this host's."""

from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import select
import shlex
import subprocess as sp
import sys


def deliver(command, data):
    # Wait for the receiver before sending any bytes. An SSH login alone
    # doesn't mean the user has a desktop on that machine.
    try:
        with sp.Popen(command, stdin=sp.PIPE, stdout=sp.PIPE, stderr=sp.DEVNULL) as proc:
            if not select.select([proc.stdout], [], [], 3)[0] or proc.stdout.read(1) != b"+":
                proc.kill()
                return False
            try:
                proc.communicate(data, timeout=10)
            except sp.TimeoutExpired:
                proc.kill()
                return False
            return proc.returncode == 0
    except OSError:
        return False


def main(receiver, *peers):
    # The same script runs locally and over SSH, even on a peer without
    # Matrix installed. Only the script goes on the command line.
    local = ["bash", "-c", Path(receiver).read_text()]
    remote = shlex.join(local)
    commands = [local]
    for peer in peers:
        commands.append(["ssh", "-T", "-x", "-o", "BatchMode=yes", "-o", "ConnectTimeout=2",
                         "-o", "StrictHostKeyChecking=yes", "--", peer, remote])

    data = sys.stdin.buffer.read()
    with ThreadPoolExecutor() as pool:
        copied = sum(pool.map(lambda command: deliver(command, data), commands))
    if not copied:
        sys.exit("matrix-copy could not find a clipboard that accepted the input.")


if __name__ == "__main__":
    main(*sys.argv[1:])
