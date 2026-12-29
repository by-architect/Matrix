"""A single-use SSH agent for pam_rssh, started by the laptop's system socket."""

import fcntl
import os
from pathlib import Path
import pwd
import subprocess
import sys

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey


# SSH agent message types from RFC 9987.
FAILURE = b"\x05"
REQUEST_IDENTITIES, IDENTITIES_ANSWER = b"\x0b", b"\x0c"
SIGN_REQUEST, SIGN_RESPONSE = b"\x0d", b"\x0e"


def local_session(user):
    """Require the same unlocked local user before and after the scan."""
    def loginctl(*args):
        return subprocess.check_output(
            ["loginctl", *args], stdin=subprocess.DEVNULL, text=True, timeout=2,
        ).strip()

    session = loginctl("show-seat", "seat0", "-p", "ActiveSession", "--value")
    if not session:
        return None
    props = loginctl("show-session", session, "-p", "Name", "-p", "Active",
                     "-p", "LockedHint", "-p", "Remote")
    if {f"Name={user}", "Active=yes", "LockedHint=no", "Remote=no"} <= set(props.splitlines()):
        return session
    return None


def approve(user, target):
    # A process on the server can ask too. Tell the local user where
    # the request came from before turning on the fingerprint reader.
    session = local_session(user)
    if not session:
        return False
    owner = pwd.getpwnam(user)
    runtime = f"/run/user/{owner.pw_uid}"
    subprocess.run(
        ["notify-send", "--transient", "--expire-time=12000", "--app-name=Matrix",
         f"sudo on {target}", f"Touch the reader only if you just requested sudo on {target}."],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, timeout=3, check=True,
        user=owner.pw_uid, group=owner.pw_gid, extra_groups=[],
        env={"PATH": os.environ["PATH"], "XDG_RUNTIME_DIR": runtime,
             "DBUS_SESSION_BUS_ADDRESS": f"unix:path={runtime}/bus"},
    )
    if local_session(user) != session:
        return False
    result = subprocess.run(
        ["pamtester", "matrix-fingerprint-sudo", user, "authenticate"],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, timeout=15,
    )
    return result.returncode == 0 and local_session(user) == session


def confirm(user, target):
    try:
        # Only one pending prompt across all destinations.
        with open("/run/matrix-fingerprint-sudo/prompt.lock", "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return approve(user, target)
    except (OSError, subprocess.SubprocessError):
        return False


def string(data):
    """SSH strings and agent packets both have a four-byte length."""
    return len(data).to_bytes(4, "big") + data


def serve(src, dest, key, verify):
    # Only pam_rssh's challenge shape is supported. SSH login, file
    # signing, adding keys and extensions (including session-bind) fail.
    algorithm = string(b"ssh-ed25519")
    identity = string(algorithm + string(key.public_key().public_bytes_raw()))
    challenge_size = 32
    prefix = SIGN_REQUEST + identity + challenge_size.to_bytes(4, "big")
    flags = bytes(4)
    # Enough for OpenSSH's extension query, listing and one signature.
    for _ in range(4):
        size = int.from_bytes(src.read(4), "big")
        if not 0 < size <= 16384:
            return
        request = src.read(size)
        if len(request) != size:
            return
        reply = FAILURE
        signing = (size == len(prefix) + challenge_size + len(flags)
                   and request.startswith(prefix) and request.endswith(flags))
        if request == REQUEST_IDENTITIES:
            reply = IDENTITIES_ANSWER + (1).to_bytes(4, "big") + identity + string(b"fingerprint sudo")
        elif signing and verify():
            signature = key.sign(request[len(prefix):-len(flags)])
            reply = SIGN_RESPONSE + string(algorithm + string(signature))
        dest.write(string(reply))
        dest.flush()
        if signing:
            return


def main(user, target):
    raw = (Path(os.environ["CREDENTIALS_DIRECTORY"]) / "key").read_bytes()
    key = serialization.load_ssh_private_key(raw, password=None)
    if isinstance(key, Ed25519PrivateKey):
        serve(sys.stdin.buffer, sys.stdout.buffer, key, lambda: confirm(user, target))


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (BrokenPipeError, ConnectionResetError):
        pass  # The SSH session ended or sudo was cancelled.
