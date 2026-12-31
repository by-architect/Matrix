"""Relay one stream to the local pool or a fixed receiver on a configured peer."""
import json
import os
import socket
import sys


def route(config, name):
    if name == config["host"]:
        return ["socat", "STDIO", "UNIX-CONNECT:/run/matrixtest.sock"]
    peer = config["peers"][name]
    return ["ssh", "-F", "/dev/null", "-T", "-oBatchMode=yes", "-oConnectTimeout=4",
            "-oStrictHostKeyChecking=yes", "-oUpdateHostKeys=no", "-oClearAllForwardings=yes",
            "-oIdentitiesOnly=yes", "-oIdentityAgent=none", "-oServerAliveInterval=10",
            "-oServerAliveCountMax=3", "-i", os.environ["HOME"] + "/.ssh/id_rsa",
            "-p", str(peer["sshPort"]), "--", peer["user"] + "@" + peer["ip"],
            "/run/current-system/sw/bin/matrix-test-local"]


if __name__ == "__main__":
    with open(sys.argv[1]) as source:
        cfg = json.load(source)
    # Read exactly one routing header. The receiver reads the next line.
    with socket.fromfd(0, socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        conn.settimeout(10)
        with conn.makefile("rb", buffering=0) as stream:
            target = stream.readline(128).decode().rstrip("\n")
        conn.settimeout(None)
    if target == "?":
        print(json.dumps([cfg["host"], *cfg["peers"]]))
    else:
        args = route(cfg, target)
        os.execvp(args[0], args)
