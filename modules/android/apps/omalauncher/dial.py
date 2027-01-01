"""Accept only fresh, saved contact selections from the local calls service."""

from contextlib import closing
from pathlib import Path
import re
import socket
import sqlite3
import struct
import subprocess
import time

STATE = Path("/var/lib/logos-calls")
CONTACTS = "/data/user/0/com.android.providers.contacts/databases/contacts2.db"
ADDRESS = b"\0matrix.logos.dial"
PACKET = re.compile(rb"(check|call) ([0-9]{10}) ([1-9][0-9]{0,17}) (\+?[0-9]{7,15})")
PACKAGE = "dev.omalauncher"


def peer_uid(sock):
    return struct.unpack("3i", sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[1]


def saved_number(contact, number):
    # Verify the pair again at submission. Never turn a service code, extension
    # or pause into a different phone number by stripping arbitrary characters.
    with closing(sqlite3.connect(f"file:{CONTACTS}?mode=ro", uri=True, timeout=1)) as db:
        rows = db.execute("""
            SELECT d.data1 FROM data d
            JOIN raw_contacts r ON r._id = d.raw_contact_id
            JOIN mimetypes m ON m._id = d.mimetype_id
            WHERE r.contact_id = ? AND r.deleted = 0
              AND m.mimetype = 'vnd.android.cursor.item/phone_v2'
        """, (contact,))
        for raw, in rows:
            if not isinstance(raw, str):
                continue
            compact = re.sub(r"[\s()./-]", "", raw)
            if compact.startswith("00"):
                compact = "+" + compact[2:]
            if compact == number:
                return True
    return False


def android(*args):
    result = subprocess.run(args, capture_output=True, text=True, errors="replace",
                            timeout=3, check=True)
    if "Error:" in result.stderr or "Exception" in result.stderr:
        raise OSError("Android command failed")
    return result.stdout


def lock_state(report):
    """Require affirmative evidence of an unlocked display, even on newer ROMs."""
    # ActivityTaskManager reports keyguard per display. A secondary display
    # must never supply an 'unlocked' result for the phone.
    unlocked = False
    for line in report.splitlines():
        display = re.search(r"\b(?:display|displayId)=(\d+)\b", line)
        if display and display[1] != "0":
            continue
        # isKeyguardShowing under individual tasks has no display number.
        guard = re.match(r"\s*(?:m?KeyguardShowing|mShowingLockscreen)=(true|false)\b", line)
        if guard:
            if guard[1] == "true":
                return b"locked"
            unlocked = True
        if re.search(r"\bm?(?:AodShowing|KeyguardGoingAway)=true\b", line, re.I):
            return b"locked"
    # Older WindowManager policy dumps put other fields before 'showing'.
    delegate = re.search(r"(?m)^ *KeyguardServiceDelegate[ :]*$", report)
    if delegate:
        showing = re.search(r"(?m)^ +showing=(true|false)\b", report[delegate.end():][:1024])
        if showing:
            return b"locked" if showing[1] == "true" else b"unlocked"
    return b"unlocked" if unlocked else b"unknown"


def foreground(*, search=False):
    # Use the active activity rather than depending on a window title. IME
    # transitions and dialogs can change the title while Home remains resumed.
    report = android("/system/bin/dumpsys", "activity", "activities")
    state = lock_state(report)
    if state == b"unknown":
        state = lock_state(android("/system/bin/dumpsys", "window", "policy"))
    if state != b"unlocked":
        return state
    top = re.findall(r"(?m)^ *(?:topResumedActivity|mTopResumedActivity)[:=] *(.*)$", report)
    if not top:
        top = re.findall(r"(?m)^ *(?:mResumedActivity|ResumedActivity)[:=] *(.*)$", report)
    if len(top) != 1:
        return b"unknown"
    activity = "OwlAppActivity" if search else "MainActivity"
    if not re.match(r"ActivityRecord\{\S+ +u0 +dev\.omalauncher/(?:dev\.omalauncher)?\." + activity + r"[ }]", top[0]):
        return b"focus"
    if search:
        # The app receives owl:<file> as its intent data. Some Android builds
        # redact the URI or omit the history. Only inspect the resumed record.
        history = report.split("* Hist")
        for entry in history[1:]:
            if top[0].strip() in entry.partition("\n")[0]:
                name = re.search(r"\bdat=owl:([^\s}]+\.owl)\b", entry)
                if name and name[1] != "logos-search.owl":
                    return b"focus"
                break
    return b"ready"


def permitted(package):
    user = re.search(r"(?ms)^ +User 0:.*?(?=^ +User [0-9]+:|\Z)", package)
    return user and all(f"android.permission.{p}: granted=true" in user[0]
                        for p in ("READ_CONTACTS", "CALL_PHONE"))


class Dialer:
    def __init__(self):
        self.last = -float("inf")
        self.started = time.time()

    def handle(self, packet):
        match = PACKET.fullmatch(packet)
        if not match:
            return b"invalid"
        action, stamp, contact, number = (part.decode() for part in match.groups())
        # A repeated packet expires before the cooldown ends. Reject requests
        # dating from before this process, including after a service restart.
        when = int(stamp)
        if when < self.started or not 0 <= time.time() - when <= 5:
            return b"expired"
        if time.monotonic() - self.last < 8:
            return b"busy"
        if not permitted(android("/system/bin/dumpsys", "package", PACKAGE)):
            return b"permissions"
        if not saved_number(contact, number):
            return b"contact"
        status = foreground(search=True)
        if status != b"ready":
            return status
        intent = ("--user", "0", "-a", "android.intent.action.CALL", "-d")
        if action == "check":
            target = android("/system/bin/cmd", "package", "resolve-activity", "--brief", *intent, "tel:")
            return b"ready" if re.search(r"(?m)^[\w.]+/[\w.$]+$", target) else b"unavailable"
        if not 0 <= time.time() - when <= 5:
            return b"expired"
        self.last = time.monotonic()
        output = android("/system/bin/cmd", "activity", "start-activity", *intent, "tel:" + number)
        return b"started" if "Starting: Intent" in output and "Error" not in output else b"unconfirmed"


def respond(conn, dialer):
    uid = peer_uid(conn)
    if uid == 0 or uid != STATE.stat().st_uid:
        return
    conn.settimeout(1)
    packet = conn.recv(80)
    try:
        result = dialer.handle(packet)
    except sqlite3.Error:
        result = b"database"
    except (OSError, subprocess.SubprocessError):
        result = b"unconfirmed"
    conn.sendall(result)


def serve():
    dialer = Dialer()
    # No network listener or HTTP parser in the privileged process. Check the
    # kernel-provided UID on every connection, even across DynamicUser restarts.
    with socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET) as server:
        server.bind(ADDRESS)
        server.listen(4)
        while True:
            conn, _ = server.accept()
            with conn:
                try:
                    respond(conn, dialer)
                except OSError:
                    pass  # A disconnected client must never trigger a retry.


if __name__ == "__main__":
    serve()
