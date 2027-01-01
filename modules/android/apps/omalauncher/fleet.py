"""Matrix Monitor client. Runs as the phone's SSH user, never as root."""

import asyncio
import json
import os
import re
import secrets
import shlex
import threading
import time

from local import CONFIG, FLEET, serve

NAME = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9_-]{0,62}")
SESSION = re.compile(r"\$[0-9]{1,12}")
JOBS = {"build": "Build", "clean": "Clean", "update": "Update", "security-update": "Security update"}
ACTIONS = {
    "lock": "Lock", "sleep": "Sleep", "hibernate": "Hibernate",
    "screen-on": "Display on", "screen-off": "Display off",
    "caffeine-on": "Keep awake", "caffeine-off": "Allow idle",
    "tor-on": "Tor on", "tor-off": "Tor off", "tor-first": "Tor before VPN", "tor-last": "Tor after VPN",
    "vpn-up": "Connect VPN", "vpn-down": "Disconnect VPN",
    "vpn-auto-on": "VPN auto on", "vpn-auto-off": "VPN auto off",
}
# Read just the job label and exit status. The log may contain private data.
WORKER = r"""
d="$HOME/.local/state/matrix/builds"
if [ -r "$d/current" ]; then
  { read -r log; read -r job; read -r target; } < "$d/current"
  code=unknown
  if tmux -S "$d/worker.sock" -f /dev/null has-session -t matrix 2>/dev/null; then code=running
  elif [ -r "$log.status" ]; then read -r code < "$log.status"; fi
  printf '%s %s %s\n' "$job" "$target" "$code"
fi
"""
BASIC = r"""cat /proc/uptime
grep -E '^(MemTotal|MemAvailable):' /proc/meminfo
df -kP /data 2>/dev/null | tail -1
if [ ! -d /data ]; then df -kP / 2>/dev/null | tail -1; fi
cat /sys/class/power_supply/battery/capacity 2>/dev/null || true
printf 'kernel=%s\n' "$(uname -r)"
if [ -x /system/bin/getprop ]; then
  printf 'android=%s\n' "$(/system/bin/getprop ro.build.version.release)"
fi
for metric in temp status; do
  battery_file=/sys/class/power_supply/battery/$metric
  if [ -r "$battery_file" ]; then printf '%s=%s\n' "$metric" "$(cat "$battery_file")"; fi
done
if [ -r /sys/class/net/tailnet0/operstate ]; then
  printf 'tailnet=%s\n' "$(cat /sys/class/net/tailnet0/operstate)"
fi"""
SESSIONS = "tmux list-sessions -F '#{session_id} #{session_name}' 2>/dev/null || test $? = 1"


def ssh(config, name, tty=False):
    if not NAME.fullmatch(name):
        raise ValueError
    p = config["peers"][name]
    if not p["trusted"]:
        raise ValueError
    return [config["ssh"], "-F", "/dev/null", "-tt" if tty else "-T",
            "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes", "-o", "StrictHostKeyChecking=yes",
            "-o", "GlobalKnownHostsFile=/dev/null", "-o", "UserKnownHostsFile=/etc/logos-tasks/known_hosts",
            "-o", "HostKeyAlias=" + name, "-o", "ConnectTimeout=4", "-o", "ServerAliveInterval=5",
            "-o", "ServerAliveCountMax=1", "-o", "ForwardAgent=no", "-i", config["key"],
            "-p", str(p["sshPort"]), "-l", p["user"], "--", p["ip"]]


def terminal(config, name, session):
    args = ssh(config, name, tty=True)
    if session:
        if not SESSION.fullmatch(session):
            raise ValueError
        args.append("exec tmux attach-session -t " + shlex.quote(session))
    return args


