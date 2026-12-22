#!/usr/bin/env python3
"""matrix-agent-host: what the agent may do on this machine, and nothing else.

The agent tools (modules/server/agent-tools) reach this machine over SSH with
their own key, and that key's authorized_keys line forces this program: the
command the other side sent arrives in SSH_ORIGINAL_COMMAND and is never run
by a shell. It must be `<action> <base64 JSON arguments>`, the action must be
one of the handlers below and switched on for this host, and every argument is
checked by the handler that uses it. The answer is one JSON object on stdout:
{"ok": true, "text": "..."} or {"ok": false, "error": "..."}.

Runs as the machine's own user, so it sees what that user sees: their files,
their user services, `matrix` and `sm`. Power and USB actions go through
logind and udisks, which a polkit rule from the agent-host module allows for
this user.

Text, not data, goes back: each handler writes the few lines a person would
want read out, because the reader is a small model with a small context.

Long work (a virus scan, a video conversion, a music download) runs as a
background job under the user's systemd and is asked about later by its id.
"""

import base64
import datetime
import fnmatch
import glob
import json
import os
import re
import secrets
import shutil
import socket
import subprocess
import sys
import time

CONFIG = {}


class Refused(Exception):
    """The request was understood and declined, or failed; said to the agent."""


# ---------------------------------------------------------------------------
# Plumbing
# ---------------------------------------------------------------------------


def run(argv, timeout=30, check=False, env=None, input_text=None):
    """Run a command without a shell. Returns (exit status, output)."""
    merged = dict(os.environ)
    merged.update({"NO_COLOR": "1", "MATRIX_COLOR": "never", "SYSTEMD_COLORS": "0",
                   "LC_ALL": "C.UTF-8", "SYSTEMD_PAGER": "", "PAGER": "cat"})
    if env:
        merged.update(env)
    try:
        done = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              timeout=timeout, env=merged, input=input_text,
                              text=True, errors="replace")
    except FileNotFoundError:
        raise Refused(f"{argv[0]} is not installed on {CONFIG['host']}")
    except subprocess.TimeoutExpired:
        raise Refused(f"{' '.join(argv[:3])} took longer than {timeout}s")
    if check and done.returncode != 0:
        raise Refused(f"{argv[0]} failed: {clip(done.stdout.strip(), 600)}")
    return done.returncode, done.stdout


def have(command):
    return shutil.which(command) is not None


def clip(text, limit=6000):
    text = str(text)
    if len(text) <= limit:
        return text
    return text[:limit].rstrip() + f"\n… cut at {limit} characters ({len(text)} in all)."


def human_size(size):
    size = float(size)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if size < 1024 or unit == "TB":
            return f"{size:.0f} {unit}" if unit == "B" else f"{size:.1f} {unit}"
        size /= 1024
    return f"{size:.1f} TB"


def when(epoch, with_date=True):
    moment = datetime.datetime.fromtimestamp(float(epoch))
    return moment.strftime("%a %d %b %H:%M" if with_date else "%H:%M")


def seconds_of(text, default=86400):
    """'90m', '5h', '2d', '1w' -> seconds; a bare number is hours."""
    if not text:
        return default
    match = re.match(r"^\s*(\d+(?:\.\d+)?)\s*([a-z]*)\s*$", str(text).lower())
    if not match:
        raise Refused(f"cannot read {text!r} as a length of time; use e.g. 30m, 5h, 2d")
    amount, unit = float(match.group(1)), match.group(2) or "h"
    for prefix, scale in (("mi", 60), ("m", 60), ("s", 1), ("h", 3600), ("d", 86400), ("w", 604800)):
        if unit.startswith(prefix):
            return int(amount * scale)
    raise Refused(f"unknown unit {unit!r}; use m, h, d or w")


def home_path(path, default=""):
    """A user path made absolute: ~ expanded, relative ones under home."""
    path = (path or default or "~").strip()
    path = os.path.expanduser(path)
    if not os.path.isabs(path):
        path = os.path.join(CONFIG["home"], path)
    return os.path.normpath(path)


def shown(path):
    """A path as a person reads it, with ~ for the home folder."""
    home = CONFIG["home"]
    if path == home:
        return "~"
    if path.startswith(home + "/"):
        return "~" + path[len(home):]
    return path


def read_denied(path):
    """True for files whose contents never go to the agent (keys, secrets)."""
    real = os.path.realpath(path)
    for pattern in CONFIG.get("denyRead", []):
        expanded = os.path.expanduser(pattern)
        if fnmatch.fnmatch(real, expanded) or fnmatch.fnmatch(path, expanded):
            return True
    return False


def journal(args, timeout=30):
    """journalctl -o json lines as dicts."""
    code, out = run(["journalctl", "--no-pager", "-o", "json", *args], timeout=timeout)
    records = []
    for line in out.splitlines():
        try:
            records.append(json.loads(line))
        except ValueError:
            continue
    return records


def record_time(record):
    return int(record.get("__REALTIME_TIMESTAMP", "0")) / 1_000_000


def message_of(record):
    message = record.get("MESSAGE", "")
    if isinstance(message, list):  # journald stores non-UTF-8 as bytes
        message = bytes(message).decode(errors="replace")
    return message


# ---------------------------------------------------------------------------
# Jobs: long work under the user's systemd, asked about by id
# ---------------------------------------------------------------------------


def jobs_dir():
    path = os.path.expanduser("~/.local/state/matrix-agent/jobs")
    os.makedirs(path, exist_ok=True)
    return path


def start_job(kind, argv, cwd=None, done_note=""):
    job = f"{kind}-{datetime.datetime.now():%m%d-%H%M%S}-{secrets.token_hex(2)}"
    meta = {"id": job, "kind": kind, "argv": argv, "cwd": cwd or CONFIG["home"],
            "started": time.time(), "state": "running", "note": done_note}
    with open(os.path.join(jobs_dir(), job + ".json"), "w", encoding="utf-8") as handle:
        json.dump(meta, handle)
    # PATH passed on: the user's systemd has its own, without the commands
    # this program was started with.
    code, out = run(["systemd-run", "--user", "--quiet", "--collect",
                     f"--unit=matrix-agent-job-{job}",
                     "--property=TimeoutStartSec=12h",
                     f"--setenv=PATH={os.environ.get('PATH', '')}",
                     "--", sys.executable, os.path.abspath(__file__), "--config",
                     CONFIG["_path"], "--job", job], timeout=20)
    if code != 0:
        raise Refused(f"could not start the job: {clip(out.strip(), 400)}")
    return job


