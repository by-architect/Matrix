"""Local Android operations. This process has no HTTP listener or SSH key handling."""

from collections import Counter
from hashlib import sha256
import json
import re
import subprocess
import threading

from dial import android, foreground
from local import CONFIG, CONTROL, FLEET, HUB, Fresh, account, ask, serve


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

    def handle(self, data):
        op = data["op"]
        if op == "players":
            return media(data)
        if op not in ("status", "sessions", "prepare", "confirm", "terminal", "store", "media"):
            raise ValueError
        if op not in ("status", "sessions"):
            if not self.fresh.accept(data):
                return dict(error="Expired or repeated tap. Try again.")
            if foreground() != b"ready":
                return dict(error="Unlock the phone and keep Home in front.")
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
