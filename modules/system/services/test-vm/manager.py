"""One local, unprivileged VM pool. The owner keeps a reservation socket open."""

import contextlib
import json
import os
from pathlib import Path
import re
import secrets
import select
import shutil
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time


MIB = 1024**2
VIEW_SOCKET = "/run/matrixtest-view.sock"
NAME = re.compile(r"[a-z][a-z0-9_-]{0,39}")
AGENT = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}")


def check(ok, text):
    if not ok:
        raise ValueError(text)


def reply(conn, **fields):
    conn.sendall(json.dumps(fields).encode() + b"\n")


def resources(root):
    mem = {line.split(":")[0]: int(line.split()[1]) // 1024
           for line in Path("/proc/meminfo").read_text().splitlines()
           if line.startswith(("MemAvailable:", "MemTotal:"))}
    cpus = len(os.sched_getaffinity(0))
    return dict(memory=mem["MemAvailable"], total=mem["MemTotal"], cpus=cpus,
                idle=max(0, cpus - os.getloadavg()[0]), disk=shutil.disk_usage(root).free // MIB)


def allocated_memory(proc):
    # Guest RAM is private anonymous memory. File-backed mappings and cache
    # do not count toward the RAM promised to the guest.
    try:
        for line in Path(f"/proc/{proc.pid}/status").read_text().splitlines():
            if line.startswith("RssAnon:"):
                return int(line.split()[1]) // 1024
    except OSError:
        pass  # The launcher exited or its accounting is unavailable.
    return 0


def qmp(path, command, **args):
    # Only call with fixed commands and arguments checked below. Never expose
    # a raw monitor, arbitrary host file paths or a monitor command line.
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(10)
        sock.connect(str(path))
        with sock.makefile("rb") as stream:
            check("QMP" in json.loads(stream.readline()), "Invalid monitor greeting")
            for message in [{"execute": "qmp_capabilities"}, {"execute": command, "arguments": args}]:
                reply(sock, **message)
                while True:
                    result = json.loads(stream.readline())
                    if "event" not in result:
                        break
                check("return" in result, "QEMU rejected " + command)
            return result["return"]


def run(*args):
    subprocess.run(args, check=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)


def power_down(path):
    # A desktop can intercept the ACPI button and open a confirmation dialog.
    # Ask the guest agent for an orderly poweroff without exposing it to clients.
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(2)
        sock.connect(str(path))
        reply(sock, execute="guest-shutdown", arguments={"mode": "powerdown"})


class Pool:
    def __init__(self, config, root, runtime):
        self.cfg = config
        self.root, self.runtime = root, runtime
        self.images = config["images"]
        self.profiles = [*self.images, "network"]
        self.active = {}
        self.lock = threading.Lock()
        self.image_lock = threading.Lock()
        self.base = root / "base"
        self.instances = root / "guests"
        for folder in (self.base, self.instances):
            folder.mkdir(exist_ok=True)
        # EROFS images can be regenerated. Stopped guests can still reference
        # QCOW2 backing files after a size change.
        current = {self.store(image) for image in self.images.values()}
        for path in self.base.glob("*.erofs"):
            if path not in current:
                path.unlink()

    def inventory(self):
        return {p.name: (p / "profile").read_text() for p in self.instances.iterdir()
                if (p / "profile").is_file()}

    def next_session(self, profile):
        # Allocate under the reservation lock. A saved disk can have many
        # successive owners, so never use a disk name as a session ID.
        counter = self.root / ("serial-" + profile)
        index = int(counter.read_text()) if counter.exists() else 0
        pending = counter.with_suffix(".new")
        pending.write_text(str(index + 1))
        pending.replace(counter)
        suffix = f"-{index}" if index else ""
        return f"{self.cfg['host']}-{profile}{suffix}"

    def capacity(self, profile):
        check(profile in self.profiles, "Unknown profile")
        values = resources(self.root)
        used = sum(job.count for job in self.active.values())
        count = 2 if profile == "network" else 1
        # MemAvailable already excludes pages QEMU has touched. Deduct the
        # remaining promise too, including guests still preparing their disks.
        size = self.cfg["memorySize"]
        resident = sum(min(size, allocated_memory(p)) for job in self.active.values()
                       for p in job.processes.copy())
        ram = min(values["memory"] + resident, values["total"]) - used * size - 1024
        cpu = min(values["idle"], max(0, values["cpus"] - used * self.cfg["cores"]))
        image = self.images["minimal" if count == 2 else profile]
        # Count each pending read-only image once, including concurrent
        # reservations. The root overlays grow only as guests write to them.
        pending = {self.store(i): i for i in [image, *(job.image for job in self.active.values())]}
        disk = values["disk"] - sum(int(Path(i["sizeFile"]).read_text()) // MIB
                                    for path, i in pending.items() if not path.exists())
        fits = (used + count <= self.cfg["maxGuests"] and
                ram >= count * self.cfg["memorySize"] and disk >= 2048 * count)
        score = ram / self.cfg["memorySize"] + cpu / self.cfg["cores"] + min(4, disk / self.cfg["diskSize"])
        return dict(values, free=bool(fits), score=round(score / count, 2), reserved=used,
                    available=max(0, ram))

    def store(self, image):
        return self.base / (image["version"] + ".erofs")

    def prepare(self, image):
        # Publish both files by rename. Failed first boots leave no partial base.
        with self.image_lock:
            store = self.store(image)
            root = self.base / ("root-%d.qcow2" % self.cfg["diskSize"])
            if store.exists() and root.exists():
                return store, root
            with tempfile.TemporaryDirectory(dir=self.base) as scratch:
                tmp = Path(scratch)
                if not store.exists():
                    run(image["prepare"], tmp / "store")
                    (tmp / "store").replace(store)
                if not root.exists():
                    run("qemu-img", "create", "-f", "raw", tmp / "fs", str(self.cfg["diskSize"]) + "M")
                    run("mkfs.ext4", "-q", "-L", "nixos", tmp / "fs")
                    run("qemu-img", "convert", "-f", "raw", "-O", "qcow2", tmp / "fs", tmp / "base")
                    (tmp / "base").replace(root)
            return store, root

    def reserve(self, request):
        profile, name = request["profile"], request.get("name")
        agent = request.get("agent")
        check(agent is None or isinstance(agent, str) and AGENT.fullmatch(agent), "Invalid agent name")
        check(isinstance(profile, str) and profile in self.profiles, "Unknown profile")
        check(name is None or isinstance(name, str) and NAME.fullmatch(name), "Invalid environment name")
        key = request["key"]
        check(isinstance(key, str) and re.fullmatch(r"ssh-ed25519 [A-Za-z0-9+/]{68}", key),
              "Expected an Ed25519 public key")
        with self.lock:
            check(self.capacity(profile)["free"], "Insufficient free resources")
            existing = self.inventory()
            if name in self.profiles:
                check(name == profile, "Reserved name belongs to a different profile")
            if name is None:
                name = next((n for n in sorted(existing) if existing[n] == profile and n not in self.active
                             and (n == profile or re.fullmatch(profile + r"-[0-9]+", n))), None)
                if name is None:
                    name = profile
                    n = 1
                    while name in existing:
                        n += 1
                        name = f"{profile}-{n}"
            check(name not in self.active, "Environment already in use")
            check(not request.get("create") or name not in existing, "Environment already exists")
            check(existing.get(name, profile) == profile, "Environment has a different profile")
            folder = self.instances / name
            folder.mkdir(exist_ok=True)
            (folder / "profile").write_text(profile)
            job = Guest(self, name, profile, key)
            job.session = self.next_session(profile)
            job.agent = agent
            self.active[name] = job
            return job

    def lookup(self, request, viewer=False):
        with self.lock:
            job = self.active.get(request.get("name"))
            if viewer:
                check(request["op"] == "view" and job and job.image["graphical"]
                      and job.session == request.get("session"), "Desktop session is no longer available")
                return job
            check(job is not None and (job.token == request.get("token")
                  or (request["op"] == "view" and job.ticket and job.ticket == request.get("ticket"))),
                  "No matching reservation")
            return job

    def handle(self, conn, request, viewer=False):
        check(request["target"] == self.cfg["host"], "Wrong destination")
        op = request["op"]
        if viewer:
            return self.lookup(request, viewer=True).command(conn, request)
        if op == "probe":
            with self.lock:
                reply(conn, **self.capacity(request["profile"]), profiles=self.profiles,
                      guests=self.inventory(), busy={k: j.phase for k, j in self.active.items()},
                      sessions={k: dict(session=j.session, agent=j.agent) for k, j in self.active.items()})
        elif op == "acquire":
            job = self.reserve(request)
            try:
                reply(conn, name=job.name, token=job.token, session=job.session, agent=job.agent)
                job.hold(conn)
            finally:
                job.release()
        elif op == "destroy":
            name = request["name"]
            with self.lock:
                check(isinstance(name, str) and NAME.fullmatch(name) and name in self.inventory(),
                      "Unknown environment")
                check(name not in self.active, "Environment is in use")
                shutil.rmtree(self.instances / name)
            reply(conn, ok=True)
        else:
            self.lookup(request).command(conn, request)


class Guest:
    def __init__(self, pool, name, profile, key):
        self.pool, self.name, self.profile, self.key = pool, name, profile, key
        self.count = 2 if profile == "network" else 1
        self.image = pool.images["minimal" if self.count == 2 else profile]
        self.folder = pool.instances / name
        self.token = secrets.token_hex(32)
        self.ticket = None
        self.temp = Path(tempfile.mkdtemp(dir=pool.runtime))
        self.processes = []
        self.phase = "reserved"
        self.lock = threading.Lock()
        self.done = threading.Event()
        self.closed = threading.Event()
        self.error = None

    def disk(self, node):
        return self.folder / f"node{node}.qcow2"

    def path(self, node, what):
        return self.temp / f"{what}{node}"

    def launch(self):
        self.phase = "preparing"
        store, base = self.pool.prepare(self.image)
        for node in range(1, self.count + 1):
            check(not self.done.is_set(), "Start cancelled")
            disk = self.disk(node)
            if not disk.exists():
                partial = disk.with_suffix(".new")
                run("qemu-img", "create", "-f", "qcow2", "-F", "qcow2", "-b", base, partial)
                partial.replace(disk)
            work = self.path(node, "work")
            work.mkdir(exist_ok=True)
            (work / "id.pub").write_text(self.key + "\n")
            for kind in ("ssh", "qmp", "spice", "agent"):
                self.path(node, kind).unlink(missing_ok=True)
            opts = ["-drive", f"file={store},if=virtio,format=raw,readonly=on",
                    "-qmp", f"unix:{self.path(node, 'qmp')},server=on,wait=off",
                    "-chardev", f"socket,id=agent,path={self.path(node, 'agent')},server=on,wait=off",
                    "-device", "virtio-serial-pci",
                    "-device", "virtserialport,chardev=agent,name=org.qemu.guest_agent.0"]
            params = "regInfo=" + self.image["regInfoPath"]
            if self.image["graphical"]:
                opts += ["-spice", f"unix=on,addr={self.path(node, 'spice')},disable-ticketing=on,"
                         "disable-copy-paste=on,disable-agent-file-xfer=on"]
            if self.count == 2:
                params += f" matrix.node={node}"
                endpoint = self.temp / "link"
                if node == 1:
                    endpoint.unlink(missing_ok=True)
                side = "on" if node == 1 else "off"
                opts += ["-netdev", f"stream,id=pair,server={side},addr.type=unix,addr.path={endpoint}",
                         "-device", f"virtio-net-pci,netdev=pair,mac=52:54:00:76:00:0{node}"]
            env = dict(os.environ, TMPDIR=str(work), USE_TMPDIR="1", NIX_DISK_IMAGE=str(disk),
                       QEMU_KERNEL_PARAMS=params,
                       QEMU_NET_OPTS=f"ipv6=off,hostfwd=unix:{self.path(node, 'ssh')}-:22")
            self.phase = "booting"
            self.processes.append(subprocess.Popen([self.image["runner"], *opts], cwd=work, env=env,
                                                  stdin=subprocess.DEVNULL))
            self.wait_ssh(node)
        self.phase = "ready"

    def wait_ssh(self, node):
        until = time.monotonic() + 300
        while not self.done.is_set() and time.monotonic() < until:
            check(self.processes[node - 1].poll() is None, "VM launcher exited before guest SSH was ready")
            try:
                with socket.socket(socket.AF_UNIX) as sock:
                    sock.settimeout(3)
                    sock.connect(str(self.path(node, "ssh")))
                    if sock.recv(4, socket.MSG_WAITALL) == b"SSH-":
                        return
            except OSError:
                pass
            self.done.wait(1)
        raise ValueError("Guest SSH did not become ready")

    def shutdown(self, *, force):
        for i, proc in enumerate(self.processes, 1):
            if proc.poll() is None:
                with contextlib.suppress(OSError):
                    power_down(self.path(i, "agent"))
        for i, proc in enumerate(self.processes, 1):
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                # The socket also exists during early boot, before the guest
                # can service the request. Try the ACPI button as a fallback.
                with contextlib.suppress(OSError, ValueError):
                    qmp(self.path(i, "qmp"), "system_powerdown")
            try:
                proc.wait(timeout=25)
                check(force or proc.returncode == 0, "Guest exited abnormally. Snapshot cancelled.")
            except subprocess.TimeoutExpired:
                check(force, "Guest did not shut down cleanly. Snapshot cancelled.")
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
        self.processes.clear()

    def boot(self):
        with self.lock:
            try:
                self.launch()
            except Exception as error:
                self.phase = "failed"
                self.error = str(error)
                print(f"{self.name}: {error}", file=sys.stderr, flush=True)

    def hold(self, conn):
        threading.Thread(target=self.boot, daemon=True).start()
        conn.settimeout(1)
        last = time.monotonic()
        while not self.done.is_set() and time.monotonic() - last < 90:
            try:
                if not conn.recv(1):
                    break
                last = time.monotonic()
            except socket.timeout:
                pass
            if self.phase == "ready" and any(p.poll() is not None for p in self.processes):
                break

    def release(self):
        self.done.set()
        with self.lock:
            self.phase = "stopping"
            try:
                self.shutdown(force=True)
            finally:
                shutil.rmtree(self.temp, ignore_errors=True)
                with self.pool.lock:
                    self.pool.active.pop(self.name, None)
                self.closed.set()

    def command(self, conn, req):
        op, node = req["op"], req.get("node", 1)
        check(type(node) is int and 1 <= node <= self.count, "Unknown node")
        if op == "status":
            return reply(conn, phase=self.phase, problem=self.error, nodes=self.count)
        if op == "stop":
            self.done.set()
            check(self.closed.wait(120), "VM still stopping")
            return reply(conn, ok=True)
        check(self.phase == "ready" and not self.done.is_set(), "Guest is not ready")
        if op == "share":
            check(self.image["graphical"], "This guest has no desktop")
            self.ticket = secrets.token_hex(32)
            return reply(conn, ticket=self.ticket)
        if op in ("ssh", "view"):
            check(op == "ssh" or self.image["graphical"], "This guest has no desktop")
            dest = self.path(node, "ssh" if op == "ssh" else "spice")
            with socket.socket(socket.AF_UNIX) as sock:
                sock.connect(str(dest))
                reply(conn, ok=True)
                subprocess.run(["socat", f"FD:{conn.fileno()}", f"FD:{sock.fileno()}"],
                               pass_fds=(conn.fileno(), sock.fileno()))
            return
        with self.lock:
            check(self.phase == "ready" and not self.done.is_set(), "Guest is no longer ready")
            if op in ("snapshot", "restore"):
                self.snapshot(op, req["label"])
                return reply(conn, ok=True)
            check(self.image["graphical"], "This guest has no desktop")
            monitor = self.path(node, "qmp")
            if op == "screenshot":
                dest = self.temp / "screen.png"
                qmp(monitor, "screendump", filename=str(dest), format="png")
                reply(conn, size=dest.stat().st_size)
                conn.sendall(dest.read_bytes())
            elif op == "key":
                keys = req["keys"]
                check(isinstance(keys, list) and 1 <= len(keys) <= 8
                      and all(re.fullmatch("[a-z0-9_]{1,20}", k) for k in keys), "Invalid key combination")
                qmp(monitor, "send-key", keys=[{"type": "qcode", "data": k} for k in keys])
                reply(conn, ok=True)
            elif op == "click":
                x, y = req["point"]
                check(all(type(v) is int and 0 <= v <= 100 for v in (x, y)), "Use percentages from 0 to 100")
                events = [{"type": "abs", "data": {"axis": axis, "value": v * 32767 // 100}}
                          for axis, v in zip(("x", "y"), (x, y))]
                events += [{"type": "btn", "data": {"button": "left", "down": flag}} for flag in (True, False)]
                qmp(monitor, "input-send-event", events=events)
                reply(conn, ok=True)
            else:
                raise ValueError("Unsupported guest action")

    def snapshot(self, op, label):
        check(isinstance(label, str) and NAME.fullmatch(label), "Invalid snapshot name")
        self.phase = op
        try:
            self.shutdown(force=False)
            disks = [self.disk(node) for node in range(1, self.count + 1)]
            if op == "snapshot":
                self.save_disks(disks, label)
            elif len(disks) == 1:
                run("qemu-img", "snapshot", "-a", label, disks[0])
            else:
                # Keep the network pair consistent if one restore fails.
                backup = "rollback-" + secrets.token_hex(8)
                self.save_disks(disks, backup)
                restored = False
                try:
                    for disk in disks:
                        run("qemu-img", "snapshot", "-a", label, disk)
                    restored = True
                except (OSError, subprocess.CalledProcessError):
                    for disk in disks:
                        run("qemu-img", "snapshot", "-a", backup, disk)
                    restored = True
                    raise
                finally:
                    if restored:
                        for disk in disks:
                            run("qemu-img", "snapshot", "-d", backup, disk)
                    else:
                        self.done.set()
        finally:
            if not self.processes and not self.done.is_set():
                try:
                    self.launch()
                except Exception:
                    self.done.set()
                    raise
            else:
                self.done.set()

    @staticmethod
    def save_disks(disks, label):
        saved = []
        try:
            for disk in disks:
                run("qemu-img", "snapshot", "-c", label, disk)
                saved.append(disk)
        except (OSError, subprocess.CalledProcessError):
            for disk in saved:
                run("qemu-img", "snapshot", "-d", label, disk)
            raise


class Request(socketserver.BaseRequestHandler):
    def handle(self):
        conn = self.request
        try:
            conn.settimeout(10)
            with conn.makefile("rb", buffering=0) as source:
                request = json.loads(source.readline(2048))
            check(isinstance(request, dict), "Expected a request")
            conn.settimeout(None)
            # Trust the listening socket alone, never a flag in the request.
            self.server.pool.handle(conn, request, viewer=conn.getsockname() == VIEW_SOCKET)
        except (KeyError, ValueError, TypeError, OSError, subprocess.SubprocessError) as error:
            with contextlib.suppress(OSError):
                reply(conn, error=str(error))


if __name__ == "__main__":
    with open(sys.argv[1]) as stream:
        settings = json.load(stream)
    pool = Pool(settings, Path(os.environ["STATE_DIRECTORY"]), Path(os.environ["RUNTIME_DIRECTORY"]))
    with contextlib.ExitStack() as stack:
        servers = []
        for fd in range(3, 3 + int(os.environ.get("LISTEN_FDS", "1"))):
            server = stack.enter_context(socketserver.ThreadingUnixStreamServer("", Request, bind_and_activate=False))
            server.socket.close()
            server.socket = socket.socket(fileno=fd)
            server.pool = pool
            servers.append(server)
        while True:
            ready, _, _ = select.select(servers, [], [], 60)
            if not ready:
                with pool.lock:
                    if not pool.active:
                        break
            for server in ready:
                server.handle_request()