def run_job(job):
    """The job's own process: run it, keep the end of its output, record how it ended."""
    path = os.path.join(jobs_dir(), job + ".json")
    with open(path, encoding="utf-8") as handle:
        meta = json.load(handle)
    try:
        done = subprocess.run(meta["argv"], cwd=meta["cwd"], stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True, errors="replace")
        meta["exit"] = done.returncode
        meta["output"] = done.stdout[-4000:]
    except OSError as error:
        meta["exit"] = 127
        meta["output"] = str(error)
    meta["state"] = "done" if meta["exit"] == 0 else "failed"
    meta["finished"] = time.time()
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(meta, handle)


def job_status(job):
    if not re.fullmatch(r"[a-z]+-\d{4}-\d{6}-[0-9a-f]{4}", job or ""):
        listing = sorted(glob.glob(os.path.join(jobs_dir(), "*.json")), key=os.path.getmtime)[-8:]
        if not listing:
            return "No jobs have run on this machine."
        rows = []
        for path in reversed(listing):
            with open(path, encoding="utf-8") as handle:
                meta = json.load(handle)
            rows.append(f"{meta['id']}: {meta['kind']}, {meta['state']}, started {when(meta['started'])}")
        return "Recent jobs:\n" + "\n".join(rows)
    path = os.path.join(jobs_dir(), job + ".json")
    if not os.path.exists(path):
        raise Refused(f"no job {job} on {CONFIG['host']}")
    with open(path, encoding="utf-8") as handle:
        meta = json.load(handle)
    took = (meta.get("finished") or time.time()) - meta["started"]
    head = f"Job {job} ({meta['kind']}): {meta['state']}, {int(took // 60)}m {int(took % 60)}s"
    if meta["state"] == "running":
        code, out = run(["systemctl", "--user", "is-active", f"matrix-agent-job-{job}.service"], 10)
        if out.strip() not in ("active", "activating"):
            head += " (its process is gone without saying how it ended)"
        return head
    output = meta.get("output", "").strip()
    note = meta.get("note", "")
    return head + (f"\n{note}" if note and meta["state"] == "done" else "") + (
        f"\nLast output:\n{clip(output, 2500)}" if output else "")


# ---------------------------------------------------------------------------
# info
# ---------------------------------------------------------------------------


def battery():
    rows = []
    for supply in sorted(glob.glob("/sys/class/power_supply/*")):
        def read(name):
            try:
                with open(os.path.join(supply, name), encoding="utf-8") as handle:
                    return handle.read().strip()
            except OSError:
                return ""
        kind = read("type")
        if kind == "Battery" and read("scope") != "Device":
            rows.append(f"{os.path.basename(supply)}: {read('capacity')}% {read('status').lower()}"
                        + (f", health {read('capacity_level').lower()}" if read("capacity_level") else ""))
        elif kind == "Mains":
            rows.append(f"charger: {'plugged in' if read('online') == '1' else 'not plugged in'}")
    return "\n".join(rows) or "No battery (a desktop or server)."


def network():
    rows = []
    if have("nmcli"):
        code, out = run(["nmcli", "-t", "-f", "DEVICE,TYPE,STATE,CONNECTION", "device"], 15)
        for line in out.splitlines():
            parts = line.split(":")
            if len(parts) >= 4 and parts[2] == "connected":
                rows.append(f"{parts[0]} ({parts[1]}): {parts[3]}")
        code, out = run(["nmcli", "-t", "-f", "ACTIVE,SSID,SIGNAL,SECURITY", "device", "wifi"], 15)
        for line in out.splitlines():
            parts = line.split(":")
            if parts and parts[0] == "yes":
                rows.append(f"Wi-Fi: {parts[1]} (signal {parts[2]}%, {parts[3] or 'open'})")
    code, out = run(["ip", "-br", "-4", "address"], 10)
    addresses = [" ".join(line.split()) for line in out.splitlines()
                 if line.split() and line.split()[0] != "lo"]
    if addresses:
        rows.append("Addresses: " + "; ".join(addresses))
    code, out = run(["ip", "route", "show", "default"], 10)
    if out.strip():
        rows.append("Default route: " + out.strip().splitlines()[0])
    return "\n".join(rows) or "No network information."


def curl_json(url, timeout=12):
    code, out = run(["curl", "-fsS", "--max-time", str(timeout), "-H", "Accept: application/json", url],
                    timeout + 3)
    if code != 0:
        raise Refused(f"cannot reach {url}: {clip(out.strip(), 200)}")
    return json.loads(out)


def public_ip():
    try:
        data = curl_json("https://ipinfo.io/json")
        place = ", ".join(x for x in (data.get("city"), data.get("region"), data.get("country")) if x)
        return (f"Public address {data.get('ip')}: {place}; network {data.get('org', '?')}; "
                f"time zone {data.get('timezone', '?')}")
    except (Refused, ValueError):
        data = curl_json("http://ip-api.com/json/")
        return f"Public address {data.get('query')}: {data.get('city')}, {data.get('country')}; {data.get('isp')}"


def internet():
    rows = []
    for name in ("cloudflare.com", "github.com"):
        started = time.monotonic()
        try:
            socket.setdefaulttimeout(8)
            socket.getaddrinfo(name, 443)
            rows.append(f"DNS {name}: ok ({(time.monotonic() - started) * 1000:.0f} ms)")
        except OSError as error:
            rows.append(f"DNS {name}: FAILED ({error})")
    for url in ("https://www.google.com/generate_204", "https://1.1.1.1/cdn-cgi/trace"):
        code, out = run(["curl", "-o", "/dev/null", "-sS", "--max-time", "10", "-w",
                         "%{http_code} %{time_total}", url], 15)
        if code == 0:
            status, seconds = out.split()
            rows.append(f"HTTP {url.split('/')[2]}: {status} in {float(seconds) * 1000:.0f} ms")
        else:
            rows.append(f"HTTP {url.split('/')[2]}: FAILED ({clip(out.strip(), 120)})")
    failed = sum("FAILED" in r for r in rows)
    verdict = ("Internet works" if not failed else
               "No internet" if failed == len(rows) else "Internet partly works")
    return f"{verdict} on {CONFIG['host']}.\n" + "\n".join(rows)