def metrics(s):
    def percent(part, total):
        return round(100 * part / total) if total else None

    disks = s.get("disks", [])
    disk = next((d for d in disks if d["mount"] == "/"), disks[0] if disks else {})
    net = [n for n in s.get("nets", []) if n["kind"] in ("mobile", "ethernet", "wifi")]
    privacy = s.get("privacy")
    return dict(cpu=s.get("cpu"), temp=s.get("temp"), uptime=int(s["uptime"]),
                cores=s.get("ncpu"), processes=s.get("procs"), gpu=s.get("gpu_temp"),
                ram=percent(s["mem_used"], s["mem_total"]), memory=s["mem_used"], total=s["mem_total"],
                disk=percent(disk.get("used", 0), disk.get("total")), mount=disk.get("mount", ""),
                free=disk["total"] - disk["used"] if disk else None,
                battery=(s.get("battery") or {}).get("pct"),
                charging=(s.get("battery") or {}).get("ac"),
                down=sum(n.get("rx_bps", 0) for n in net), up=sum(n.get("tx_bps", 0) for n in net),
                vpn=(privacy.get("vpn") or "Off")[:48] if privacy else "Unknown",
                tor=(privacy.get("tor") or "Off")[:24] if privacy else "Unknown",
                order=privacy.get("tor_order", "")[:12] if privacy else "")


def basic(text):
    lines = text.splitlines()
    mem = {line.split(":")[0]: int(line.split()[1]) * 1024 for line in lines if line.startswith("Mem")}
    total, used = mem["MemTotal"], mem["MemTotal"] - mem["MemAvailable"]
    result = dict(uptime=int(float(lines[0].split()[0])), total=total, memory=used, ram=round(100 * used / total))
    for line in lines[3:]:
        field, _, value = line.partition("=")
        if field == "kernel":
            result["kernel"] = value[:64]
        elif field == "android":
            result["os"] = "Android " + value[:16]
        elif field == "status":
            result["charging"] = value in ("Charging", "Full")
        elif field == "temp" and value.lstrip("-").isdigit():
            result["batteryTemp"] = int(value) / 10
        elif field == "tailnet":
            result["tailnet"] = value[:32]
        elif line.strip().isdigit():
            result["battery"] = int(line)
        elif len(line.split()) >= 6 and line.split()[4].endswith("%"):
            result.update(disk=int(line.split()[4][:-1]), free=int(line.split()[3]) * 1024,
                          mount=line.split()[5][:48])
    return result


def worker(text):
    parts = text.split()
    if len(parts) != 3 or parts[0] not in JOBS or not NAME.fullmatch(parts[1]):
        return ""
    state = {"running": "running", "0": "finished", "unknown": "unconfirmed"}.get(parts[2], "failed")
    return f"{JOBS[parts[0]]} · {parts[1]} · {state}"


def choices(rows):
    return {row["id"]: ACTIONS[row["id"]] for row in rows
            if row["id"] in ACTIONS and not (row.get("sets") and row["sets"] == row.get("now"))}


async def stop(proc):
    if proc.returncode is None:
        try:
            proc.kill()
        except ProcessLookupError:
            pass
    await proc.communicate()


