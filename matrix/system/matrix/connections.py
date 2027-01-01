"""Local desktop connections for matrix connections --json."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
import re
import subprocess
import sys

KINDS = ("wifi", "bluetooth", "speaker", "mic")
ADDRESS = re.compile(r"(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}")
AUDIO = {"speaker": "@DEFAULT_AUDIO_SINK@", "mic": "@DEFAULT_AUDIO_SOURCE@"}


class Unavailable(Exception):
    pass


def run(*args, stdin="", timeout=4):
    # Tool output can include prompts, addresses and private network details.
    # Only return the fields that the panel consumes.
    try:
        result = subprocess.run(args, input=stdin, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                encoding="utf-8", errors="replace", timeout=timeout,
                                env={**os.environ, "LC_ALL": "C.UTF-8", "NO_COLOR": "1"})
    except (OSError, subprocess.TimeoutExpired):
        return None
    return result.stdout if result.returncode == 0 else None


def wifi_rows(text):
    # BSSID first and SSID last so colons and backslashes in names survive.
    networks = {}
    for line in text.splitlines():
        if len(line) < 18 or line[17] != ":" or not ADDRESS.fullmatch(line[:17]):
            continue
        fields = line[18:].split(":", 3)
        if len(fields) != 4:
            continue
        active, signal, security, name = fields
        if not name or not signal.isdigit():
            continue
        security = security.strip()
        locked = security not in ("", "--")
        row = dict(id=line[:17], name=name, active=active == "yes", signal=int(signal),
                   locked=locked, detail=security if locked else "Open")
        key = name, security
        if key not in networks or (row["active"], row["signal"]) > (networks[key]["active"], networks[key]["signal"]):
            networks[key] = row
    return sorted(networks.values(), key=lambda item: (not item["active"], -item["signal"]))


def wifi_list(rescan=False):
    return run("nmcli", "--terse", "--escape", "no", "--fields", "BSSID,ACTIVE,SIGNAL,SECURITY,SSID",
               "device", "wifi", "list", "--rescan", "yes" if rescan else "no", timeout=15 if rescan else 4)


def wifi():
    status = (run("nmcli", "radio", "wifi") or "").strip()
    if status not in ("enabled", "disabled"):
        return None
    on = status == "enabled"
    return dict(on=on, items=wifi_rows(wifi_list() or "") if on else [])


def bt_power():
    status = run("bluetoothctl", "show") or ""
    match = re.search(r"Powered:\s*(yes|no)\b", status)
    return match[1] == "yes" if match else None


def bt_devices(*filters):
    data = run("bluetoothctl", "devices", *filters) or ""
    return {addr: name for addr, name in re.findall(r"^Device (\S+) (.+)$", data, re.M)
            if ADDRESS.fullmatch(addr)}


def bluetooth():
    power = bt_power()
    if power is None:
        return None
    if not power:
        return dict(on=False, items=[])
    connected = bt_devices("Connected")
    paired = bt_devices("Paired")
    devices = {**bt_devices(), **paired, **connected}
    items = [dict(id=addr, name=name, active=addr in connected,
                  detail="Paired" if addr in paired else "Nearby") for addr, name in devices.items()]
    items.sort(key=lambda i: (not i["active"], i["id"] not in paired, i["name"].casefold()))
    return dict(on=True, items=items)


def audio_nodes():
    nodes = {"speaker": [], "mic": []}
    try:
        graph = json.loads(run("pw-dump") or "[]")
    except ValueError:
        return nodes
    for obj in graph:
        if obj.get("type") != "PipeWire:Interface:Node":
            continue
        props = obj["info"]["props"]
        kind = {"Audio/Sink": "speaker", "Audio/Source": "mic"}.get(props.get("media.class"))
        if kind:
            name = props.get("node.description") or props.get("node.nick") or props.get("node.name")
            if name:
                nodes[kind].append(dict(id=str(obj["id"]), name=name, detail=props.get("node.nick") or ""))
    return nodes


def audio():
    result = dict.fromkeys(AUDIO)
    for kind, items in audio_nodes().items():
        if not items:
            continue
        target = AUDIO[kind]
        volume = run("wpctl", "get-volume", target)
        current = re.search(r"^id (\d+),", run("wpctl", "inspect", target) or "", re.M)
        for item in items:
            item["active"] = bool(current and current[1] == item["id"])
        result[kind] = dict(on=None if not volume else "[MUTED]" not in volume, items=items)
    return result


def tailscale():
    try:
        status = json.loads(run("tailscale", "status", "--json") or "{}")
    except ValueError:
        return None
    state = status.get("BackendState")
    if state in ("Running", "Starting", "Stopped"):
        return dict(on=state != "Stopped", detail=state)
    return None


def snapshot():
    with ThreadPoolExecutor(max_workers=4) as pool:
        wireless, blue, sound, tail = pool.map(lambda f: f(), (wifi, bluetooth, audio, tailscale))
    return dict(wifi=wireless, bluetooth=blue, tailscale=tail, **sound)


def bt_command(*args, timeout=10):
    text = run("bluetoothctl", *args, timeout=timeout)
    if text is None or re.search(r"Failed to|No default controller|not available|org\.bluez\.Error", text):
        raise Unavailable("Bluetooth request failed")


def scan(kind):
    if kind == "wifi":
        if wifi_list(True) is None:
            raise Unavailable("Wi-Fi scan unavailable")
    else:
        power = bt_power()
        if power is None:
            raise Unavailable("Bluetooth unavailable")
        if not power:
            bt_command("power", "on")
        bt_command("--timeout", "6", "scan", "on", timeout=10)


def toggle(kind):
    if kind in AUDIO:
        ok = run("wpctl", "set-mute", AUDIO[kind], "toggle")
    elif kind == "bluetooth":
        power = bt_power()
        if power is None:
            raise Unavailable("Bluetooth unavailable")
        return bt_command("power", "off" if power else "on")
    elif kind == "wifi":
        state = (run("nmcli", "radio", "wifi") or "").strip()
        if state not in ("enabled", "disabled"):
            raise Unavailable("Wi-Fi unavailable")
        ok = run("nmcli", "radio", "wifi", "off" if state == "enabled" else "on")
    else:
        state = tailscale()
        if state is None:
            raise Unavailable("Check Tailscale sign-in")
        args = ["down"] if state["on"] else ["up", "--timeout=8s"]
        ok = run("tailscale", *args, timeout=10)
        if ok is None:
            raise Unavailable("Check Tailscale sign-in and operator permissions")
    if ok is None:
        raise Unavailable("Could not change this setting")


def select(kind, ident, password=None):
    if kind in AUDIO:
        if not any(node["id"] == ident for node in audio_nodes()[kind]):
            raise Unavailable("Audio device no longer available")
        if run("wpctl", "set-default", ident) is None:
            raise Unavailable("Could not select audio device")
    elif kind in ("wifi", "bluetooth") and ADDRESS.fullmatch(ident):
        if kind == "bluetooth":
            bt_command("--timeout", "20", "connect", ident, timeout=23)
            return
        # Try saved credentials first. The second attempt uses nmcli's stdin
        # prompt so the passphrase never appears in a process argument.
        if password is not None and any(c in password for c in "\r\n\0"):
            raise Unavailable("Invalid Wi-Fi password")
        args = ["--ask"] if password is not None else []
        ok = run("nmcli", "--wait", "25", *args, "device", "wifi", "connect", ident,
                 stdin=password + "\n" if password is not None else "", timeout=28)
        if ok is None:
            if password is None and any(r["id"] == ident and r["locked"] for r in wifi_rows(wifi_list() or "")):
                return {"passwordRequired": True}
            raise Unavailable("Wi-Fi connection failed. Check the network and credentials.")
    else:
        raise Unavailable("Invalid device selection")


def main():
    parser = argparse.ArgumentParser(prog="matrix connections")
    parser.add_argument("--json", action="store_true", required=True)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--scan", choices=["wifi", "bluetooth"])
    group.add_argument("--toggle", choices=[*KINDS, "tailscale"])
    group.add_argument("--select", nargs=2, metavar=("KIND", "ID"))
    parser.add_argument("--password-stdin", action="store_true")
    args = parser.parse_args()
    if args.password_stdin and (not args.select or args.select[0] != "wifi"):
        parser.error("--password-stdin requires --select wifi ID")
    try:
        result = None
        if args.select:
            result = select(*args.select, sys.stdin.readline().rstrip("\r\n") if args.password_stdin else None)
        elif args.toggle:
            toggle(args.toggle)
        elif args.scan:
            scan(args.scan)
        else:
            result = snapshot()
        print(json.dumps(result or {"ok": True}))
    except Unavailable as error:
        print(json.dumps({"error": str(error)}))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