def uptime():
    with open("/proc/uptime", encoding="utf-8") as handle:
        seconds = float(handle.read().split()[0])
    booted = time.time() - seconds
    days, rest = divmod(int(seconds), 86400)
    hours, rest = divmod(rest, 3600)
    with open("/proc/loadavg", encoding="utf-8") as handle:
        load = " ".join(handle.read().split()[:3])
    return f"Up {days}d {hours}h {rest // 60}m, since {when(booted)}. Load {load}."


def power_history(since):
    """When the machine was on, asleep and off, newest last."""
    start = time.time() - seconds_of(since)
    events = []
    code, out = run(["journalctl", "--list-boots", "-o", "json", "--no-pager"], 20)
    try:
        boots = json.loads(out) if out.strip().startswith("[") else []
    except ValueError:
        boots = []
    for boot in boots:
        first = boot.get("first_entry", 0) / 1_000_000
        last = boot.get("last_entry", 0) / 1_000_000
        if last >= start:
            events.append((first, "switched on (boot)"))
            if boot is not boots[-1]:
                events.append((last, "switched off (last record of that boot)"))
    for record in journal(["--since", f"@{int(start)}", "-t", "systemd-sleep", "-t", "systemd-logind"], 30):
        text = message_of(record)
        lowered = text.lower()
        if "entering sleep state" in lowered or "performing sleep operation" in lowered:
            events.append((record_time(record), "went to sleep: " + text))
        elif "returned from sleep" in lowered or "system resumed" in lowered:
            events.append((record_time(record), "woke up: " + text))
        elif "lid closed" in lowered or "lid opened" in lowered or "power key pressed" in lowered:
            events.append((record_time(record), text))
    events = sorted(e for e in events if e[0] >= start)
    head = f"{CONFIG['host']} since {when(start)}:"
    if not events:
        return head + " no boots, sleeps or wakes recorded; it was on the whole time" + (
            "" if boots else " (or its journal could not be read)") + ".\n" + uptime()
    return head + "\n" + "\n".join(f"{when(t)}  {what}" for t, what in events[-40:])


def disks():
    code, out = run(["df", "-h", "--output=source,fstype,size,used,avail,pcent,target",
                     "-x", "tmpfs", "-x", "devtmpfs", "-x", "efivarfs", "-x", "overlay",
                     "-x", "squashfs", "-x", "ramfs"], 20)
    return out.strip()


def memory():
    info = {}
    with open("/proc/meminfo", encoding="utf-8") as handle:
        for line in handle:
            key, _, value = line.partition(":")
            info[key] = int(value.split()[0]) * 1024
    used = info["MemTotal"] - info["MemAvailable"]
    swap_used = info.get("SwapTotal", 0) - info.get("SwapFree", 0)
    return (f"Memory: {human_size(used)} used of {human_size(info['MemTotal'])} "
            f"({human_size(info['MemAvailable'])} available). Swap: {human_size(swap_used)} of "
            f"{human_size(info.get('SwapTotal', 0))}.")


def temperature():
    rows = []
    for sensor in sorted(glob.glob("/sys/class/hwmon/hwmon*")):
        try:
            name = open(os.path.join(sensor, "name"), encoding="utf-8").read().strip()
        except OSError:
            continue
        readings = []
        for path in sorted(glob.glob(os.path.join(sensor, "temp*_input"))):
            try:
                value = int(open(path, encoding="utf-8").read().strip()) / 1000
            except (OSError, ValueError):
                continue
            label_path = path.replace("_input", "_label")
            label = open(label_path, encoding="utf-8").read().strip() if os.path.exists(label_path) else ""
            readings.append(f"{label or os.path.basename(path)[:-6]} {value:.0f}°C")
        if readings:
            rows.append(f"{name}: " + ", ".join(readings[:6]))
    if have("nvidia-smi"):
        code, out = run(["nvidia-smi", "--query-gpu=name,temperature.gpu,utilization.gpu",
                         "--format=csv,noheader"], 15)
        if code == 0 and out.strip():
            rows.append("GPU: " + out.strip())
    return "\n".join(rows) or "No temperature sensors readable."


def failed_services():
    rows = []
    for scope, label in ((["--system"], "system"), (["--user"], "user")):
        code, out = run(["systemctl", *scope, "--failed", "--no-legend", "--plain"], 15)
        if code != 0:
            rows.append(f"{label}: cannot ask systemd ({clip(out.strip(), 120)})")
            continue
        units = [line.split()[0] for line in out.splitlines() if line.strip()]
        rows.append(f"{label}: " + (", ".join(units) if units else "none failed"))
    return "Failed services on " + CONFIG["host"] + ":\n" + "\n".join(rows)


SSH_ACCEPTED = re.compile(r"Accepted (\S+) for (\S+) from (\S+) port \d+")
SSH_FAILED = re.compile(r"(Failed \S+ for (?:invalid user )?(\S+)|Invalid user (\S+)) from (\S+)")


def ssh_logins(since):
    start = time.time() - seconds_of(since)
    accepted, failed = [], {}
    for record in journal(["--since", f"@{int(start)}", "-t", "sshd", "-t", "sshd-session"], 40):
        text = message_of(record)
        hit = SSH_ACCEPTED.search(text)
        if hit:
            accepted.append(f"{when(record_time(record))}  {hit.group(2)} from {hit.group(3)} ({hit.group(1)})")
            continue
        miss = SSH_FAILED.search(text)
        if miss:
            source = miss.group(4)
            failed[source] = failed.get(source, 0) + 1
    rows = [f"SSH logins on {CONFIG['host']} since {when(start)}:"]
    rows += accepted[-25:] or ["none accepted"]
    if failed:
        rows.append("Refused attempts: " + ", ".join(f"{ip} x{n}" for ip, n in
                                                       sorted(failed.items(), key=lambda x: -x[1])[:15]))
    else:
        rows.append("No refused attempts.")
    if not accepted and not failed:
        code, out = run(["journalctl", "-n", "1", "-t", "sshd", "--no-pager", "-q"], 10)
        if "No journal files" in out or "permission" in out.lower():
            rows.append("(the journal could not be read as this user)")
    return "\n".join(rows)


