"""Logos phone actions. The ADB client, keys and serial live on mjolnir."""

from html.parser import HTMLParser
import os
from pathlib import Path
import re
import subprocess
import time
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

PACKAGE = re.compile(r"[A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z][A-Za-z0-9_]*)+")
REBUILD = " A Logos rebuild can undo this change because it enforces the configured app list."


class Results(HTMLParser):
    def __init__(self, store):
        super().__init__()
        self.store = store
        self.apps = {}
        self.current = None

    def handle_starttag(self, tag, attrs):
        if tag != "a":
            return
        attrs = dict(attrs)
        url = urllib.parse.urlsplit(attrs.get("href") or "")
        self.current = None
        if self.store == "play" and url.path == "/store/apps/details":
            package = urllib.parse.parse_qs(url.query).get("id", [""])[0]
        elif self.store == "fdroid" and "/packages/" in url.path:
            package = url.path.rstrip("/").rsplit("/", 1)[-1]
        else:
            return
        if PACKAGE.fullmatch(package) and package not in self.apps:
            self.current = package
            self.apps[package] = attrs.get("aria-label") or ""

    def handle_data(self, data):
        if self.current and not self.apps[self.current] and data.strip():
            self.apps[self.current] = " ".join(data.split())[:120]

    def handle_endtag(self, tag):
        if tag == "a":
            self.current = None


def search(store, query):
    base = {"play": "https://play.google.com/store/search?c=apps&hl=en&q=",
            "fdroid": "https://search.f-droid.org/?lang=en&q="}[store]
    request = urllib.request.Request(base + urllib.parse.quote_plus(query), headers={"User-Agent": "Mozilla/5.0"})
    parser = Results(store)
    with urllib.request.urlopen(request, timeout=15) as response:
        parser.feed(response.read(4 * 1024 * 1024).decode(errors="replace"))
    return "\n".join(f"{name} ({app})" for app, name in list(parser.apps.items())[:20]) or \
        "No verified package names returned. Try another name or store."


def run(*command, timeout=20):
    result = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True, timeout=timeout)
    if result.returncode:
        raise ValueError(result.stdout.strip()[-400:] or f"{command[0]} failed.")
    return result.stdout.strip()


def adb(*args):
    return run("adb", "-s", os.environ["LOGOS_SERIAL"], *args, timeout=45)


def music(args):
    """MPD playback only. A raw MPD connection can also erase saved playlists."""
    if not os.environ.get("MPD_HOST"):
        raise ValueError("Use logos media for the active Android player.")
    if any(not part.isprintable() or part.startswith("-") for part in args):
        raise ValueError("Use an mpc playback command without options.")
    match args:
        case [] | [("status" | "current" | "playlist" | "play" | "pause" | "toggle" |
                    "stop" | "next" | "prev" | "volume" | "random" | "repeat" | "shuffle")]:
            pass
        case ["play", position] if position.isdecimal():
            pass
        case ["volume", value] if value.isdecimal() and 0 <= int(value) <= 100:
            pass
        case [("search" | "find"), ("any" | "title" | "album" | "artist" | "filename"), query] if query.strip():
            pass
        case [("insert" | "add"), path] if path and not path.startswith("/") and ":" not in path and ".." not in path.split("/"):
            pass
        case _:
            raise ValueError("Use mpc status, search any TEXT, playlist, insert PATH, add PATH, "
                             "play [POSITION], pause, toggle, stop, next, prev or volume [0-100].")
    return run("mpc", *args)


def packages(*flags):
    return {line[8:] for line in adb("shell", "pm", "list", "packages", "--user", "0", *flags).splitlines()
            if line.startswith("package:")}


def install_fdroid(package):
    # fdroidcl checks the download against its index. Never let it choose
    # which of the host's connected devices to install on.
    run("fdroidcl", "update", timeout=60)
    download = run("fdroidcl", "download", package, timeout=90)
    paths = re.findall(r"^APK available in (.+\.apk)$", download, re.M)
    if len(paths) != 1 or not Path(paths[0]).is_absolute():
        raise ValueError("F-Droid did not return one installable package.")
    adb("install", "--user", "0", paths[0])


