"""Relay one stream to the local pool or a fixed receiver on a configured peer."""
import json
import os
import socket
import sys


def route(config, name, viewer=False):
    if name == config["host"]:
        path = "/run/matrixtest-view.sock" if viewer else "/run/matrixtest.sock"
        return ["socat", "STDIO", "UNIX-CONNECT:" + path]
    peer = config["peers"][name]
    receiver = "matrix-test-view-local" if viewer else "matrix-test-local"
    return ["ssh", "-F", "/dev/null", "-T", "-oBatchMode=yes", "-oConnectTimeout=4",
            "-oStrictHostKeyChecking=yes", "-oUpdateHostKeys=no", "-oClearAllForwardings=yes",
            "-oIdentitiesOnly=yes", "-oIdentityAgent=none", "-oServerAliveInterval=10",
            "-oServerAliveCountMax=3", "-i", os.environ["HOME"] + "/.ssh/id_rsa",
            "-p", str(peer["sshPort"]), "--", peer["user"] + "@" + peer["ip"],
            "/run/current-system/sw/bin/" + receiver]


if __name__ == "__main__":
    with open(sys.argv[1]) as source:
        cfg = json.load(source)
    # Read exactly one routing header. The receiver reads the next line.
    with socket.fromfd(0, socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        viewer = conn.getsockname() == "/var/lib/matrix-test-view/control.sock"
        conn.settimeout(10)
        with conn.makefile("rb", buffering=0) as stream:
            target = stream.readline(128).decode().rstrip("\n")
        conn.settimeout(None)
    if target == "?":
        print(json.dumps([cfg["host"], *cfg["peers"]]))
    else:
        args = route(cfg, target, viewer)
        os.execvp(args[0], args)