def sessions():
    code, out = run(["loginctl", "list-sessions", "--json=short"], 10)
    try:
        listed = json.loads(out) if code == 0 else None
    except ValueError:
        listed = None
    if listed is None:
        raise Refused(f"cannot read the login sessions: {clip(out.strip(), 200)}")
    rows = []
    for entry in listed:
        session = str(entry.get("session", ""))
        code, detail = run(["loginctl", "show-session", session, "-p", "Name", "-p", "Remote",
                            "-p", "RemoteHost", "-p", "Service", "-p", "TTY", "-p", "Class",
                            "-p", "State", "-p", "Timestamp"], 10)
        fields = dict(line.split("=", 1) for line in detail.splitlines() if "=" in line)
        if code != 0 or fields.get("Class", "").startswith("manager"):
            continue
        where = f"from {fields.get('RemoteHost')}" if fields.get("Remote") == "yes" else "on this machine"
        rows.append(f"{fields.get('Name')} via {fields.get('Service') or '?'} "
                    f"{fields.get('TTY') or ''} {where}, {fields.get('State')}, since {fields.get('Timestamp')}")
    return f"Logged in on {CONFIG['host']} now:\n" + ("\n".join(rows) or "nobody")


def open_ports():
    code, out = run(["ss", "-Hltnu"], 10)
    rows = set()
    for line in out.splitlines():
        parts = line.split()
        if len(parts) < 5:
            continue
        proto, local = parts[0], parts[4]
        address, _, port = local.rpartition(":")
        address = address.strip("[]")
        if address.startswith("127.") or address in ("::1",) or address.endswith("%lo"):
            continue
        scope = ("every network card" if address in ("0.0.0.0", "*", "::")
                 else f"{address} only")
        rows.add((int(port) if port.isdigit() else 0, f"{proto} {port} on {scope}"))
    lines = [text for _, text in sorted(rows)]
    return (f"Listening on {CONFIG['host']} (the firewall decides what other machines reach; "
            "on these hosts only the tailnet gets through):\n" + "\n".join(lines))


def sudo_use(since):
    start = time.time() - seconds_of(since)
    rows = []
    for record in journal(["--since", f"@{int(start)}", "-t", "sudo"], 30):
        text = message_of(record)
        if "COMMAND=" in text:
            user = text.split(":", 1)[0].strip()
            command = text.split("COMMAND=", 1)[1]
            rows.append(f"{when(record_time(record))}  {user}: {command[:160]}")
        elif "incorrect password" in text or "NOT in sudoers" in text:
            rows.append(f"{when(record_time(record))}  REFUSED: {text[:160]}")
    return f"sudo on {CONFIG['host']} since {when(start)}:\n" + ("\n".join(rows[-30:]) or "not used")


def action_info(args):
    what = str(args.get("what") or "summary")
    since = args.get("since") or "24h"
    if what == "summary":
        parts = [f"{CONFIG['host']}: " + uptime(), battery(), network(), memory()]
        code, out = run(["df", "-h", "--output=target,pcent,avail", "/", CONFIG["home"]], 10)
        # One line per filesystem: a home on / would be listed twice.
        disks = list(dict.fromkeys(" ".join(l.split()) for l in out.splitlines()[1:]))
        parts.append("Disk (mount, used, free): " + "; ".join(disks))
        parts.append(failed_services())
        return "\n".join(parts)
    handlers = {
        "battery": battery, "network": network, "public_ip": public_ip, "internet": internet,
        "uptime": uptime, "disks": disks, "memory": memory, "temperature": temperature,
        "failed_services": failed_services, "sessions": sessions, "open_ports": open_ports,
    }
    if what in handlers:
        return handlers[what]()
    if what == "power_history":
        return power_history(since)
    if what == "ssh_logins":
        return ssh_logins(since)
    if what == "sudo":
        return sudo_use(since)
    if what == "job":
        return job_status(str(args.get("job") or ""))
    raise Refused(f"unknown what={what}")


# ---------------------------------------------------------------------------
# files
# ---------------------------------------------------------------------------


SKIP_DIRS = {".git", "node_modules", ".cache", "__pycache__", ".direnv", ".gradle",
             "proc", "sys", "Trash", ".npm", ".cargo", "go"}


def describe_entry(path, entry_stat, is_dir):
    stamp = when(entry_stat.st_mtime)
    if is_dir:
        return f"{os.path.basename(path)}/  (folder, {stamp})"
    return f"{os.path.basename(path)}  ({human_size(entry_stat.st_size)}, {stamp})"


def files_list(path, limit):
    if not os.path.isdir(path):
        raise Refused(f"{shown(path)} is not a folder")
    entries = []
    with os.scandir(path) as scan:
        for entry in scan:
            try:
                stat = entry.stat(follow_symlinks=False)
                is_dir = entry.is_dir(follow_symlinks=True)
            except OSError:
                continue
            entries.append((not is_dir, entry.name.lower(), describe_entry(entry.path, stat, is_dir)))
    entries.sort()
    rows = [text for _, _, text in entries]
    head = f"{shown(path)}: {len(rows)} entries"
    more = f"\n… and {len(rows) - limit} more" if len(rows) > limit else ""
    return head + "\n" + "\n".join(rows[:limit]) + more


def files_find(path, pattern, limit):
    if not os.path.isdir(path):
        raise Refused(f"{shown(path)} is not a folder")
    globbing = any(c in pattern for c in "*?[")
    needle = pattern.lower()
    found, visited, deadline = [], 0, time.monotonic() + 40
    for root, dirs, files in os.walk(path):
        dirs[:] = [d for d in dirs if d not in SKIP_DIRS and not (d.startswith(".") and not pattern.startswith("."))]
        for name in dirs + files:
            visited += 1
            hit = fnmatch.fnmatch(name.lower(), needle) if globbing else needle in name.lower()
            if hit:
                full = os.path.join(root, name)
                found.append(shown(full) + ("/" if name in dirs else ""))
                if len(found) >= limit:
                    return (f"First {limit} matches for {pattern!r} under {shown(path)} "
                            "(there may be more; narrow the folder):\n" + "\n".join(found))
        if time.monotonic() > deadline or visited > 400_000:
            return (f"Stopped after looking at {visited} entries; matches so far for {pattern!r}:\n"
                    + ("\n".join(found) or "none") + "\nSearch a smaller folder for a full answer.")
    return f"{len(found)} matches for {pattern!r} under {shown(path)}:\n" + ("\n".join(found) or "none")


def files_info(path):
    if not os.path.lexists(path):
        raise Refused(f"{shown(path)} does not exist")
    stat = os.stat(path)
    rows = [f"{shown(path)}", f"modified {when(stat.st_mtime)}, created/changed {when(stat.st_ctime)}"]
    if os.path.islink(path):
        rows.append(f"link to {os.readlink(path)}")
    if os.path.isdir(path):
        try:
            rows.append(f"folder with {len(os.listdir(path))} entries")
        except OSError as error:
            rows.append(f"folder (cannot list: {error.strerror})")
    else:
        rows.append(f"size {human_size(stat.st_size)}")
        if have("file"):
            code, out = run(["file", "-b", path], 10)
            rows.append(out.strip())
    return "\n".join(rows)