class Device:
    def __init__(self, config, name):
        self.config, self.name = config, name
        self.peer = config["peers"][name]
        self.data, self.controls = {}, {}
        self.state = "Checking" if self.peer["trusted"] else "Missing host key"
        self.seen = self.until = 0
        self.watch = self.job = self.agent = None
        self.report = ""
        self.commands = {}
        self.next_id = 0

    async def connect(self, command):
        return await asyncio.create_subprocess_exec(
            *ssh(self.config, self.name), command, stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL, limit=2**20)

    async def read(self, command):
        async with asyncio.timeout(7):
            proc = await self.connect(command)
            try:
                proc.stdin.close()
                data = bytearray()
                while chunk := await proc.stdout.read(8192):
                    data.extend(chunk)
                    if len(data) > 65536:
                        raise OSError("Unexpectedly large reply")
                if await proc.wait() != 0:
                    raise OSError("Remote request failed")
                return data.decode(errors="replace")
            finally:
                await stop(proc)

    def show(self):
        self.until = time.monotonic() + 16
        if self.peer["trusted"] and (not self.watch or self.watch.done()):
            self.watch = asyncio.create_task(self.refresh())
        online = self.state == "Online" and time.time() - self.seen < 12
        running = self.job is not None and not self.job.done()
        available = {}
        if online and not running:
            if self.peer["system"] == "nixos":
                available.update(JOBS)
            available.update(self.controls)
        return dict(self.data, name=self.name, system=self.peer["system"], description=self.peer["description"],
                    state=self.state if self.state != "Online" or online else "Stale", online=online,
                    seen=self.seen, report=self.report, running=running,
                    actions=[dict(id=k, name=v, group="Maintenance" if k in JOBS else
                                  "Privacy" if k.startswith(("tor-", "vpn-")) else "Desktop")
                             for k, v in available.items()])

    def accept(self, msg):
        kind = msg.get("t")
        if kind == "hello":
            if msg["host"] != self.name or msg["kind"] != "full":
                raise ValueError
            self.data = dict(generation=msg["generation"], os=msg["os"][:64], kernel=msg["kernel"][:64])
        elif kind == "sys":
            self.data.update(metrics(msg))
            self.state, self.seen = "Online", int(time.time())
        elif kind == "units":
            self.data.update(failures=len(msg["failed"]), failed=[u["unit"][:80] for u in msg["failed"][:6]])
        elif kind == "sessions":
            self.data["sessions"] = len(msg["items"])
        elif kind == "tailscale":
            self.data["tailnet"] = msg["state"][:32]
        elif kind == "docker":
            self.data["containers"] = None
            if msg["ok"]:
                count = sum(c["state"] == "running" for c in msg["containers"])
                self.data["containers"] = f'{count} / {len(msg["containers"])} running'
        elif kind == "syncthing":
            self.data["sync"] = None
            if msg["ok"] and not msg.get("config_only"):
                folders = msg["folders"]
                self.data["sync"] = dict(folders=len(folders),
                                         pending=sum(f["need_files"] for f in folders),
                                         errors=sum(f["errors"] for f in folders))
        elif kind == "reply":
            if msg["cmd"] == "actions":
                self.controls = choices(msg["data"]["actions"]) if msg["ok"] else {}
            answer = self.commands.pop(msg["id"], None)
            if answer and not answer.done():
                answer.set_result(msg["ok"])

    async def send(self, cmd, wait=False):
        self.next_id += 1
        index = self.next_id
        if wait:
            reply = asyncio.get_running_loop().create_future()
            self.commands[index] = reply
        try:
            if not self.agent or self.agent.returncode is not None:
                raise OSError
            self.agent.stdin.write(json.dumps(dict(cmd=cmd, id=index)).encode() + b"\n")
            await self.agent.stdin.drain()
            if wait:
                return await asyncio.wait_for(reply, 50)
        finally:
            if wait:
                self.commands.pop(index, None)

    async def poll_worker(self):
        # A second, short SSH connection reads the shared worker's status.
        # Losing it must not block the monitor stream or its action replies.
        while True:
            try:
                self.data["worker"] = worker(await self.read(WORKER))
            except OSError:
                self.data["worker"] = "Job status unavailable"
            await asyncio.sleep(20)

    async def monitor(self):
        self.agent = await self.connect("exec matrix monitor --agent")
        hello = False
        worker_task = None
        try:
            async with asyncio.timeout(9):
                while not hello:
                    line = await self.agent.stdout.readline()
                    if not line:
                        raise OSError
                    if line.startswith(b"{"):
                        msg = json.loads(line)
                        if msg.get("t") == "hello":
                            self.accept(msg)
                            hello = True
            await self.send("actions")
            worker_task = asyncio.create_task(self.poll_worker())
            check = time.monotonic() + 20
            while time.monotonic() < self.until or self.commands:
                line = await asyncio.wait_for(self.agent.stdout.readline(), 9)
                if not line:
                    raise OSError
                if line.startswith(b"{"):
                    self.accept(json.loads(line))
                if check < time.monotonic():
                    check = time.monotonic() + 20
                    await self.send("actions")
        finally:
            if worker_task:
                worker_task.cancel()
                await asyncio.gather(worker_task, return_exceptions=True)
            await stop(self.agent)
            self.agent = None
            self.controls = {}
            for future in self.commands.values():
                if not future.done():
                    future.set_exception(OSError())

    async def refresh(self):
        try:
            if self.peer["system"] == "nixos":
                await self.monitor()
            else:
                while time.monotonic() < self.until:
                    self.data = basic(await self.read(BASIC))
                    self.seen, self.state = int(time.time()), "Online"
                    await asyncio.sleep(10)
        except (ValueError, TypeError, KeyError, IndexError, AttributeError, ArithmeticError, OSError):
            self.state = "Unreachable"
        else:
            self.state = "Checking"

    async def run(self, action, title):
        self.report = title + " · requested"
        try:
            if action in JOBS:
                proc = await self.connect("matrix --on-host " + self.name + " " + action)
                try:
                    proc.stdin.close()
                    async with asyncio.timeout(7200):
                        while chunk := await proc.stdout.readline():
                            if b"already working" in chunk:
                                self.report = "Another job was already running"
                                return
                            if b"Following " in chunk:
                                self.report = title + " · running"
                        code = await proc.wait()
                        if code == 255:
                            raise OSError("SSH connection lost")
                        ok = code == 0
                finally:
                    await stop(proc)
            else:
                ok = await self.send("act " + action, wait=True)
                await self.send("actions")
            self.report = title + (" · finished" if ok else " · failed")
        except (OSError, ValueError, asyncio.IncompleteReadError):
            self.report = title + " · result unknown, check host"


