"""Pass one host and optional tmux session ID to a fresh local Nixup terminal."""

import json
import os
import re
import subprocess
import sys
import threading
import time

from dial import android, lock_state
from fleet import terminal
from local import CONFIG, account, ask, serve

ADDRESS = b"\0matrix.logos.terminal"
TERMINAL = "dev.nixup.manager/.terminal.TerminalActivity"
_lock = threading.Lock()
_pending = None


def launch(config, host, session):
    global _pending
    terminal(config, host, session)  # Validate before waking the app.
    # Nixup exports two LAUNCHER activities. Only the terminal runs nixup-shell.
    # Block a fast shell's claim until Android has accepted the launch.
    with _lock:
        _pending = None
        try:
            output = android("/system/bin/cmd", "activity", "start-activity", "--user", "0",
                             "-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER",
                             "-n", TERMINAL)
            if "Starting: Intent" not in output or "Error" in output:
                raise OSError
        except (OSError, subprocess.SubprocessError):
            return dict(error="Could not open Nixup Terminal. Check that it is installed and enabled.")
        _pending = (time.monotonic() + 30, host, session)
        return {"opened": True}


def claim(data):
    global _pending
    with _lock:
        if not _pending or time.monotonic() > _pending[0]:
            _pending = None
            return {}
        report = android("/system/bin/dumpsys", "activity", "activities")
        top = re.findall(r"(?m)^ *(?:topResumedActivity|mTopResumedActivity)[:=] *(.*)$", report)
        if lock_state(report) != b"unlocked":
            return {}
        if len(top) != 1 or not re.match(
                r"ActivityRecord\{\S+ +u0 +dev\.nixup\.manager/(?:dev\.nixup\.manager)?\.terminal\.TerminalActivity[ }]", top[0]):
            # On cold start /etc/zshrc can run before Android updates focus.
            return {"waiting": True}
        if time.monotonic() > _pending[0]:
            _pending = None
            return {}
        _, host, session = _pending
        _pending = None
        return dict(host=host, session=session)


def listen():
    serve(ADDRESS, lambda: account().pw_uid, claim)


def connect(*, auto=False):
    if not os.isatty(0) or any(os.environ.get(k) for k in ("SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY")):
        return "Use the local terminal in Nixup."
    try:
        config = json.loads(CONFIG.read_text())
        if not config["peers"]:
            return "This phone has no Matrix SSH peers."
        user = account()
        if not user.pw_uid or os.getuid() not in (0, user.pw_uid):
            return "Open Nixup as the phone's login user or root."
        # Nixup may open a root shell. Only the child running this hook changes
        # identity. The local tty stays with the shell when the SSH session ends.
        if os.getuid() == 0:
            os.initgroups(user.pw_name, user.pw_gid)
            os.setgid(user.pw_gid)
            os.setuid(user.pw_uid)
            os.environ.update(HOME=user.pw_dir, USER=user.pw_name, LOGNAME=user.pw_name)
            os.chdir(user.pw_dir)
        selected = ask(ADDRESS, 0, {})
        for _ in range(5):
            if not selected.get("waiting"):
                break
            time.sleep(0.2)
            selected = ask(ADDRESS, 0, {})
        if selected.get("waiting"):
            return "Keep Nixup Terminal in front and run logos-connect again."
        if selected.get("error"):
            return "Nixup could not verify the terminal. Run logos-connect to retry."
        if not selected.get("host"):
            if auto:
                return None
            return "No active selection. Choose ssh or tmux in Search, then return to Nixup within 30 seconds."
        argv = terminal(config, selected["host"], selected["session"])
        os.execv(argv[0], argv)
    except (ValueError, KeyError, OSError):
        return "Connection unavailable. Check the launcher service and the host's SSH settings."


if __name__ == "__main__":
    message = connect(auto="--auto" in sys.argv)
    if message:
        print(message, file=sys.stderr)