def files_read(path):
    if read_denied(path):
        raise Refused(f"{shown(path)} holds keys or secrets; its contents are never read out")
    if os.path.isdir(path):
        raise Refused(f"{shown(path)} is a folder; use op=list")
    with open(path, "rb") as handle:
        data = handle.read(200_000)
    if b"\x00" in data[:8000]:
        raise Refused(f"{shown(path)} is not a text file; op=info describes it")
    text = data.decode("utf-8", errors="replace")
    return f"{shown(path)}:\n" + clip(text, 12000)


def files_recent(path, limit):
    if not os.path.isdir(path):
        raise Refused(f"{shown(path)} is not a folder")
    entries = []
    for root, dirs, files in os.walk(path):
        depth = root[len(path):].count(os.sep)
        if depth >= 2:
            dirs[:] = []
        dirs[:] = [d for d in dirs if not d.startswith(".")]
        for name in files:
            full = os.path.join(root, name)
            try:
                stat = os.stat(full)
            except OSError:
                continue
            entries.append((stat.st_mtime, full, stat.st_size))
    entries.sort(reverse=True)
    rows = [f"{when(t)}  {shown(p)}  ({human_size(s)})" for t, p, s in entries[:limit]]
    return f"Newest files in {shown(path)}:\n" + ("\n".join(rows) or "none")


def files_usage(path, limit):
    if not os.path.isdir(path):
        raise Refused(f"{shown(path)} is not a folder")
    code, out = run(["du", "-x", "-k", "--max-depth=1", path], 80)
    rows = []
    for line in out.splitlines():
        parts = line.split("\t", 1)
        if len(parts) == 2 and parts[0].isdigit():
            rows.append((int(parts[0]) * 1024, parts[1]))
    rows.sort(reverse=True)
    lines = [f"{human_size(size):>9}  {shown(p)}" for size, p in rows[:limit + 1]]
    note = "" if code == 0 else "\n(some folders could not be read)"
    return f"Space used under {shown(path)}:\n" + "\n".join(lines) + note


def files_scan(path):
    if not os.path.exists(path):
        raise Refused(f"{shown(path)} does not exist")
    if have("clamdscan") and os.path.exists("/run/clamav/clamd.ctl"):
        argv = ["clamdscan", "--multiscan", "--fdpass", "--infected", path]
    elif have("clamscan"):
        argv = ["clamscan", "-r", "--infected", path]
    else:
        raise Refused(f"no virus scanner (ClamAV) on {CONFIG['host']}")
    job = start_job("scan", argv, done_note="Exit 0 means nothing infected; 1 means infected files are listed.")
    return f"Virus scan of {shown(path)} started as job {job}. Ask device what=job job={job} later."


def action_files(args):
    op = str(args.get("op") or "list")
    limit = max(1, min(300, int(args.get("limit") or 40)))
    default = "~/Downloads" if op == "recent" else "~"
    path = home_path(args.get("path"), default)
    if op == "list":
        return files_list(path, limit)
    if op == "find":
        return files_find(path, str(args.get("pattern") or ""), limit)
    if op == "info":
        return files_info(path)
    if op == "read":
        return files_read(path)
    if op == "recent":
        return files_recent(path, limit)
    if op == "usage":
        return files_usage(path, limit)
    if op == "scan":
        return files_scan(path)
    raise Refused(f"unknown op={op}")


# ---------------------------------------------------------------------------
# power, usb
# ---------------------------------------------------------------------------


def action_power(args):
    op = str(args.get("op") or "")
    verbs = {"lock": ["loginctl", "lock-sessions"],
             "suspend": ["systemctl", "suspend"],
             "hibernate": ["systemctl", "hibernate"],
             "poweroff": ["systemctl", "poweroff"],
             "reboot": ["systemctl", "reboot"]}
    if op not in verbs:
        raise Refused(f"unknown op={op}")
    if op == "lock":
        run(verbs[op], 15, check=True)
        return f"{CONFIG['host']} is locked."
    # A few seconds' delay, through the user's systemd, so this answer gets
    # back over SSH before the network goes down with the machine.
    binary = shutil.which(verbs[op][0]) or verbs[op][0]
    run(["systemd-run", "--user", "--quiet", "--collect", "--on-active=4",
         f"--unit=matrix-agent-power-{int(time.time())}", binary, *verbs[op][1:]], 15, check=True)
    words = {"suspend": "goes to sleep", "hibernate": "hibernates",
             "poweroff": "powers off", "reboot": "restarts"}
    return f"{CONFIG['host']} {words[op]} in a few seconds."


def block_devices():
    code, out = run(["lsblk", "-J", "-o",
                     "NAME,PATH,SIZE,TYPE,FSTYPE,LABEL,MOUNTPOINTS,RM,HOTPLUG,TRAN,MODEL"], 15)
    try:
        return json.loads(out).get("blockdevices", [])
    except ValueError:
        raise Refused("lsblk gave no answer")


def removable(disk):
    return bool(disk.get("rm")) or bool(disk.get("hotplug")) or disk.get("tran") == "usb"


def usb_list():
    rows = []
    for disk in block_devices():
        if disk.get("type") != "disk" or not removable(disk):
            continue
        rows.append(f"{disk['name']}: {(disk.get('model') or 'disk').strip()} {disk.get('size')} "
                    f"({disk.get('tran') or 'removable'})")
        for part in disk.get("children") or [disk]:
            if not part.get("fstype"):
                continue
            mounts = [m for m in (part.get("mountpoints") or []) if m]
            state = f"mounted at {', '.join(mounts)}" if mounts else "NOT mounted"
            rows.append(f"  {part['name']} {part.get('label') or ''} {part.get('fstype')} "
                        f"{part.get('size')}: {state}")
    return "Removable drives on " + CONFIG["host"] + ":\n" + ("\n".join(rows) or "none plugged in")


def find_partition(wanted):
    wanted = wanted.strip().removeprefix("/dev/").lower()
    for disk in block_devices():
        if disk.get("type") != "disk" or not removable(disk):
            continue
        for part in disk.get("children") or [disk]:
            names = {part.get("name", "").lower(), (part.get("label") or "").lower()}
            if wanted in names and part.get("fstype"):
                return part
    raise Refused(f"no removable drive called {wanted!r}; op=list shows them")