class Fleet:
    def __init__(self, config):
        self.devices = {n: Device(config, n) for n in config["peers"] if NAME.fullmatch(n)}
        self.ticket = None

    async def handle(self, data):
        op = data["op"]
        if op == "status":
            return dict(hosts=[d.show() for d in self.devices.values()], synced=int(time.time()))
        if op == "confirm":
            ticket, self.ticket = self.ticket, None
            if not ticket or ticket[0] != data["ticket"] or time.monotonic() > ticket[1]:
                return dict(error="Confirmation expired")
            name, action = ticket[2:]
        else:
            name, action = data["host"], data.get("action")
        device = self.devices[name]
        if op == "sessions":
            items = []
            try:
                lines = await device.read(SESSIONS)
            except OSError:
                return dict(host=name, error="Cannot reach tmux on this host. Tap to retry.")
            for line in lines.splitlines():
                target, _, label = line.partition(" ")
                if SESSION.fullmatch(target) and label.isprintable():
                    items.append(dict(id=target, name=label[:96]))
            return dict(host=name, items=items[:100])
        if op not in ("prepare", "confirm"):
            raise ValueError
        entry = next((a for a in device.show()["actions"] if a["id"] == action), None)
        if not entry:
            return dict(error="Action no longer available. Refresh.")
        title = entry["name"]
        if op == "prepare":
            code = secrets.token_hex(16)
            self.ticket = (code, time.monotonic() + 20, name, action)
            return dict(ticket=code, host=name, title=title)
        device.job = asyncio.create_task(device.run(action, title))
        return dict(message=title + " requested on " + name)


def main():
    if not os.getuid():
        raise PermissionError
    fleet = Fleet(json.loads(CONFIG.read_text()))
    loop = asyncio.new_event_loop()
    threading.Thread(target=loop.run_forever, daemon=True).start()

    def dispatch(data):
        future = asyncio.run_coroutine_threadsafe(fleet.handle(data), loop)
        return future.result(timeout=8)

    serve(FLEET, lambda: 0, dispatch)


if __name__ == "__main__":
    main()
