"""Bounded, UID-checked requests between the three Nixup processes."""

import json
import socket
from pathlib import Path
import pwd
import subprocess
import threading
import time

from dial import peer_uid

CONFIG = Path("/etc/logos-tasks/peers.json")
HUB = Path("/var/lib/logos-hub")
CONTROL = b"\0matrix.logos.control"
FLEET = b"\0matrix.logos.fleet"


def account():
    return pwd.getpwnam(json.loads(CONFIG.read_text())["user"])


def ask(address, uid, data):
    with socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET) as sock:
        sock.settimeout(8)
        sock.connect(address)
        if peer_uid(sock) != uid:
            raise PermissionError
        sock.sendall(json.dumps(data).encode())
        return json.loads(sock.recv(128 * 1024))


def check(data):
    if not isinstance(data, dict) or len(data) > 6 or not all(
            len(k) <= 16 and isinstance(v, str) and len(v) <= 220 for k, v in data.items()):
        raise ValueError


def serve(address, allowed_uid, dispatch):
    # A tmux query can wait several seconds for SSH. Keep status and playback
    # responsive without allowing unbounded threads or open sockets.
    slots = threading.BoundedSemaphore(6)

    def respond(sock):
        try:
            with sock:
                sock.settimeout(2)
                packet = sock.recv(2049)
                if len(packet) > 2048:
                    return
                try:
                    data = json.loads(packet)
                    check(data)
                    result = dispatch(data)
                    response = json.dumps(result, ensure_ascii=False).encode()
                    if len(response) > 128 * 1024:
                        raise ValueError
                except (OSError, ValueError, KeyError, TypeError, RecursionError, subprocess.SubprocessError):
                    response = b'{"error":"Unavailable. Check the device and refresh."}'
                sock.sendall(response)
        except OSError:
            pass
        finally:
            slots.release()

    with socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET) as server:
        server.bind(address)
        server.listen(12)
        while True:
            sock, _ = server.accept()
            try:
                if peer_uid(sock) == allowed_uid() and slots.acquire(blocking=False):
                    threading.Thread(target=respond, args=(sock,), daemon=True).start()
                    continue
            except (KeyError, ValueError, OSError):
                pass
            sock.close()


class Fresh:
    """A stale or replayed tap must never run a second command."""
    def __init__(self):
        self.seen = {}
        self.lock = threading.Lock()

    def accept(self, data):
        now = time.time()
        if not 0 <= now - int(data["at"]) <= 6:
            return False
        with self.lock:
            self.seen = {k: t for k, t in self.seen.items() if now - t <= 8}
            key = tuple(sorted(data.items()))
            if key in self.seen:
                return False
            self.seen[key] = now
        return True