def action_usb(args):
    op = str(args.get("op") or "list")
    if op == "list":
        return usb_list()
    part = find_partition(str(args.get("device") or ""))
    if op == "mount":
        code, out = run(["udisksctl", "mount", "--no-user-interaction", "-b", part["path"]], 45)
        if code != 0:
            raise Refused(f"could not mount {part['name']}: {clip(out.strip(), 300)}")
        return out.strip()
    if op == "unmount":
        code, out = run(["udisksctl", "unmount", "--no-user-interaction", "-b", part["path"]], 45)
        if code != 0:
            raise Refused(f"could not unmount {part['name']}: {clip(out.strip(), 300)}")
        return out.strip() + " It is safe to unplug once nothing else uses that disk."
    raise Refused(f"unknown op={op}")


# ---------------------------------------------------------------------------
# convert
# ---------------------------------------------------------------------------


OFFICE = {"doc", "docx", "odt", "rtf", "ppt", "pptx", "odp", "xls", "xlsx", "ods", "csv", "epub"}
MARKUP = {"md", "markdown", "html", "htm", "txt", "rst", "org", "tex", "docx", "odt", "epub"}
IMAGES = {"png", "jpg", "jpeg", "webp", "gif", "bmp", "tiff", "tif", "heic", "avif", "svg", "ico"}
AUDIO = {"mp3", "ogg", "opus", "flac", "wav", "m4a", "aac", "wma"}
VIDEO = {"mp4", "mkv", "webm", "avi", "mov", "flv", "m4v", "gif"}


def soffice(*args):
    """LibreOffice without a window, in a profile of its own: sharing the
    user's makes a conversion silently do nothing while LibreOffice is open."""
    profile = os.path.expanduser("~/.local/state/matrix-agent/libreoffice")
    os.makedirs(profile, exist_ok=True)
    run(["soffice", f"-env:UserInstallation=file://{profile}", "--headless", "--norestore",
         *args], 180, check=True)


def free_name(path):
    """`path`, or `path` with " (2)" before the extension, never an existing file."""
    if not os.path.exists(path):
        return path
    stem, ext = os.path.splitext(path)
    for i in range(2, 1000):
        candidate = f"{stem} ({i}){ext}"
        if not os.path.exists(candidate):
            return candidate
    raise Refused("too many files with that name already")


def action_convert(args):
    source = home_path(args.get("path"))
    target_format = re.sub(r"[^a-z0-9]", "", str(args.get("to") or "").lower())
    if not os.path.isfile(source):
        raise Refused(f"{shown(source)} is not a file")
    if read_denied(source):
        raise Refused(f"{shown(source)} holds keys or secrets; it is not converted")
    source_format = os.path.splitext(source)[1].lower().lstrip(".")
    stem = os.path.splitext(os.path.basename(source))[0]

    dest = (args.get("dest") or "").strip()
    if dest:
        dest = home_path(dest)
        if os.path.isdir(dest) or dest.endswith("/"):
            os.makedirs(dest, exist_ok=True)
            target = os.path.join(dest, f"{stem}.{target_format}")
        else:
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            target = dest if dest.lower().endswith("." + target_format) else f"{dest}.{target_format}"
    else:
        target = os.path.join(os.path.dirname(source), f"{stem}.{target_format}")
    target = free_name(target)

    if source_format in AUDIO | VIDEO and target_format in AUDIO | VIDEO:
        argv = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-n", "-i", source]
        if target_format in AUDIO and source_format in VIDEO:
            argv += ["-vn"]
        argv += [target]
        job = start_job("convert", argv, done_note=f"Saved as {shown(target)}.")
        return f"Converting {shown(source)} to {shown(target)} as job {job} (audio/video takes a while)."

    if source_format in IMAGES and (target_format in IMAGES or target_format == "pdf"):
        tool = "magick" if have("magick") else "convert"
        run([tool, source, target], 120, check=True)
    elif source_format == "pdf" and target_format in IMAGES:
        tool = "magick" if have("magick") else "convert"
        run([tool, "-density", "150", source, target], 120, check=True)
    elif source_format in OFFICE | {"md", "markdown", "html", "htm", "txt"} and target_format == "pdf" and have("soffice"):
        workdir = os.path.dirname(target)
        convert_from = source
        if source_format in ("md", "markdown"):
            html_copy = os.path.join("/tmp", f"matrix-agent-{os.getpid()}-{stem}.html")
            run(["pandoc", "-s", source, "-o", html_copy], 60, check=True)
            convert_from = html_copy
        made = os.path.join(workdir, os.path.splitext(os.path.basename(convert_from))[0] + ".pdf")
        if os.path.exists(made) and made != target:
            raise Refused(f"{shown(made)} already exists; give dest so nothing is overwritten")
        soffice("--convert-to", "pdf", "--outdir", workdir, convert_from)
        if convert_from != source:
            os.remove(convert_from)
        if made != target and os.path.exists(made):
            os.rename(made, target)
    elif source_format in OFFICE and target_format in OFFICE | {"txt", "html"} and have("soffice"):
        workdir = os.path.join("/tmp", f"matrix-agent-{os.getpid()}")
        os.makedirs(workdir, exist_ok=True)
        soffice("--convert-to", target_format, "--outdir", workdir, source)
        made = os.path.join(workdir, f"{stem}.{target_format}")
        if not os.path.exists(made):
            raise Refused("LibreOffice made no file; that pair of formats may not be supported")
        shutil.move(made, target)
    elif source_format in MARKUP and target_format in MARKUP | {"pdf"}:
        if target_format == "pdf":
            raise Refused(f"no PDF converter for .{source_format} on {CONFIG['host']} (LibreOffice is not installed)")
        run(["pandoc", source, "-o", target], 120, check=True)
    else:
        raise Refused(f"cannot convert .{source_format} to .{target_format} here")

    if not os.path.exists(target):
        raise Refused("the converter finished but made no file")
    return f"Saved {shown(target)} ({human_size(os.path.getsize(target))})."


# ---------------------------------------------------------------------------
# projects
# ---------------------------------------------------------------------------


def project_dirs():
    """(project, branch, path) for every git checkout under the projects folder."""
    base = home_path(CONFIG.get("projectsDir") or "~/Projects")
    found = []
    if not os.path.isdir(base):
        return found
    for project in sorted(os.listdir(base)):
        root = os.path.join(base, project)
        branches = os.path.join(root, "branches")
        if os.path.isdir(branches):
            for branch in sorted(os.listdir(branches)):
                path = os.path.join(branches, branch)
                if os.path.exists(os.path.join(path, ".git")):
                    found.append((project, branch, path))
        elif os.path.exists(os.path.join(root, ".git")):
            found.append((project, "", root))
    return found


