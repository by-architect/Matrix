"""Put a sandbox's calling pmc shell in this host service's pmc.slice group."""
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys


def cgroup(pid):
    for line in Path(f"/proc/{pid}/cgroup").read_text().splitlines():
        if line.startswith("0::/"):
            return Path(line[3:])
    raise ValueError("Expected a unified control group")


def parent(pid, container):
    # Host /proc and SO_PEERCRED use the same PID namespace. Never use a
    # number supplied by the sandbox or follow a parent out of its container.
    group = cgroup(pid)
    if group.name not in (f"docker-{container}.scope", container):
        raise ValueError("Wrong project container")
    status = dict(line.split(":", 1) for line in Path(f"/proc/{pid}/status").read_text().splitlines())
    ids = status["NSpid"].split()
    if len(ids) < 2 or ids[-1] == "1" or set(status["Uid"].split()) != {str(os.getuid())}:
        raise ValueError("Expected an unprivileged project process")
    return int(status["PPid"])


def attach(connection, container, group):
    # The client is a short-lived child. Its parent is the shell that will
    # start the tools after this succeeds. The socket accepts no commands.
    peer, uid, _ = struct.unpack("3i", connection.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
    if uid != os.getuid() or peer <= 1:
        raise ValueError("Wrong caller")
    pid = parent(peer, container)
    parent(pid, container)
    if parent(peer, container) != pid:
        raise ValueError("Caller exited")
    subprocess.run(["busctl", "--user", "call", "org.freedesktop.systemd1",
                    "/org/freedesktop/systemd1", "org.freedesktop.systemd1.Manager",
                    "AttachProcessesToUnit", "ssau", group.name, "", "1", str(pid)],
                   check=True, timeout=5, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)
    if cgroup(pid) != group:
        raise ValueError("systemd did not move pmc into the build group")


def serve(unit, container):
    group = cgroup("self")
    if os.getuid() == 0 or group.name != unit or group.parent.name != "pmc.slice":
        raise ValueError("Start this service in the owner's pmc.slice")
    high = Path("/sys/fs/cgroup") / group.parent.relative_to("/") / "memory.high"
    if not high.read_text().strip().isdigit():
        raise ValueError("pmc.slice has no memory share configured")
    os.umask(0o077)
    with socket.socket(socket.AF_UNIX) as listener:
        Path("scope.sock").unlink(missing_ok=True)
        listener.bind("scope.sock")
        listener.listen()
        notify = os.environ["NOTIFY_SOCKET"]
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as ready:
            ready.sendto(b"READY=1", "\0" + notify[1:] if notify.startswith("@") else notify)
        while True:
            client, _ = listener.accept()
            with client:
                try:
                    attach(client, container, group)
                    client.sendall(b"1")
                except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
                    print(f"Cannot attach build: {error}", file=sys.stderr)


if __name__ == "__main__":
    serve(*sys.argv[1:])