def install_play(package, installed):
    store = next((name for name in ("com.android.vending", "com.aurora.store") if name in installed), None)
    if not store:
        raise ValueError("Neither Play Store nor Aurora Store is available on Logos.")
    uri = f"https://play.google.com/store/apps/details?id={package}"
    result = adb("shell", "am", "start", "-W", "-a", "android.intent.action.VIEW", "-d", uri, "-p", store)
    if "Status: ok" not in result:
        raise ValueError("The Play listing did not open on Logos.")
    # Only a free Install button on the requested listing is eligible.
    # Leave purchase, login and system confirmation screens to the owner.
    try:
        dump = adb("shell", "-tt", "uiautomator", "dump", "/dev/tty")
    except ValueError:
        return
    if "<hierarchy" not in dump or "</hierarchy>" not in dump:
        return
    try:
        root = ET.fromstring(dump[dump.index("<hierarchy"):dump.index("</hierarchy>") + 12])
    except ET.ParseError:
        return
    buttons = [node for node in root.iter("node") if node.get("package") == store
               and node.get("enabled") == "true"
               and (node.get("text") or node.get("content-desc")) in ("Install", "Yükle")]
    if len(buttons) != 1:
        return
    bounds = re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", buttons[0].get("bounds", ""))
    top = adb("shell", "dumpsys", "activity", "top").rsplit("ACTIVITY ", 1)[-1]
    if not bounds or not top.startswith(store + "/") or not re.search(re.escape(uri) + r"(?=\s|[}])", top):
        return
    left, upper, right, lower = map(int, bounds.groups())
    adb("shell", "input", "tap", str((left + right) // 2), str((upper + lower) // 2))
    for _ in range(10):
        time.sleep(2)
        if package in packages():
            return


def phone(args):
    match args:
        case ["search", ("play" | "fdroid") as store, query] if query.strip():
            return search(store, query)
        case ["call", number]:
            number = re.sub(r"[ ()-]", "", number)
            if not re.fullmatch(r"\+?[0-9]{3,15}", number):
                raise ValueError("Choose one telephone number with digits and an optional leading +.")
        case ["apps"] | ["apps", _] | ["media", ("play" | "pause" | "next" | "previous" | "stop")]:
            pass
        case ["install", ("play" | "fdroid"), package] | ["remove", package] if PACKAGE.fullmatch(package):
            pass
        case _:
            raise ValueError("Use logos call NUMBER, media play|pause|next|previous|stop, apps [filter], search play|fdroid QUERY, "
                             "install play|fdroid PACKAGE or remove PACKAGE.")

    run("adb", "connect", os.environ["LOGOS_SERIAL"], timeout=10)
    if adb("get-state") != "device":
        raise ValueError("Logos is offline or has not authorized mjolnir.")
    if args[0] == "media":
        adb("shell", "cmd", "media_session", "dispatch", args[1])
        return "Media command sent to the active player on Logos."
    if args[0] == "call":
        result = adb("shell", "am", "start", "-W", "-a", "android.intent.action.CALL", "-d", "tel:" + number)
        if "Status: ok" not in result:
            raise ValueError("Logos did not confirm starting the call.")
        return "Call requested on Logos. Connection to the other person is unconfirmed."
    if args[0] == "apps":
        query = args[1].casefold() if len(args) > 1 else ""
        return "\n".join(sorted(p for p in packages() if query in p.casefold())) or "No matching apps."
    if args[0] == "remove":
        if package not in packages("-3"):
            raise ValueError("Choose an installed user app by exact package name.")
        # Ask Android to retain the user's app data and cache.
        result = adb("shell", "pm", "uninstall", "-k", "--user", "0", package)
        if "Success" not in result or package in packages():
            raise ValueError(f"Removal of {package} was not confirmed.")
        return f"Removed {package} from Logos." + REBUILD
    installed = packages()
    if package in installed:
        return f"{package} is already installed."
    if args[1] == "fdroid":
        install_fdroid(package)
    else:
        install_play(package, installed)
    if package not in packages():
        return f"Installation of {package} is unconfirmed. Check Logos for a prompt." + REBUILD
    return f"Installed {package} on Logos." + REBUILD