def git(path, *args, timeout=30):
    code, out = run(["git", "-C", path, "-c", "color.ui=never", "--no-pager", *args], timeout)
    if code != 0:
        raise Refused(f"git {args[0]} in {shown(path)}: {clip(out.strip(), 300)}")
    return out


def pick_project(name, branch):
    checkouts = project_dirs()
    wanted = name.strip().lower()
    matching = [c for c in checkouts if c[0].lower() == wanted] or \
               [c for c in checkouts if wanted in c[0].lower()]
    if not matching:
        names = sorted({c[0] for c in checkouts})
        raise Refused(f"no project like {name!r}. Projects: {', '.join(names)}")
    if len({c[0] for c in matching}) > 1:
        raise Refused("several projects match: " + ", ".join(sorted({c[0] for c in matching})))
    if branch:
        chosen = [c for c in matching if c[1].lower() == branch.lower()]
        if not chosen:
            raise Refused(f"{matching[0][0]} has no branch folder {branch!r}; it has "
                          + ", ".join(c[1] for c in matching))
        return chosen[0]
    return next((c for c in matching if c[1] == "main"), None) or next(
        (c for c in matching if c[1] == "master"), None) or matching[0]


def action_projects(args):
    op = str(args.get("op") or "list")
    limit = max(1, min(50, int(args.get("limit") or 5)))
    if op == "list":
        rows = []
        wanted = str(args.get("project") or "").lower()
        for project, branch, path in project_dirs():
            if wanted and wanted not in project.lower():
                continue
            try:
                stamp, subject = git(path, "log", "-1", "--format=%ct%x09%s").strip().split("\t", 1)
            except (Refused, ValueError):
                continue
            rows.append((int(stamp), f"{project}{'/' + branch if branch else ''}: "
                                     f"{when(int(stamp))} — {subject[:90]}"))
        rows.sort(reverse=True)
        return "Projects, latest commit first:\n" + ("\n".join(r for _, r in rows[:60]) or "none")

    project, branch, path = pick_project(str(args.get("project") or ""), str(args.get("branch") or ""))
    label = f"{project}{'/' + branch if branch else ''}"
    if op == "log":
        out = git(path, "log", f"-n{limit}", "--date=format:%a %d %b %H:%M",
                  "--format=%n%h %ad %an%n  %s", "--stat=100", "--stat-count=12")
        return f"{label}, last {limit} commits:" + clip(out, 7000)
    if op == "status":
        out = git(path, "status", "--short", "--branch")
        stat = git(path, "diff", "--stat", "HEAD")
        return f"{label}:\n{clip(out, 3000)}\n{clip(stat, 3000)}".strip()
    if op == "show":
        commit = str(args.get("commit") or "HEAD")
        if not re.fullmatch(r"[0-9A-Za-z._~^/-]{1,80}", commit):
            raise Refused("commit must be a commit id or HEAD~n")
        out = git(path, "show", "--date=format:%a %d %b %H:%M",
                  "--format=%h %ad %an%n%n%B", "--stat=100", "-p", "--no-ext-diff", commit)
        return f"{label}:\n" + clip(out, 7000)
    raise Refused(f"unknown op={op}")


# ---------------------------------------------------------------------------
# logs, backups, music: through this repo's own commands
# ---------------------------------------------------------------------------


def need_command(name, why):
    if not have(name):
        raise Refused(f"`{name}` is not on {CONFIG['host']} ({why})")


def describe_record(record):
    stamp = record.get("epoch") or ""
    try:
        moment = when(int(float(stamp)))
    except (TypeError, ValueError):
        moment = str(record.get("date", ""))[:16].replace("T", " ")
    if "room_id" in record and "sender" in record:
        # A chat message (message-log): who said what where.
        return (f"{moment}  [{record.get('bridge')}] {record.get('room')}: "
                f"{record.get('sender_name') or record.get('sender')}: "
                f"{str(record.get('message') or '')[:200]}")
    fields = [moment, record.get("host", ""), record.get("status", "")]
    what = " ".join(str(record.get(k)) for k in ("service", "command", "name") if record.get(k))
    fields.append(what)
    route = " -> ".join(str(record[k]) for k in ("source", "target") if record.get(k))
    if route:
        fields.append(route)
    for key in ("data", "log"):
        if record.get(key):
            fields.append(str(record[key])[:200])
    return "  ".join(f for f in fields if f)


def action_logs(args):
    need_command("matrix", "this host does not import matrix/system/matrix")
    view = str(args.get("view") or "log")
    limit = max(1, min(200, int(args.get("limit") or 30)))
    since = seconds_of(args.get("since"), default=0) if args.get("since") else 0
    if view in ("current", "history"):
        argv = ["matrix", "status", view, "--json"] + (["--limit", str(limit)] if view == "history" else [])
        code, out = run(argv, 100)
        try:
            items = json.loads(out)
        except ValueError:
            raise Refused(f"matrix status {view}: {clip(out.strip(), 400)}")
        rows = [describe_record(item) if isinstance(item, dict) else str(item) for item in items]
        return f"matrix status {view}:\n" + ("\n".join(rows[:limit]) or "nothing")

    kind = str(args.get("kind") or "")
    if not re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,40}", kind):
        raise Refused("kind must be one log name, like file, sync, boot, login")
    argv = ["matrix", "log", kind, "--json", "--no-pager", "--limit", str(limit if not since else 400)]
    if args.get("errors"):
        argv.append("--error")
    code, out = run(argv, 110)
    records = []
    for line in out.splitlines():
        try:
            records.append(json.loads(line))
        except ValueError:
            continue
    if not records and code != 0:
        raise Refused(f"matrix log {kind}: {clip(out.strip(), 500)}")
    if since:
        cutoff = time.time() - since
        records = [r for r in records if float(r.get("epoch") or 0) >= cutoff]
    rows = [describe_record(r) for r in records[:limit]]
    window = f" in the last {args.get('since')}" if since else ""
    return f"matrix log {kind}{window}, newest first ({len(rows)} shown):\n" + ("\n".join(rows) or "no records")


def sync_registry():
    need_command("matrix", "this host does not import matrix/system/matrix")
    code, out = run(["matrix", "sync", "config", "--json"], 60)
    try:
        return json.loads(out)
    except ValueError:
        raise Refused(f"matrix sync config: {clip(out.strip(), 400)}")


