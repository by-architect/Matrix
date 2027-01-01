"""Local Android operations. This process has no HTTP listener or SSH key handling."""

from collections import Counter
from hashlib import sha256
import json
from pathlib import Path
import re
import subprocess
import threading

from dial import android, foreground
from local import CONFIG, CONTROL, FLEET, HUB, Fresh, account, ask, serve

TIMEOUT = Path("/var/lib/logos-control/screen-timeout")
KEEP_AWAKE = "2147483647"


def screen_timeout():
    value = android("/system/bin/settings", "--user", "0", "get", "system", "screen_off_timeout").strip()
    if not re.fullmatch(r"[0-9]{1,10}", value) or int(value) > int(KEEP_AWAKE):
        raise ValueError
    return value


def quick(action):
    # Set an explicit state. A slow UI or repeated tap must never invert it.
    if action == "lock":
        # Match Matrix Monitor's screen-off action. Omalauncher's own Lock
        # would ask the user to enable its ScreenAgent accessibility service.
        android("/system/bin/input", "keyevent", "KEYCODE_SLEEP")
        return dict(ok=True)
    if action in ("airplane-on", "airplane-off"):
        android("/system/bin/cmd", "connectivity", "airplane-mode",
                "enable" if action == "airplane-on" else "disable")
        return dict(ok=True)
    if action not in ("caffeine-on", "caffeine-off"):
        raise ValueError
    current = screen_timeout()
    turning_on = action == "caffeine-on"
    if (current == KEEP_AWAKE) == turning_on:
        return dict(ok=True)
    if turning_on:
        # Save before changing the setting. Keep it through a service restart
        # or a failed attempt to restore the timeout.
        temp = TIMEOUT.with_suffix(".new")
        temp.write_text(current)
        temp.replace(TIMEOUT)
        target = KEEP_AWAKE
    else:
        target = TIMEOUT.read_text() if TIMEOUT.exists() else ""
        if not re.fullmatch(r"[0-9]{1,10}", target) or int(target) >= int(KEEP_AWAKE):
            return dict(error="No saved timeout. Set one in Android Display settings.")
    android("/system/bin/settings", "--user", "0", "put", "system", "screen_off_timeout", target)
    if screen_timeout() != target:
        return dict(error="Android did not apply the screen timeout.")
    if not turning_on:
        TIMEOUT.unlink()
    return dict(ok=True)


def players(listing, report):
    sessions = re.findall(r"(?m)^[ \t]*tag=(.+?)[, \t]+package=([\w.]+)[ \t]*$", listing)
    tags = Counter(tag for tag, _ in sessions)
    packages = Counter(package for _, package in sessions)
    numbers = Counter()
    result = []
    blocks = re.split(r"(?m)(?=^ *package=[\w.]+ *$)", report)
    for tag, package in sessions:
        if tags[tag] != 1 or len(tag) > 180 or not tag.isprintable():
            continue  # Android's monitor selects by tag alone.
        sources = [b for b in blocks if b.strip().split("\n")[0] == "package=" + package]
        if packages[package] > 1:
            sources = [s for s in sources if re.search(r"(?m)^ *tag=" + re.escape(tag) + r" *$", s)]
        info = sources[0] if len(sources) == 1 else ""
        desc = re.search(r"(?m)^ *metadata.*?description=(.*)$", info)
        playing = re.search(r"PlaybackState\s*\{state=(?:PLAYING\b|3\b)", info)
        key = sha256((tag + "\n" + package).encode()).hexdigest()[:24]
        numbers[package] += 1
        label = package.split(".")[-1]
        if packages[package] > 1:
            label += " " + str(numbers[package])
        result.append(dict(id=key, package=package, label=label, tag=tag, playing=bool(playing),
                           description=desc[1][:160] if desc else ""))
    return result[:20]


def media(data):
    listing = android("/system/bin/cmd", "media_session", "list-sessions")
    sessions = players(listing, android("/system/bin/dumpsys", "media_session"))
    if data["op"] == "players":
        return dict(items=[{k: v for k, v in row.items() if k != "tag"} for row in sessions])
    verb = data["action"]
    if verb not in ("play", "pause", "next", "previous"):
        raise ValueError
    row = next((s for s in sessions if s["id"] == data["id"]), None)
    if not row:
        return dict(error="Player closed. Select another.")
    response = subprocess.run(("/system/bin/cmd", "media_session", "monitor", row["tag"]),
                              input=verb + "\nq\n", capture_output=True, text=True, timeout=3, check=True)
    if response.stderr or re.search(r"(?i)error|invalid command|no session|not found", response.stdout):
        raise OSError
    return dict(message="Sent")


def store(data):
    target = data["id"]
    if len(target) > 180 or not re.fullmatch(r"[A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z][A-Za-z0-9_]*)+", target):
        raise ValueError
    app, link = {"play": ("com.aurora.store", "market://details?id="),
                 "fdroid": ("org.fdroid.fdroid", "https://f-droid.org/packages/")}[data["store"]]
    for uri in dict.fromkeys((link + target, "market://details?id=" + target)):
        try:
            result = android("/system/bin/cmd", "activity", "start-activity", "--user", "0",
                             "-a", "android.intent.action.VIEW", "-p", app, "-d", uri)
            if "Starting: Intent" in result and "Error" not in result:
                return dict(opened=True)
        except (OSError, subprocess.CalledProcessError):
            continue
    return dict(error="Store unavailable. Use the web link.")


class Control:
    def __init__(self):
        self.fresh = Fresh()
        self.quick_lock = threading.Lock()

    def handle(self, data):
        op = data["op"]
        if op == "players":
            return media(data)
        if op == "awake":
            return dict(enabled=screen_timeout() == KEEP_AWAKE)
        if op == "quick":
            with self.quick_lock:
                if not self.fresh.accept(data) or foreground() != b"ready":
                    return dict(error="Unlock and tap again on Home.")
                return quick(data["action"])
        if op not in ("status", "sessions", "prepare", "confirm", "terminal", "store", "media"):
            raise ValueError
        if op not in ("status", "sessions"):
            if not self.fresh.accept(data):
                return dict(error="Expired or repeated tap. Try again.")
            search = op in ("terminal", "store")
            if foreground(search=search) != b"ready":
                return dict(error="Unlock the phone and keep " + ("Search" if search else "Home") + " in front.")
        if op == "media":
            return media(data)
        if op == "store":
            return store(data)
        if op == "terminal":
            from launch import launch
            return launch(json.loads(CONFIG.read_text()), data["host"], data.get("session", ""))
        return ask(FLEET, account().pw_uid, data)


if __name__ == "__main__":
    from launch import listen
    if json.loads(CONFIG.read_text())["peers"]:
        threading.Thread(target=listen, daemon=True).start()
    serve(CONTROL, lambda: HUB.stat().st_uid or -1, Control().handle)
