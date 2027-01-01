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
MANAGER = "dev.nixup.manager"
_lock = threading.Lock()
_pending = None


def launch(config, host, session):
    global _pending
    terminal(config, host, session)  # Validate before waking the app.
    with _lock:
        selection = (time.monotonic() + 30, host, session)
        _pending = selection
    try:
        # Prefer a dedicated terminal activity where the installed version has
        # one. Otherwise let the user open the terminal from the manager.
        for args in (("-n", MANAGER + "/.TerminalActivity"),
                     ("-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER", "-p", MANAGER)):
            try:
                output = android("/system/bin/cmd", "activity", "start-activity", "--user", "0", *args)
            except (OSError, subprocess.CalledProcessError):
                continue
            if "Starting: Intent" in output and "Error" not in output:
                return {"opened": True}
        raise OSError
    except (OSError, subprocess.SubprocessError):
        with _lock:
            if _pending is selection:
                _pending = None
        raise


def claim(data):
    global _pending
    with _lock:
        if not _pending or time.monotonic() > _pending[0]:
            _pending = None
            return {}
        report = android("/system/bin/dumpsys", "activity", "activities")
        top = re.findall(r"(?m)^ *(?:topResumedActivity|mTopResumedActivity)[:=] *(.*)$", report)
        if lock_state(report) != b"unlocked" or len(top) != 1 or not re.match(
                r"ActivityRecord\{\S+ +u0 +dev\.nixup\.manager/", top[0]):
            return {}
        _, host, session = _pending
        _pending = None
        return dict(host=host, session=session)


def listen():
    serve(ADDRESS, lambda: account().pw_uid, claim)


def connect():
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
        if not selected.get("host"):
            return "No active selection. Choose ssh or tmux in Search, then return to Nixup within 30 seconds."
        argv = terminal(config, selected["host"], selected["session"])
        os.execv(argv[0], argv)
    except (ValueError, KeyError, OSError):
        return "Connection unavailable. Check the launcher service and the host's SSH settings."


if __name__ == "__main__":
    message = connect()
    if "--auto" not in sys.argv:
        print(message, file=sys.stderr)