def action_backups(args):
    op = str(args.get("op") or "list")
    name = str(args.get("name") or "")
    if op == "list":
        registry = sync_registry()
        rows = []
        for host, entry in sorted((registry.get("hosts") or {}).items()):
            for pair in entry.get("pairs") or []:
                rows.append(f"{host} sync {pair.get('name')}: {pair.get('source')} -> {pair.get('target')} "
                            f"(every {pair.get('interval') or 'change'})")
            for backup in entry.get("backups") or []:
                rows.append(f"{host} backup {backup.get('name')}: {backup.get('source')} -> "
                            f"{backup.get('repository')} (every {backup.get('interval') or '1d'})")
        return "Syncs and backups (matrix_logs kind=sync shows how they went):\n" + ("\n".join(rows) or "none")
    if op == "owner":
        kind = "backups" if args.get("kind") == "backup" else "pairs"
        registry = sync_registry()
        owners = [host for host, entry in (registry.get("hosts") or {}).items()
                  if any(item.get("name") == name for item in entry.get(kind) or [])]
        if not owners:
            known = sorted({item.get("name") for entry in (registry.get("hosts") or {}).values()
                            for item in entry.get(kind) or []})
            return f"no {kind[:-1]} called {name}; known: {', '.join(known)}"
        return owners[0]
    if op in ("run_backup", "run_sync"):
        if not re.fullmatch(r"[A-Za-z0-9._-]{1,80}", name):
            raise Refused("name must be a backup or sync pair name from op=list")
        unit = (f"matrix-sync-backup-manager-backup-{name}.service" if op == "run_backup"
                else f"matrix-sync-backup-manager-sync-{name}.service")
        code, out = run(["systemctl", "--user", "cat", unit], 10)
        if code != 0:
            raise Refused(f"{CONFIG['host']} has no {unit}")
        code, out = run(["systemctl", "--user", "is-active", unit], 10)
        if out.strip() in ("active", "activating"):
            return f"{name} is already running on {CONFIG['host']}."
        run(["systemctl", "--user", "start", "--no-block", unit], 15, check=True)
        return f"Started {name} on {CONFIG['host']}. matrix_logs kind=sync shows how it ends."
    raise Refused(f"unknown op={op}")


def action_music(args):
    need_command("sm", "the storage manager is off here")
    op = str(args.get("op") or "")
    if op == "search":
        query = str(args.get("query") or "").strip()
        if not query:
            raise Refused("query is required")
        code, out = run(["sm", "music", "search", "--json", "--limit", "6", "--source", "both", "--", query], 100)
        try:
            data = json.loads(out[out.find("{"):]) if "{" in out else {}
        except ValueError:
            raise Refused(f"sm music search: {clip(out.strip(), 400)}")
        rows = []
        for item in data.get("results", []):
            mark = "already in the library" if item.get("installed") else "not in the library"
            rows.append(f"[{item.get('src')}] {item.get('artist')} — {item.get('title')}"
                        f"{' (' + item['album'] + ')' if item.get('album') else ''}, {mark}: {item.get('link')}")
        return f"Found for {query!r} (install with music op=install value=<link>):\n" + ("\n".join(rows) or "nothing")
    if op == "install":
        link = str(args.get("link") or "").strip()
        if not re.fullmatch(r"https?://(www\.)?(deezer\.com|link\.deezer\.com|deezer\.page\.link|"
                            r"youtube\.com|m\.youtube\.com|music\.youtube\.com|youtu\.be)/\S+", link):
            raise Refused("link must be a Deezer or YouTube address, as music op=library_search gives")
        job = start_job("music", ["sm", "music", "install", link],
                        done_note="Installed into the library; the player sees it after its next update.")
        return f"Installing {link} as job {job}. device what=job job={job} host={CONFIG['host']} shows how it went."
    raise Refused(f"unknown op={op}")


ACTIONS = {
    "info": action_info,
    "files": action_files,
    "power": action_power,
    "usb": action_usb,
    "convert": action_convert,
    "projects": action_projects,
    "logs": action_logs,
    "backups": action_backups,
    "music": action_music,
}


def answer(payload):
    print(json.dumps(payload, ensure_ascii=False))


def main():
    argv = sys.argv[1:]
    if len(argv) >= 2 and argv[0] == "--config":
        config_path = argv[1]
        argv = argv[2:]
    else:
        answer({"ok": False, "error": "started without --config"})
        return 2
    with open(config_path, encoding="utf-8") as handle:
        CONFIG.update(json.load(handle))
    CONFIG["_path"] = config_path
    CONFIG.setdefault("home", os.path.expanduser("~"))

    if len(argv) == 2 and argv[0] == "--job":
        run_job(argv[1])
        return 0

    # From SSH: the forced command gets the client's words here, untouched
    # by any shell. By hand (testing): `matrix-agent-host info '{"what":"battery"}'`.
    request = os.environ.get("SSH_ORIGINAL_COMMAND")
    if request is not None:
        words = request.split()
        if len(words) != 2:
            answer({"ok": False, "error": "expected: <action> <base64 JSON>"})
            return 1
        action, encoded = words
        try:
            arguments = json.loads(base64.b64decode(encoded, validate=True))
        except (ValueError, TypeError):
            answer({"ok": False, "error": "the arguments are not base64 JSON"})
            return 1
    elif argv:
        action = argv[0]
        try:
            arguments = json.loads(argv[1]) if len(argv) > 1 else {}
        except ValueError:
            answer({"ok": False, "error": "the arguments are not JSON"})
            return 1
    else:
        answer({"ok": False, "error": "no request; usage: matrix-agent-host <action> '<json>'"})
        return 1

    if action not in ACTIONS:
        answer({"ok": False, "error": f"no action called {action!r}"})
        return 1
    if action not in CONFIG.get("actions", []):
        answer({"ok": False, "error": f"{action} is switched off on {CONFIG.get('host')}"})
        return 1
    if not isinstance(arguments, dict):
        answer({"ok": False, "error": "the arguments must be a JSON object"})
        return 1

    try:
        answer({"ok": True, "text": ACTIONS[action](arguments)})
        return 0
    except Refused as problem:
        answer({"ok": False, "error": str(problem)})
    except (OSError, ValueError, KeyError) as problem:
        answer({"ok": False, "error": f"{problem.__class__.__name__}: {problem}"})
    return 1


if __name__ == "__main__":
    sys.exit(main())
