"""Run the packaged CLI against a temporary checkout and a stand-in SSH client."""

import importlib.util
import json
import os
from pathlib import Path
import shutil
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]


def load(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / "modules/system/services/test-vm" / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


manager = load("manager")
route = load("route")


class Relay(socketserver.BaseRequestHandler):
    def handle(self):
        with self.request.makefile("rb", buffering=0) as stream:
            host = stream.readline().decode().strip()
        if host == "?":
            self.request.sendall(b'["small","large"]\n')
        else:
            manager.Request(self.request, None, self.server.pools[host])


class FakeVM:
    pid = 0

    def __init__(self, *args, **kwargs):
        self.returncode = None

    def poll(self):
        return self.returncode

    def wait(self, timeout):
        self.returncode = 0


def resources(path):
    return dict(memory=8192 if path.name == "small" else 32768, total=32768,
                cpus=8, idle=6, disk=140000)


def fake_run(*args):
    if args[0] == "prepare":
        args[-1].touch()
    elif args[0] == "qemu-img":
        if args[1] in ("convert", "create"):
            if isinstance(args[-1], Path):
                args[-1].touch()
        else:
            _, _, mode, label, disk = args
            snapshot = disk.with_suffix("." + label)
            if mode == "-c":
                snapshot.write_bytes(disk.read_bytes())
            elif mode == "-d":
                snapshot.unlink()
            else:
                disk.write_bytes(snapshot.read_bytes())


def fake_qmp(path, command, **kwargs):
    if command == "screendump":
        Path(kwargs["filename"]).write_bytes(b"\x89PNG\r\n\x1a\nimage")
    return {}


class Host:
    def __init__(self, base, name):
        folder = base / name
        folder.mkdir()
        (folder / "size").write_text(str(4 * 1024**3))
        images = {p: dict(prepare="prepare", version=p, runner="qemu", regInfoPath="/test", sizeFile=folder / "size",
                          graphical=p in ("desktop", "hyprland", "niri"))
                  for p in ("minimal", "server", "desktop", "hyprland", "niri")}
        cfg = dict(host=name, memorySize=4096, diskSize=65536, cores=2, maxGuests=4, images=images)
        self.pool = manager.Pool(cfg, folder, folder)


RENDER = """
let
  p = import <nixpkgs> {};
  inherit (p) lib;
  pkgs = p // {
    writeText = _: text: lib.escapeShellArg text;
    writeShellApplication = args: builtins.replaceStrings [ "$(cat " ] [ "$(printf %s " ] args.text;
  };
in import ./matrix/system/matrix-test/client.nix {
  inherit pkgs;
  inherit (p) lib;
  access = builtins.getEnv "ACCESS" + "/matrix-test-control";
}
"""
SSH = r"""
set -eu
[[ "$*" == *"ProxyCommand="*"_proxy "* ]]
[[ -r "$MATRIX_TEST_LOGIN" ]]
[[ "${@: -2:1}" == root@matrix-test ]]
cmd=${!#}
printf '%s\n' "$cmd" >> "$ACCESS/requests"
case "$cmd" in
  *"exec bash -l") [[ "$*" == *"-t root@matrix-test"* ]]; exit ;;
  nixos-version) exit "${SSH_RESULT:-0}" ;;
esac
# Confine all guest paths to the temporary directory.
cmd=${cmd//\/work/$ACCESS/work}
cmd=${cmd//\/var\/log/$ACCESS}
exec bash -c "$cmd"
"""


class MatrixTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        self.checkout = self.base / "checkout"
        self.checkout.mkdir()
        (self.base / "work").mkdir()
        (self.base / "matrix-test-control").mkdir()
        self.server = socketserver.ThreadingUnixStreamServer(str(self.base / "matrix-test-control/control.sock"), Relay)
        self.server.daemon_threads = True
        self.server.pools = {name: Host(self.base, name) for name in ("small", "large")}
        self.large = self.server.pools["large"].pool
        self.enterContext(patch.object(manager, "resources", side_effect=resources))
        self.enterContext(patch.object(manager, "run", side_effect=fake_run))
        self.monitor = self.enterContext(patch.object(manager, "qmp", side_effect=fake_qmp))
        self.enterContext(patch.object(manager.Guest, "wait_ssh"))
        # Replace only the broker's subprocess calls. The packaged CLI, Git
        # copy pipeline, SSH key generation and session watcher run as usual.
        fake_process = self.enterContext(patch.object(manager, "subprocess", wraps=subprocess))
        fake_process.SubprocessError = subprocess.SubprocessError
        fake_process.CalledProcessError = subprocess.CalledProcessError
        fake_process.Popen.side_effect = FakeVM
        self.launch = fake_process.Popen
        threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.owner = self.new_owner()
        self.addCleanup(self.release_all)
        self.env = dict(os.environ, MATRIX_TEST_OWNER=str(self.owner.pid), ACCESS=tmp.name, PATH=f"{tmp.name}:{os.environ['PATH']}")
        self.script = self.base / "matrix-test"
        body = subprocess.check_output(["nix", "eval", "--impure", "--raw", "--expr", RENDER],
                                       env=self.env, cwd=ROOT, text=True)
        self.write("matrix-test", "set -euo pipefail\n" + body)
        self.write("systemctl", 'exit 1')
        self.env["XDG_RUNTIME_DIR"] = tmp.name
        self.write("fzf", r'''
cat > "$ACCESS/choices"
while IFS= read -r line; do
  if [[ $line == *"$PICK"* ]]; then printf '%s\n' "$line"; exit 0; fi
done < "$ACCESS/choices"
exit 130
''')
        self.write("ssh", SSH)
        self.write("git", r'''
case "$1" in
  rev-parse) echo "$ACCESS/checkout" ;;
  ls-files)
    [[ "$*" == *"--cached --others --exclude-standard"* ]]
    printf '%s\0' 'one file' 'sub/new' 'deleted' 'secrets/key' 'sub/secrets/key' 'link/id' '.env' 'sub/.ssh/id' '.env.test.local'
    ;;
  *) exit 3 ;;
esac
''')
        for name in ("nix", "nix-build", "journalctl"):
            self.write(name, 'printf "%s\\n" "$@"\nexit "${BUILD_RESULT:-0}"')
        for path in ["one file", "sub/new", "secrets/key", "sub/secrets/key", ".env", "sub/.ssh/id", ".env.test.local"]:
            file = self.checkout / path
            file.parent.mkdir(exist_ok=True)
            file.write_text(path)
        (self.checkout / "link").symlink_to(self.base)

    def write(self, program, body):
        file = self.base / program
        file.write_text(f"#!{shutil.which('bash')}\n" + body)
        file.chmod(0o700)

    def cli(self, *args, code=0):
        result = subprocess.run([self.script, *args], cwd=self.checkout / "sub", env=self.env,
                                text=True, capture_output=True, timeout=20)
        self.assertEqual(result.returncode, code, result.stderr)
        return result.stdout

    def new_owner(self):
        owner = subprocess.Popen(["sleep", "120"])
        self.addCleanup(owner.wait)
        self.addCleanup(owner.terminate)
        return owner

    def release_all(self):
        for host in self.server.pools.values():
            for job in list(host.pool.active.values()):
                job.done.set()
                job.closed.wait(4)

    def test_resource_choice_release_and_no_implicit_desktop(self):
        self.assertIn("large", self.cli("list"))
        self.cli("logs", code=1)
        self.cli("status", code=1)
        self.cli("create", code=1)
        self.cli("--node", "2", "start", code=1)
        self.launch.assert_not_called()
        self.cli("start")
        self.assertIn("large/minimal", self.cli("status"))
        self.assertIn("large-minimal ", self.cli("status"))
        self.assertNotIn("-spice", self.launch.call_args.args[0])
        self.assertIn("hostfwd=unix:/", self.launch.call_args.kwargs["env"]["QEMU_NET_OPTS"])
        old = self.large.active["minimal"]
        self.cli("run", "true")
        self.launch.assert_called_once()
        second = self.new_owner()
        self.env["MATRIX_TEST_OWNER"] = str(second.pid)
        self.cli("stop", code=1)
        self.cli("start")
        self.assertIn("minimal-2", self.cli("status"))
        self.assertIn("large-minimal-1 ", self.cli("status"))
        self.assertIn("large/minimal-2", self.cli("status", "large/minimal-2"))
        self.owner.terminate()
        self.owner.wait()
        self.assertTrue(old.closed.wait(6))
        self.assertEqual(list(self.large.active), ["minimal-2"])
        self.cli("stop")
        self.assertIn("minimal", self.large.inventory())
        self.cli("destroy", "large/minimal")
        self.assertNotIn("minimal", self.large.inventory())

    def test_session_ids_and_picker_preserve_ownership_and_arguments(self):
        self.env["PICK"] = "minimal"
        self.cli("start", "--pick")
        self.assertEqual("ok", self.cli("run", "large-minimal", "printf", "%s", "ok"))
        self.assertEqual("--pick", self.cli("--pick", "run", "printf", "%s", "--pick"))
        self.assertEqual("--log", self.cli("run", "printf", "%s", "--log"))
        self.assertEqual("--no-pager\n-u\nfoo\n", self.cli("logs", "--pick", "-u", "foo"))
        self.cli("snapshot", "--pick", "clean")
        self.cli("restore", "--pick", "clean")
        self.cli("screenshot", "--pick", code=1)
        self.env["PICK"] = "cancel"
        self.cli("stop", "--pick", code=130)
        self.assertIn("large-minimal", self.cli("status"))
        self.env["PICK"] = "large-minimal"
        self.cli("stop", "--pick")
        self.env["PICK"] = "large/minimal"
        self.cli("shell", "--pick")
        self.assertIn("large-minimal-1", self.cli("status"))
        self.cli("stop", "large-minimal", code=1)
        self.cli("stop", "large-minimal-1")
        self.cli("destroy", "--pick")
        self.assertFalse(self.large.inventory())

    def test_choose_profile_and_filter_visible_sessions(self):
        self.env["PICK"] = "desktop"
        self.cli("create", "ui-test", "--pick", "--agent", "alice")
        self.cli("start", "small/minimal")
        self.assertIn("agent=alice", self.cli("list"))
        self.cli("key", "--pick", "ctrl", "alt", "t")
        self.assertNotIn("minimal", (self.base / "choices").read_text())
        self.env["MATRIX_TEST_OWNER"] = str(self.new_owner().pid)
        self.assertIn("large-desktop", self.cli("status", "alice"))
        self.assertIn("large-desktop", self.cli("status", "--pick"))
        self.cli("stop", "--pick", code=1)
        self.cli("logs", "--pick", code=1)
        self.cli("run", "large-desktop", "true", code=1)
        self.cli("stop", "large-desktop", code=1)
        self.cli("view", "--pick", code=1)
        self.assertNotIn("minimal", (self.base / "choices").read_text())
        self.assertEqual(self.launch.call_count, 2)
        second = self.env["MATRIX_TEST_OWNER"]
        self.env["MATRIX_TEST_OWNER"] = str(self.owner.pid)
        self.cli("stop", "small/minimal")
        self.env["MATRIX_TEST_OWNER"] = second
        self.cli("start", "small/desktop", "--agent", "alice")
        self.cli("view", "alice", code=1)
        self.cli("status", "alice", code=1)
        self.assertIn("small-desktop", self.cli("status", "small-desktop"))
        self.assertIn("large-desktop", self.cli("status", "large-desktop"))
        self.env["PICK"] = "small"
        self.assertNotIn("large-desktop", self.cli("list", "--pick"))

    def test_viewer_recovers_stale_tmux_display_only_for_the_viewer(self):
        self.cli("start", "desktop")
        self.env.pop("SSH_CONNECTION", None)
        self.env.update(WAYLAND_DISPLAY="wayland-0", WAYLAND_SOCKET="99", DISPLAY="", GDK_BACKEND="x11")
        self.write("remote-viewer", r'''
printf '%s\n' "$WAYLAND_DISPLAY" "$DISPLAY" "$GDK_BACKEND" "$XAUTHORITY" "$WAYLAND_SOCKET" "$EXTRA"
''')
        self.env.update(XAUTHORITY="", EXTRA="")
        # A stale socket file still passes a file-type check.
        with socket.socket(socket.AF_UNIX) as old:
            old.bind(str(self.base / "wayland-0"))
        self.cli("view", "desktop", code=1)
        live = self.enterContext(socket.socket(socket.AF_UNIX))
        live.bind(str(self.base / "wayland-2"))
        live.listen()
        self.assertEqual(self.cli("view", "desktop", "--log"), "wayland-2\n\nwayland,x11\n\n\n\n")
        other = self.enterContext(socket.socket(socket.AF_UNIX))
        other.bind(str(self.base / "wayland-3"))
        other.listen()
        self.cli("view", "desktop", code=1)  # Do not guess between sessions.
        self.write("systemctl", r'''
[[ "$*" == "--user show-environment" ]] || exit 1
printf '%s\n' WAYLAND_DISPLAY=wayland-3 DISPLAY=:7 XAUTHORITY=/example/auth EXTRA=ignored
''')
        self.assertEqual(self.cli("view", "desktop", "--log"), "wayland-3\n:7\nwayland,x11\n/example/auth\n\n\n")
        self.env.update(WAYLAND_DISPLAY=str(self.base / "wayland-2"), DISPLAY=":4")
        self.assertEqual(self.cli("view", "--log", "desktop"), f"{self.base}/wayland-2\n:4\nwayland,x11\n\n\n\n")
        self.env.update(DISPLAY="localhost:10.0", XAUTHORITY="/example/forward")
        self.assertEqual(self.cli("view", "--log", "desktop"), "\nlocalhost:10.0\nx11\n/example/forward\n\n\n")
        self.launch.assert_called_once()

    def test_view_log_keeps_output_and_exit_status(self):
        self.cli("start", "desktop")
        self.env.update(DISPLAY=":test", PICK="desktop")
        self.write("remote-viewer", "echo opened; echo diagnostic >&2; exit 17")
        for args in (("desktop", "--log"), ("--log", "--pick"), ("--ticket", "--log")):
            ticket = "large/desktop/example-ticket\n" if "--ticket" in args else ""
            result = subprocess.run([self.script, "view", *args], env=self.env,
                                    input=ticket, start_new_session=True, text=True, capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 17, result.stderr)
            self.assertEqual(result.stdout, "opened\n")
            self.assertIn("diagnostic", result.stderr)
            self.assertNotIn("example-ticket", result.stderr)

        # A failed exec must still reach the caller in background mode.
        (self.base / "remote-viewer").write_text("#!/missing/interpreter\n")
        result = subprocess.run([self.script, "view", "desktop"], env=self.env,
                                text=True, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 1)
        self.assertIn("--log", result.stderr)

    def test_host_viewer_uses_only_the_selected_remote_session(self):
        self.cli("create", "ui-test", "desktop", "--agent", "alice")
        job = self.large.active["ui-test"]
        self.env.update(MATRIX_TEST_OWNER=str(self.new_owner().pid), DISPLAY=":test", PICK="alice")
        view = self.base / "matrix-test-view/control.sock"
        view.parent.mkdir()
        self.enterContext(patch.object(manager, "VIEW_SOCKET", str(view)))
        relay = self.enterContext(socketserver.ThreadingUnixStreamServer(str(view), Relay))
        relay.pools = self.server.pools
        threading.Thread(target=relay.serve_forever, daemon=True).start()
        self.addCleanup(relay.shutdown)
        request = dict(op="view", target="large", name="ui-test", session="large-desktop", viewer=True)
        with self.assertRaises(ValueError):
            self.large.lookup(request)
        for op in ("ssh", "stop", "share", "destroy"):
            with self.assertRaises(ValueError):
                self.large.handle(None, dict(request, op=op), viewer=True)
        self.assertIs(job, self.large.lookup(request, viewer=True))
        self.assertNotIn(job.token, self.cli("list"))
        # The viewer connects to a real Unix socket. The stub relays a byte
        # from the stand-in SPICE socket across the two actual fd pairs.
        listener = self.enterContext(socket.socket(socket.AF_UNIX))
        listener.bind(str(job.path(1, "spice")))
        listener.listen()
        listener.settimeout(4)
        def bridge(args, pass_fds):
            with listener.accept()[0] as spice:
                spice.sendall(b"V")
                os.write(pass_fds[0], os.read(pass_fds[1], 1))
        manager.subprocess.run.side_effect = bridge
        self.write("remote-viewer", r'''
exec python3 -c '
import os, socket, sys
print("viewer output")
print("viewer diagnostic", file=sys.stderr)
if "VIEW_GATE" in os.environ:
    gate = socket.socket(socket.AF_UNIX)
    gate.settimeout(6)
    gate.connect(os.environ["VIEW_GATE"])
    assert gate.recv(1) == b"G"
with socket.socket(socket.AF_UNIX) as s:
    s.settimeout(4)
    s.connect(sys.argv[1].removeprefix("spice+unix://"))
    assert s.recv(1) == b"V"
    if "VIEW_GATE" in os.environ:
        gate.sendall(b"V")
' "$1"
''')
        self.write("socat", r'''
exec python3 -c '
import os, sys
a,b = [int(s.split(":")[1]) for s in sys.argv[1:]]
os.write(a,os.read(b,1))
' "$@"
''')
        for selector in ("alice", "large-desktop", "ui-test", "--pick"):
            self.assertEqual(self.cli("view", selector, "--log"), "viewer output\n")
        self.check_detached_viewer()
        self.assertIsNone(job.ticket)
        self.assertEqual(self.launch.call_count, 1)
        self.env["MATRIX_TEST_OWNER"] = str(self.owner.pid)
        self.cli("stop", "ui-test")
        self.cli("start", "ui-test")
        with self.assertRaises(ValueError):
            self.large.lookup(request, viewer=True)
        self.assertIn("large-desktop-1", self.cli("status"))

    def check_detached_viewer(self):
        # Hold the viewer until the launcher has returned and its controlling
        # terminal has closed. Then open a new SPICE channel through the relay.
        gate = self.enterContext(socket.socket(socket.AF_UNIX))
        gate.bind(str(self.base / "gate"))
        gate.listen()
        gate.settimeout(5)
        env = dict(self.env, VIEW_GATE=gate.getsockname(), TMPDIR=str(self.base))
        master, slave = os.openpty()
        try:
            launcher = ("import fcntl, os, sys, termios; fcntl.ioctl(0, termios.TIOCSCTTY, 0); "
                        "os.execv(sys.argv[1], sys.argv[1:])")
            result = subprocess.run([sys.executable, "-c", launcher, self.script, "view", "--pick"],
                                    env=env, stdin=slave, start_new_session=True, capture_output=True, timeout=4)
        finally:
            os.close(master)
            os.close(slave)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((result.stdout, result.stderr), (b"", b""))
        with gate.accept()[0] as viewer:
            viewer.settimeout(5)
            viewer.sendall(b"G")
            self.assertEqual(viewer.recv(1), b"V")
        deadline = time.monotonic() + 4
        while list(self.base.glob("tmp*/spice")) and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertFalse(list(self.base.glob("tmp*/spice")))

    def test_capacity_and_exclusive_claims(self):
        request = dict(profile="minimal", key="ssh-ed25519 " + "A" * 68, name="example")
        def reserve(_):
            try:
                return self.large.reserve(request)
            except ValueError:
                return None
        with ThreadPoolExecutor(4) as workers:
            jobs = [job for job in workers.map(reserve, range(4)) if job]
        self.assertEqual(len(jobs), 1)
        jobs[0].release()
        self.large.cfg["maxGuests"] = 1
        self.assertFalse(self.large.capacity("network")["free"])
        self.cli("start", "network", code=1)  # small lacks safe headroom for a pair
        self.large.cfg["maxGuests"] = 2
        self.cli("start", "network")
        self.assertEqual(self.launch.call_count, 2)
        self.assertIn("matrix.node=2", self.launch.call_args.kwargs["env"]["QEMU_KERNEL_PARAMS"])
        self.assertNotIn("-spice", self.launch.call_args.args[0])
        self.cli("start", "server")
        self.assertIn("small/server", self.cli("status", "server"))
        self.assertIn("large/network", self.cli("status"))
        self.assertIn("small/server", self.cli("status"))
        self.cli("stop")
        self.assertFalse(any(h.pool.active for h in self.server.pools.values()))

    def test_promised_memory_counts_before_qemu_touches_it(self):
        pool = self.server.pools["small"].pool
        request = dict(profile="minimal", key="ssh-ed25519 " + "A" * 68)
        job = pool.reserve(request)
        try:
            self.assertEqual(pool.capacity("minimal")["available"], 3072)
            with self.assertRaisesRegex(ValueError, "Insufficient"):
                pool.reserve(request)
            job.processes.append(FakeVM())
            # Pages already in use by QEMU were deducted by MemAvailable.
            with patch.object(manager, "allocated_memory", return_value=2048):
                self.assertEqual(pool.capacity("minimal")["available"], 5120)
                self.assertTrue(pool.capacity("minimal")["free"])
        finally:
            job.release()

    def test_desktop_input_snapshots_and_no_control_leak(self):
        self.cli("create", "demo", "desktop")
        self.assertIn("-spice", self.launch.call_args.args[0])
        self.cli("screenshot", "demo")
        self.assertTrue((self.checkout / "sub/demo.png").read_bytes().startswith(b"\x89PNG"))
        self.cli("key", "demo", "ctrl", "alt", "t")
        self.cli("click", "demo", "40", "60")
        self.cli("click", "demo", "-1", "60", code=1)
        self.cli("destroy", "large/demo", code=1)
        ticket = self.cli("share", "demo").strip().split("/")[-1]
        with self.assertRaises(ValueError):
            self.large.lookup(dict(op="ssh", name="demo", ticket=ticket))
        job = self.large.active["demo"]
        self.assertIs(job, self.large.lookup(dict(op="view", name="demo", ticket=ticket)))
        job.disk(1).write_text("clean")
        self.cli("snapshot", "demo", "clean")
        job.disk(1).write_text("changed")
        self.cli("restore", "demo", "clean")
        self.assertEqual(job.disk(1).read_text(), "clean")
        self.assertEqual(self.launch.call_count, 3)
        self.cli("stop", "demo")
        self.cli("start", "demo")
        self.assertEqual(job.disk(1).read_text(), "clean")
        self.assertIn("profile\ndesktop", self.cli("build", "--env", "demo"))

    def test_pair_restore_reverts_the_first_disk_if_the_second_fails(self):
        self.cli("start", "network")
        job = self.large.active["network"]
        for node in (1, 2):
            job.disk(node).write_text("clean")
        self.cli("snapshot", "network", "clean")
        for node in (1, 2):
            job.disk(node).write_text(f"current-{node}")
        job.disk(2).with_suffix(".clean").unlink()
        self.cli("restore", "network", "clean", code=1)
        for node in (1, 2):
            self.assertEqual(job.disk(node).read_text(), f"current-{node}")
        self.assertIn("ready", self.cli("status", "network"))
        self.assertFalse(list(job.folder.glob("*.rollback-*")))

    def test_reject_direct_requests_and_bad_targets(self):
        with self.assertRaises(ValueError):
            self.large.handle(None, dict(target="wrong", op="probe"))
        with self.assertRaises(ValueError):
            self.large.lookup(dict(name="unknown", token="wrong", op="stop"))
        with self.assertRaises(ValueError):
            self.large.reserve(dict(profile="minimal", name="../outside", key="invalid"))
        routes = {"host": "local", "peers": {"peer": dict(ip="192.0.2.4", sshPort=2222, user="owner")}}
        self.assertEqual(route.route(routes, "peer")[-1], "/run/current-system/sw/bin/matrix-test-local")
        self.assertEqual(route.route(routes, "peer", viewer=True)[-1], "/run/current-system/sw/bin/matrix-test-view-local")
        self.assertEqual(route.route(routes, "local", viewer=True)[-1], "UNIX-CONNECT:/run/matrixtest-view.sock")
        with self.assertRaises(KeyError):
            route.route(routes, "peer;id")

    def test_failure_releases_reservation_and_shows_log_hint(self):
        self.launch.side_effect = OSError("launcher failed")
        result = subprocess.run([self.script, "start"], env=self.env, text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 1)
        self.assertIn("launcher failed", result.stderr)
        self.assertIn("matrix-test-vm.service", result.stderr)
        self.assertFalse(self.large.active)

    def test_copy_and_run(self):
        self.cli("sync")
        files = self.base / "work"
        self.assertEqual(sorted(p.relative_to(files).as_posix() for p in files.rglob("*")),
                         ["one file", "sub", "sub/new"])
        self.assertEqual(self.cli("run", "cat", "one file"), "one file")
        arg = "literal $(exit 17) ' ; *\n"
        self.assertEqual(self.cli("run", "printf", "%s", arg), arg)
        self.cli("run", "bash", "-c", "exit 13", code=13)
        self.assertIn("profile\nminimal", self.cli("build"))
        self.env["BUILD_RESULT"] = "42"
        out = self.cli("build", ".#example", "--argstr", "name", arg, code=42)
        self.assertIn("--no-link\n--print-out-paths\n.#example\n", out)
        self.assertTrue(out.endswith(arg + "\n"))
        self.assertEqual(out, self.cli("logs", "build"))

    def test_terminal_and_logs(self):
        self.assertEqual(json.loads(self.cli("--help", "--json"))["name"], "matrix-test")
        self.cli("run", code=1)
        self.cli("start")
        self.cli()
        self.assertEqual(self.cli("logs"), "--no-pager\n")
        self.assertEqual(self.cli("logs", "-u", "example"), "--no-pager\n-u\nexample\n")
        self.cli("stop")
        self.assertEqual(self.large.active, {})

    def test_nixos_tests_use_one_headless_guest_and_return_visual_artifacts(self):
        self.write("nix-build", r"""
printf '%s\n' "$@"
if [[ "$*" == *"-A visual" ]]; then
  mkdir -p result
  printf '\211PNG\r\n\032\nimage' >result/desktop.png
fi
""")
        self.assertIn("-A\nnetwork", self.cli("test", "network"))
        self.assertIn("-A\nvisual", self.cli("test", "visual"))
        self.assertEqual((self.checkout / "sub/matrix-test-visual.png").read_bytes(), b"\x89PNG\r\n\x1a\nimage")
        self.assertIn("tests/example.nix", self.cli("test", "tests/example.nix"))
        self.launch.assert_called_once()
        self.assertNotIn("-spice", self.launch.call_args.args[0])


class Startup(unittest.TestCase):
    def test_socket_activation_and_routing_keep_the_first_request_intact(self):
        # Supply both listening sockets at fd 3 and 4 as systemd does.
        with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_UNIX) as listener:
            base = Path(tmp)
            pool = Host(base, "large").pool
            settings = base / "config.json"
            settings.write_text(json.dumps(dict(pool.cfg, peers={}), default=str))
            listener.bind(str(base / "pool"))
            listener.listen()
            second = self.enterContext(socket.socket(socket.AF_UNIX))
            second.bind(str(base / "second"))
            second.listen()
            env = dict(os.environ, PATH=tmp, STATE_DIRECTORY=str(pool.root), RUNTIME_DIRECTORY=tmp, LISTEN_FDS="2")
            socat = base / "socat"
            socat.write_text(f"#!{sys.executable} -I\n" + """
import os, socket, sys
assert sys.argv[1:] == ["STDIO", "UNIX-CONNECT:/run/matrixtest.sock"]
with socket.socket(socket.AF_UNIX) as dest:
    dest.connect(os.environ["RUNTIME_DIRECTORY"] + "/pool")
    dest.sendall(sys.stdin.buffer.readline())
    sys.stdout.buffer.write(dest.makefile("rb").readline())
""")
            socat.chmod(0o700)
            fds = listener.fileno(), second.fileno()
            args = [shutil.which("bash"), "-c", 'exec 3<&"$1" 4<&"$2"; shift 2; exec "$@"', "service",
                    *map(str, fds), sys.executable, "-I", manager.__file__, settings]
            with subprocess.Popen(args, env=env, pass_fds=fds) as worker:
                try:
                    with self.relay(settings, env) as client:
                        client.settimeout(5)
                        client.sendall(b'large\n{"target":"large","op":"probe","profile":"minimal"}\n')
                        result = json.loads(client.makefile("rb").readline())
                        self.assertEqual(result["busy"], {})
                        self.assertIn("network", result["profiles"])
                    with socket.socket(socket.AF_UNIX) as client:
                        client.settimeout(5)
                        client.connect(str(base / "second"))
                        client.sendall(b'{"target":"large","op":"probe","profile":"minimal"}\n')
                        self.assertEqual(json.loads(client.makefile("rb").readline())["sessions"], {})
                finally:
                    worker.terminate()

    def relay(self, settings, env):
        client, server = socket.socketpair()
        with server:
            proc = subprocess.Popen([sys.executable, "-I", route.__file__, settings],
                                    env=env, stdin=server, stdout=server)
        self.addCleanup(proc.wait, 5)
        return client

    def test_wait_for_guest_banner_and_report_early_exit(self):
        with tempfile.TemporaryDirectory() as base, socket.socket(socket.AF_UNIX) as server:
            pool = Host(Path(base), "large").pool
            job = pool.reserve(dict(profile="minimal", key="ssh-ed25519 " + "A" * 68))
            self.addCleanup(job.release)
            proc = FakeVM()
            job.processes.append(proc)
            server.bind(str(job.path(1, "ssh")))
            server.listen()
            with ThreadPoolExecutor(1) as workers:
                ready = workers.submit(job.wait_ssh, 1)
                with server.accept()[0] as client:
                    self.assertFalse(ready.done())
                    client.sendall(b"SSH-2.0-test\r\n")
                ready.result(timeout=3)
            proc.returncode = 1
            with self.assertRaisesRegex(ValueError, "launcher exited"):
                job.wait_ssh(1)


if __name__ == "__main__":
    unittest.main()
