"""The files, logos and mpc commands inside the assistant shell."""

import json
import os
import socket
import sys


def main(args):
    body = json.dumps(args).encode() + b"\n"
    if len(body) > 16384:
        sys.exit("Request too long.")
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(245)
        connection.connect("/sandbox/.services/device.sock")
        connection.sendall(body)
        with connection.makefile("rb") as stream:
            answer = json.loads(stream.readline())
    text = answer.get("question") or answer.get("error") or answer.get("output", "")
    clean = "".join(c for c in text if c.isprintable() or c in "\n\t")
    if "question" in answer:
        print(clean, file=sys.stderr)
        sys.exit(2)
    if "error" in answer:
        sys.exit(clean)
    print(clean)


if __name__ == "__main__":
    try:
        main([os.path.basename(sys.argv[0]), *sys.argv[1:]])
    except (OSError, ValueError):
        print("Device service unavailable. Check for changes before repeating the request.", file=sys.stderr)
        sys.exit(2)
