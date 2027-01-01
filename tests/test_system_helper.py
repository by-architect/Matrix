"""Exercise the service without contacting a real peer, worker or model."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stdout
import hashlib
import importlib.util
import io
import json
import os
import runpy
from pathlib import Path
import shlex
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zlib


ROOT = Path(__file__).resolve().parents[1]
write_sample_vault = runpy.run_path(str(ROOT / "tests/sample_vault.py"))["write_sample_vault"]
SRC = ROOT / "matrix/system/system-helper"


def load(name):
    spec = importlib.util.spec_from_file_location(name, SRC / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


host = load("host")
client = load("client")
reader = load("read_file")
CONFIG = {"name": "workstation", "reachable": {
    "server": {"ip": "192.0.2.10", "sshPort": 9022, "user": "owner", "system": "nixos"},
    "phone": {"ip": "192.0.2.11", "sshPort": 2222, "user": "guest", "system": "android"},
}}
STORAGE = {
    "du": [
        "du /", "du /var/lib", "du /var/lib/docker", "du /var/lib/docker/containerd",
        "du server-data", "du /root", "du /opt",
    ],
    "docker": [
        "docker system df", "docker system df -v", "docker ps -a --size",
        "docker image ls -a", "docker volume ls", "docker builder du",
    ],
    "btrfs": [
        "btrfs filesystem usage /", "btrfs filesystem df /", "btrfs subvolume list /",
        "btrfs subvolume list -s /", "btrfs device stats /",
    ],
    "nix": [
        "nix-store --gc --print-roots", "nix-store --gc --print-dead",
        "nix-env --list-generations -p /nix/var/nix/profiles/system",
    ],
    "lsof": ["lsof +L1"],
}


def request(*args):
    return host.serve(CONFIG, io.BytesIO(json.dumps(args).encode() + b"\n"))


def worker_request(kind, args):
    return host.serve(None, io.BytesIO(json.dumps(args).encode() + b"\n"), worker=kind)


def screenshot(width):
    def chunk(kind, data):
        return len(data).to_bytes(4, "big") + kind + data + zlib.crc32(kind + data).to_bytes(4, "big")

    header = width.to_bytes(4, "big") * 2 + b"\x08\x02\0\0\0"
    pixels = (b"\0" + b"\x00\xff\x0a" * width) * width
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
            + chunk(b"IDAT", zlib.compress(pixels, 0)) + chunk(b"IEND", b""))


class SystemHelper(unittest.TestCase):
    def test_report_prints_follow_up_commands_without_running_them(self):
        units = "example.service loaded failed failed Test\nbad;reboot loaded failed failed Bad\n"
        with patch.object(host, "run", side_effect=[(0, units), (0, "/dev/test 92% /var\n")]) as run:
            code, report = request("", "report")
            self.assertEqual(code, 0)
            self.assertIn("journalctl -b -u example.service -n 80 --no-pager", report)
            self.assertNotIn("journalctl -b -u bad", report)
            self.assertIn("journalctl --disk-usage", report)
            self.assertEqual([call.args[0][0] for call in run.call_args_list], ["systemctl", "df"])

    def test_only_local_and_listed_destinations(self):
        with patch.object(host, "run") as run:
            self.assertEqual(request("", "hosts"), (0, "workstation (local, nixos)\nphone (android)\nserver (nixos)\n"))
            for target in ("other", "192.0.2.10", "user@server", "-oProxyCommand=x", "server\n"):
                self.assertEqual(request(target, "uptime")[0], 2)
            run.assert_not_called()
            request("workstation", "uptime")
            run.assert_called_once_with(["uptime"])

    def test_no_effects_or_shell_syntax_even_on_direct_socket_requests(self):
        bad = [
            ["matrix", "build"], ["matrix", "update"], ["matrix", "clean", "--log"],
            ["matrix", "build", "--log", "--stop"], ["matrix", "update", "--stop-force"],
            ["matrix", "build", "server", "--log"], ["matrix", "vault", "list"],
            ["sudo", "uptime"], ["ssh", "server", "df"], ["sh", "-c", "uptime"],
            ["rm", "/tmp/x"], ["reboot"], ["kill", "1"], ["df", "-h", ">", "/tmp/out"],
            ["systemctl", "restart", "x"], ["systemctl", "--user", "stop", "x"],
            ["systemctl", "status", "--host=elsewhere"], ["systemctl", "status", "x;reboot"],
            ["systemd-analyze", "set-log-level", "debug"], ["journalctl", "--rotate"],
            ["journalctl", "--vacuum-size=1"], ["journalctl", "--file=/tmp/log"],
            ["journalctl", "-n", "1001"], ["journalctl", "-u", "--flush"],
            ["journalctl", "--since", "today;reboot"], ["journalctl", "-b", "0\n"],
            ["gdu", "--interactive"], ["gdu", "/var", "--web"], ["gdu", "--write-config"],
            ["gdu", "--output-file=/tmp/out"], ["du", "--files0-from=/etc/passwd"],
            ["du", "/proc/1/root"], ["du", "/home/../etc"], ["du", "/tmp/$(id)"],
            ["du", "/var", "/tmp"], ["du", "."], ["logcat", "-c"],
        ]
        with patch.object(host, "run") as run:
            for target in ("", "server", "phone"):
                for args in bad:
                    with self.subTest(target=target, args=args):
                        self.assertEqual(request(target, *args)[0], 2)
            for raw in (b"{}", b"[]\n", b"null\n", b'["",{}]\n', b'["","ps"]', b"x" * 5000 + b"\n"):
                self.assertEqual(host.serve(CONFIG, io.BytesIO(raw))[0], 2)
            run.assert_not_called()

    def test_read_mounted_path_through_local_socket(self):
        png = screenshot(360)
        self.assertGreater(len(png), host.OUTPUT_LIMIT)
        with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_UNIX) as listener:
            sock = str(Path(tmp) / "read.sock")
            listener.bind(sock)
            listener.listen()
            listener.settimeout(10)
            connect = socket.socket.connect

            def redirect(connection, path):
                self.assertEqual(path, "/sandbox/.system-helper/read.sock")
                connect(connection, sock)

            def serve():
                with listener.accept()[0] as server:
                    subprocess.run([sys.executable, "-I", SRC / "read_file.py"],
                                   stdin=server, stdout=server, timeout=10, check=True)

            folder = Path(tmp) / "run/user/1001/matrix-path-picker/machines/phone/storage/emulated/0/Pictures/Screenshots"
            folder.mkdir(parents=True)
            for name, content in (("Screenshot 1 (α).png", png), ("empty", b""), ("example.txt", b"text\n")):
                original = folder / name
                original.write_bytes(content)
                with ThreadPoolExecutor(1) as pool, redirect_stdout(io.StringIO()) as output, \
                        patch.object(socket.socket, "connect", redirect):
                    worker = pool.submit(serve)
                    self.assertEqual(client.main("system-helper", ["read", str(original)]), 0)
                    worker.result()
                saved = Path(output.getvalue().strip())
                self.assertEqual(saved.parent, Path("/tmp"))
                self.addCleanup(saved.unlink)
                self.assertEqual(saved.suffix, original.suffix)
                self.assertEqual(saved.stat().st_mode & 0o777, 0o400)
                self.assertEqual(saved.read_bytes(), content)
                self.assertEqual(original.read_bytes(), content)
                self.assertFalse(saved.samefile(original))

    def test_read_rejects_special_files_and_nonlocal_requests(self):
        with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_UNIX) as sock:
            base = Path(tmp)
            os.mkfifo(base / "pipe")
            sock.bind(str(base / "socket"))
            (base / "link").symlink_to("/proc/self/status")
            for value in (tmp, tmp + "/missing", tmp + "/pipe", tmp + "/socket", tmp + "/link",
                          "/dev/null", "/proc/self/status", "relative", "/bad\0path",
                          ["server", "read", tmp], ["read", tmp, "write"], None):
                output = io.BytesIO()
                reader.serve(io.BytesIO(json.dumps(value).encode() + b"\n"), output)
                self.assertEqual(json.loads(output.getvalue())[0], 2, value)
            with patch.object(host, "run") as run, patch.object(client, "query") as query:
                for target in ("", "server", "phone"):
                    self.assertEqual(request(target, "read", tmp)[0], 2)
                for args in (["read"], ["read", "relative"], ["read", tmp, "/out"]):
                    with self.assertRaises(ValueError):
                        client.main("system-helper", args)
                run.assert_not_called()
                query.assert_not_called()

    def test_read_pins_the_file_and_discards_incomplete_copies(self):
        with tempfile.TemporaryDirectory() as tmp:
            original = Path(tmp) / "original"
            original.write_bytes(b"original")
            link = Path(tmp) / "link"
            link.symlink_to(original)
            fstat = os.fstat

            def swap(fd):
                link.unlink()
                link.symlink_to("/dev/null")
                return fstat(fd)

            with patch.object(os, "fstat", swap), reader.open_file(str(link)) as source:
                self.assertFalse(source.writable())
                self.assertEqual(source.read(), b"original")

            new_file = tempfile.NamedTemporaryFile

            def temporary(**kwargs):
                return new_file(**dict(kwargs, dir=tmp))

            with patch.object(tempfile, "NamedTemporaryFile", temporary), self.assertRaises(ValueError):
                client.save_copy(io.BytesIO(b"short"), "/file", 10)
            self.assertEqual(set(Path(tmp).iterdir()), {original, link})

    def test_log_only_client_and_host(self):
        with patch.object(client, "query", return_value=0) as query, patch.object(host, "run") as run:
            for action in ("build", "update"):
                for target in ("", "server"):
                    client.main("matrix", [action] + ([target] if target else []) + ["--log"])
                    words = query.call_args.args[1]
                    self.assertEqual(words, [target, "matrix", action, "--log"])
                    request(*words)
                    if not target:
                        run.assert_called_with(["matrix", action, "--log"])
                    else:
                        self.assertEqual(json.loads(run.call_args.args[1]), words)
            request("phone", "matrix", "build", "--log")
            run.assert_called_with(["matrix", "build", "phone", "--log"])

    def test_remote_ssh_command_is_fixed_and_cannot_forward_again(self):
        words = ["server", "journalctl", "-b", "-1", "-u", "example.service", "-p", "err", "-n", "8"]
        with patch.object(host, "run") as run:
            request(*words)
            ssh, data = run.call_args.args
            self.assertEqual(ssh[-5:], ["-p", "9022", "--", "owner@192.0.2.10",
                                       "/run/current-system/sw/bin/matrix-system-helper-local"])
            self.assertIn("-oStrictHostKeyChecking=yes", ssh)
            self.assertIn("-oClearAllForwardings=yes", ssh)
            self.assertEqual(json.loads(data), words)
            with patch.object(client, "query") as query, patch.object(socket, "gethostname", return_value="server"):
                with patch("sys.stdin", io.TextIOWrapper(io.BytesIO(data))):
                    client.main("matrix-system-helper-local", [])
                local = query.call_args.args[1]
                self.assertEqual(local, ["", *words[1:]])
                request(*local)
                run.assert_called_with(["journalctl", "--no-pager", "--quiet", *words[2:]])
                with patch("sys.stdin", io.TextIOWrapper(io.BytesIO(b'["other","uptime"]\n'))):
                    with self.assertRaises(ValueError):
                        client.main("matrix-system-helper-local", [])
                query.assert_called_once()
            request("phone", "logcat")
            self.assertEqual(run.call_args.args[0][-1], "/system/bin/logcat -d -t 200 '*:E'")

    def test_android_ssh_fixed_commands_only(self):
        with patch.object(host, "run", return_value=(0, "ok")) as run:
            for words, command in host.ANDROID_ROOT.items():
                with self.subTest(words=words):
                    self.assertEqual(request("phone", *words), (0, "ok"))
                    ssh, data = run.call_args.args
                    self.assertEqual(ssh[-2], "guest@192.0.2.11")
                    self.assertEqual(shlex.split(ssh[-1]), ["su", "-c", command])
                    self.assertEqual(data, b"")
            request("phone", "nixup", "log", "tailnet-routes")
            self.assertIn("/data/adb/nixup/units/tailnet-routes/log", run.call_args.args[0][-1])
            request("phone", "df", "-h")
            self.assertEqual(run.call_args.args[0][-1], "/system/bin/df -h")

    def test_android_checks_reject_arbitrary_requests_before_contacting_a_device(self):
        bad = ["shell id", "connect 192.0.2.11", "root", "kill-server", "-s example shell id",
               "su -c id", "sudo id", "nixup log ../secrets", "nixup log mpd;id", "nixup log mpd -f",
               "nixup log sms-bridge", "sm mount public:179,1", "sm list-disks extra", "dmesg -c",
               "blkid /dev/block/mmcblk0", "ip link set tailnet0 up", "logcat -c", "adb adb devices"]
        with patch.object(host, "run") as run, patch.object(socket, "create_connection") as connect:
            for args in bad:
                for prefix in ([], ["adb"]):
                    self.assertEqual(request("phone", *prefix, *args.split())[0], 2, args)
            for target in ("", "server", "unknown"):
                self.assertEqual(request(target, "adb", "devices")[0], 2)
                self.assertEqual(request(target, "nixup", "generation")[0], 2)
            self.assertEqual(request("phone", "adb")[0], 2)
            run.assert_not_called()
            connect.assert_not_called()

    def adb(self, devices, words, packets=None):
        # Simulate the local ADB server on socket pairs and inspect every request.
        devices = devices.encode()
        replies = [b"OKAY" + f"{len(devices):04x}".encode() + devices]
        if packets is not None:
            replies.append(b"OKAYOKAY" + packets)
        clients, servers = [], []
        for reply in replies:
            c, s = socket.socketpair()
            self.addCleanup(c.close)
            self.addCleanup(s.close)
            c.settimeout(2)
            s.settimeout(2)
            s.sendall(reply)
            s.shutdown(socket.SHUT_WR)
            clients.append(c)
            servers.append(s)
        with patch.object(socket, "create_connection", side_effect=clients) as connect:
            result = request("phone", "adb", *words)
        self.assertEqual(connect.call_count, len(replies))
        for call in connect.call_args_list:
            self.assertEqual(call.args, (("127.0.0.1", 5037),))
        commands = []
        for s in servers:
            with s.makefile("rb") as stream:
                while size := stream.read(4):
                    commands.append(stream.read(int(size, 16)).decode())
        self.assertEqual(commands[0], "host:devices")
        return result, commands[1:]

    def test_adb_checks_only_the_selected_peer_over_an_existing_connection(self):
        devices = "other\tdevice\nexample-usb\tdevice\n192.0.2.11:5555\tdevice\n"
        self.assertEqual(self.adb(devices, ["devices"]), ((0, "network\tdevice\n"), []))
        self.assertEqual(self.adb(devices, ["get-state"]), ((0, "device\n"), []))
        packets = b"\x01\x02\0\0\0ok\x02\x01\0\0\0!\x03\x01\0\0\0\x07"
        result, commands = self.adb(devices, ["sm", "list-disks"], packets)
        self.assertEqual(result, (7, "ok!"))
        self.assertEqual(commands, ["host:transport:192.0.2.11:5555",
                                    "shell,v2,raw:su -c '/system/bin/sm list-disks'"])
        with patch.dict(CONFIG["reachable"]["phone"], adbSerialHash=hashlib.sha256(b"example-usb").hexdigest()):
            result, commands = self.adb(devices, ["uptime"], packets)
            self.assertEqual(commands, ["host:transport:example-usb", "shell,v2,raw:/system/bin/uptime"])
        for listing in ("other\tdevice\n", "192.0.2.11:5555\tunauthorized\n", devices + devices):
            self.assertEqual(self.adb(listing, ["uptime"])[0][0], 2)
        for invalid in (b"", b"\x01\xff\xff\xff\xff", b"\x03\x01\0\0\0"):
            self.assertEqual(self.adb(devices, ["uptime"], invalid)[0][0], 2)

    def test_adb_failure_and_bounded_output(self):
        for error in (TimeoutError("timed out"), ConnectionRefusedError()):
            with patch.object(socket, "create_connection", side_effect=error), patch.object(host, "run") as run:
                self.assertEqual(request("phone", "adb", "uptime")[0], 2)
                run.assert_not_called()
        packets = b"\x01\x04\0\0\0abcd\x02\x04\0\0\0efgh\x03\x01\0\0\0\0"
        with patch.object(host, "OUTPUT_LIMIT", 5), patch.dict(CONFIG["reachable"]["phone"], adbPort=5557):
            result, commands = self.adb("192.0.2.11:5557\tdevice\n", ["nixup", "log", "mpd"], packets)
        self.assertEqual(result, (0, "[Earlier output omitted]\ndefgh"))
        self.assertEqual(commands, ["host:transport:192.0.2.11:5557",
                                    "shell,v2,raw:su -c '/system/bin/tail -n 350 /data/adb/nixup/units/mpd/log'"])

    def test_ui_checks_require_a_selected_opted_in_android_peer_and_fixed_arguments(self):
        commands = [("launcher",), ("omalauncher", "files"), ("omalauncher", "log"), ("screenshot",)]
        self.assertEqual(set(host.ANDROID_UI), set(commands))
        with patch.object(host, "run") as run, patch.object(socket, "create_connection") as connect:
            for prefix in ([], ["adb"]):
                for target in ("", "server", "unknown", "phone"):
                    for words in commands:
                        self.assertEqual(request(target, *prefix, *words)[0], 2)
                with patch.dict(CONFIG["reachable"]["phone"], androidUi=True):
                    for words in ("screenshot /tmp/out", "screenshot -d 2", "screencap -p", "launcher home",
                                  "omalauncher log -c", "omalauncher files ../", "omalauncher files;id",
                                  "input keyevent HOME", "cmd package list packages", "dumpsys window"):
                        self.assertEqual(request("phone", *prefix, *words.split())[0], 2)
            connect.assert_not_called()
            run.assert_not_called()

    def test_launcher_checks_use_the_same_fixed_reads_on_both_transports(self):
        packets = b"\x01\x02\0\0\0ok\x03\x01\0\0\0\0"
        with patch.dict(CONFIG["reachable"]["phone"], androidUi=True), \
                patch.object(host, "run", return_value=(0, "ok")) as run:
            for words in (("launcher",), ("omalauncher", "files"), ("omalauncher", "log")):
                self.assertEqual(request("phone", *words), (0, "ok"))
                ssh = run.call_args.args[0]
                self.assertEqual(ssh[-2], "guest@192.0.2.11")
                self.assertEqual(shlex.split(ssh[-1]), ["su", "-c", host.ANDROID_UI[words]])
                result, commands = self.adb("192.0.2.11:5555\tdevice\n", words, packets)
                self.assertEqual(result, (0, "ok"))
                self.assertEqual(commands, ["host:transport:192.0.2.11:5555", "shell,v2,raw:" + ssh[-1]])
                subprocess.run(["sh", "-n", "-c", host.ANDROID_UI[words]], check=True)

    def test_adb_screenshot_is_binary_framed_and_never_truncated_like_logs(self):
        def frame(channel, data):
            return bytes([channel]) + len(data).to_bytes(4, "little") + data

        png = screenshot(72)
        devices = "other\tdevice\n192.0.2.11:5555\tdevice\n"
        done = frame(3, b"\0")
        with patch.dict(CONFIG["reachable"]["phone"], androidUi=True), patch.object(host, "OUTPUT_LIMIT", 128):
            packets = frame(1, png[:50]) + frame(2, b"warning\n") + frame(1, png[50:]) + done
            result, commands = self.adb(devices, ["screenshot"], packets)
            self.assertEqual(result, (0, png))
            self.assertEqual(commands, ["host:transport:192.0.2.11:5555", "shell,v2,raw:/system/bin/screencap -p"])
            for bad in (frame(1, png[:-1]) + done, frame(1, b"not PNG") + done, packets[:-1],
                        frame(1, png) + frame(3, b"\x01"), b"\x01" + (host.SCREENSHOT_LIMIT + 1).to_bytes(4, "little")):
                code, message = self.adb(devices, ["screenshot"], bad)[0]
                self.assertNotEqual(code, 0)
                self.assertIsInstance(message, str)
            self.assertEqual(self.adb("other\tdevice\n", ["screenshot"])[0][0], 2)

    def test_omalauncher_log_never_falls_back_to_all_apps(self):
        command = host.ANDROID_UI["omalauncher", "log"]
        with tempfile.TemporaryDirectory() as tmp:
            # Supply package-manager output, and have logcat show its arguments.
            for name, body in (("cmd", 'printf "%s\\n" "$PACKAGES"'), ("logcat", 'echo "logcat $*"')):
                executable = Path(tmp) / name
                executable.write_text("#!/bin/sh\n" + body + "\n")
                executable.chmod(0o700)
                command = command.replace("/system/bin/" + name, str(executable))
            command = command.replace("/system/bin/sed", "sed")
            package = "package:dev.omalauncher uid:12345"
            other = "package:dev.omalauncher.debug uid:98765"
            for listing in (other + "\n" + package, other, package + "\n" + package, package + ";id", ""):
                proc = subprocess.run(["sh", "-c", command], env=dict(os.environ, PACKAGES=listing),
                                      text=True, capture_output=True)
                if listing == other + "\n" + package:
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    self.assertEqual(proc.stdout.strip(), "logcat -d -t 200 --uid=12345 *:W")
                else:
                    self.assertNotEqual(proc.returncode, 0)
                    self.assertNotIn("logcat", proc.stdout)

    def test_screenshot_through_ssh_and_the_real_helper_socket(self):
        png = screenshot(360)
        self.assertGreater(len(png), host.OUTPUT_LIMIT)
        with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_UNIX) as listener:
            path = Path(tmp)
            sock = str(path / "check.sock")
            listener.bind(sock)
            listener.listen()
            listener.settimeout(10)
            with patch.dict(CONFIG["reachable"]["phone"], androidUi=True):
                (path / "config").write_text(json.dumps(CONFIG))
            (path / "image").write_bytes(png)
            tool = path / "ssh"
            tool.write_text(f"""#!{sys.executable}
import pathlib, shlex, sys
assert sys.argv[-2] == 'guest@192.0.2.11'
assert shlex.split(sys.argv[-1]) == ['su', '-c', '/system/bin/screencap -p']
print('private warning', file=sys.stderr)
sys.stdout.buffer.write(pathlib.Path(__file__).with_name('image').read_bytes())
""")
            tool.chmod(0o700)

            def serve():
                with listener.accept()[0] as server:
                    subprocess.run([sys.executable, "-I", SRC / "host.py", path / "config"],
                                   stdin=server, stdout=server, timeout=10, check=True,
                                   env=dict(os.environ, PATH=tmp + ":" + os.environ["PATH"]))

            with ThreadPoolExecutor(1) as pool, redirect_stdout(io.StringIO()) as output:
                worker = pool.submit(serve)
                code = client.query(sock, ["phone", "screenshot"])
                worker.result()
            self.assertEqual(code, 0)
            saved = Path(output.getvalue().strip())
            self.assertEqual(saved.parent, Path("/tmp"))
            self.addCleanup(saved.unlink)
            self.assertEqual(saved.stat().st_mode & 0o777, 0o600)
            self.assertEqual(saved.read_bytes(), png)

    def test_scans_stay_local_and_noninteractive(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp, patch.object(host, "run") as run:
            link = Path(tmp) / "link"
            link.symlink_to(tmp)
            for program in ("du", "gdu"):
                self.assertEqual(request("", program, str(link))[0], 2)
                mounts = "10 20 0:0 / /mnt/share rw - autofs systemd-1 rw\n"
                with patch.object(Path, "read_text", return_value=mounts):
                    self.assertEqual(request("", program, "/mnt/share/subdir")[0], 2)
            run.assert_not_called()
            request("", "du", tmp)
            self.assertIn("-x", run.call_args.args[0])
            request("", "gdu", tmp)
            cmd = run.call_args.args[0]
            self.assertEqual(cmd[-2:], ["--", tmp])
            for flag in ("--no-delete", "--no-view-file", "--no-spawn-shell", "--non-interactive", "--no-cross"):
                self.assertIn(flag, cmd)

    def test_storage_checks_local_and_over_fixed_ssh_only(self):
        with patch.object(host, "query_storage", return_value=(0, "sizes")) as query, \
                patch.object(host, "remote", return_value=(0, "peer sizes")) as remote, \
                patch.object(host, "run") as run:
            for kind, checks in STORAGE.items():
                for check in checks:
                    words = check.split()
                    with self.subTest(check=check):
                        self.assertEqual(request("", *words), (0, "sizes"))
                        query.assert_called_once_with(kind, words)
                        query.reset_mock()
                        self.assertEqual(request("server", *words), (0, "peer sizes"))
                        remote.assert_called_once_with(CONFIG["reachable"]["server"],
                            "/run/current-system/sw/bin/matrix-system-helper-local",
                            json.dumps(["server", *words]).encode() + b"\n")
                        remote.reset_mock()
                        for dest in ("phone", "unknown"):
                            self.assertEqual(request(dest, *words)[0], 2)
                        query.assert_not_called()
                        remote.assert_not_called()
            run.assert_not_called()

    def test_only_named_sizes_get_extra_permission(self):
        with patch.dict(os.environ, HOME="/home/owner"), \
                patch.object(host, "query_storage", return_value=(0, "")) as query, \
                patch.object(host, "run", return_value=(0, "")) as run:
            for check in STORAGE["du"]:
                words = check.split()
                path = "/home/owner/Storage/Data/AppData/server" if words[1] == "server-data" else words[1]
                self.assertEqual(request("workstation", "du", "-xhd1", path)[0], 0)
                query.assert_called_once_with("du", words)
                query.reset_mock()
            self.assertEqual(request("", "du", "/home/owner/Storage/Data/AppData/server")[0], 0)
            query.assert_called_once_with("du", ["du", "server-data"])
            query.reset_mock()
            run.assert_not_called()
            for args in (["du", "/tmp"], ["gdu", "/tmp"]):
                self.assertEqual(request("", *args)[0], 0)
                self.assertEqual(run.call_args.args[0][0], args[0])
            query.assert_not_called()

    def test_storage_workers_only_accept_their_own_fixed_arguments(self):
        with patch.object(host, "run", return_value=(0, "report")) as run, \
                patch.object(host, "scan_size", return_value=(0, "sizes")) as scan:
            for kind, checks in STORAGE.items():
                for check in checks:
                    words = check.split()
                    with self.subTest(check=check):
                        for other in STORAGE:
                            if other != kind:
                                self.assertEqual(worker_request(other, words)[0], 2)
                        self.assertEqual(worker_request(kind, words + ["--help"])[0], 2)
                        self.assertEqual(worker_request(kind, words)[0], 0)
                        if kind == "du":
                            scan.assert_called_once_with(words[1])
                            run.assert_not_called()
                        else:
                            command = ["lsof", "-nP", "+L1"] if kind == "lsof" else words
                            run.assert_called_once_with(command, worker=kind)
                            scan.assert_not_called()
                        run.reset_mock()
                        scan.reset_mock()

    def test_storage_rejects_mutations_and_extra_arguments_even_on_private_sockets(self):
        bad = [
            "sudo du -xhd1 /", "du -xhd1 /tmp", "du -xhd1 /root/.ssh", "du -L /root",
            "du /var/lib/../root", "du -xhd1 /home/other/Storage/Data/AppData/server",
            "du --files0-from=/etc/shadow", "du /root /opt", "gdu /root",
            "docker system prune", "docker system df --format=json", "docker ps -a --size -q",
            "docker -H tcp://example.invalid system df", "docker --context remote system df",
            "docker volume rm a", "docker image prune", "docker builder prune", "docker run sh",
            "btrfs balance start /", "btrfs device stats -z /", "btrfs subvolume delete /",
            "btrfs subvolume list -s /home", "btrfs filesystem resize max /",
            "nix-store --gc", "nix-store --gc --print-dead --delete", "nix-store --delete /nix/store/x",
            "nix-env --delete-generations old", "nix-env --list-generations -p /tmp/test",
            "lsof +L1 /etc/shadow", "lsof -D b/tmp/cache", "lsof +L1;true",
        ]
        with patch.object(host, "run") as run, patch.object(host, "query_storage") as query, \
                patch.object(host, "scan_size") as scan:
            for check in bad:
                with self.subTest(check=check):
                    for dest in ("", "server", "phone"):
                        self.assertEqual(request(dest, *check.split())[0], 2)
                    for kind in STORAGE:
                        self.assertEqual(worker_request(kind, check.split())[0], 2)
            for kind in STORAGE:
                for malformed in (None, {}, [], [None], ["du", []], ["du", "/root\n"], ["", "du", "/"]):
                    self.assertEqual(worker_request(kind, malformed)[0], 2)
            run.assert_not_called()
            query.assert_not_called()
            scan.assert_not_called()

    def test_privileged_scan_is_one_level_and_stays_on_the_opened_directory(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, HOME=tmp):
            base = Path(tmp) / "Storage/Data/AppData/server"
            (base / "visible/deeper").mkdir(parents=True)
            (base / "skip mount").mkdir()
            elsewhere = Path(tmp) / "elsewhere"
            (elsewhere / "private").mkdir(parents=True)
            (base / "link").symlink_to(elsewhere)
            mounts = f"10 20 0:0 / {base}/skip\\040mount rw - autofs systemd-1 rw\n"
            original_run = host.run

            def swap_and_run(cmd, **kwargs):
                self.assertIn("-x", cmd)
                self.assertIn("--max-depth=1", cmd)
                base.rename(base.with_name("old"))
                base.symlink_to(elsewhere)
                return original_run(cmd, **kwargs)

            with patch.object(Path, "read_text", return_value=mounts), \
                    patch.object(host, "run", side_effect=swap_and_run):
                code, output = worker_request("du", ["du", "server-data"])
                self.assertEqual(code, 0, output)
                self.assertEqual([row.split("\t")[1] for row in output.splitlines()],
                                 [str(base / "visible"), str(base)])
            with patch.object(host, "run") as run:
                self.assertEqual(worker_request("du", ["du", "server-data"])[0], 2)
                mounts = f"10 20 0:0 / {base.parent} rw - nfs server rw\n"
                with patch.object(Path, "read_text", return_value=mounts):
                    self.assertIn("local directory", worker_request("du", ["du", "server-data"])[1])
                run.assert_not_called()

    def test_real_socket_service_uses_only_fixed_tools(self):
        with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_UNIX) as listener:
            sock = str(Path(tmp) / "check.sock")
            listener.bind(sock)
            listener.listen()
            settings = Path(tmp) / "test.json"
            settings.write_text(json.dumps(CONFIG))
            tool = Path(tmp) / "systemctl"
            tool.write_text(f"#!{sys.executable}\nimport sys\nprint('\\x1b' + ' '.join(sys.argv[1:]))\nsys.exit(3)\n")
            tool.chmod(0o755)
            env = dict(os.environ, PATH=tmp + ":" + os.environ["PATH"])
            # Use a real full-duplex socket as systemd's StandardInput/Output.
            def serve():
                with listener.accept()[0] as server:
                    subprocess.run([sys.executable, "-I", SRC / "host.py", settings], env=env,
                                   stdin=server, stdout=server, timeout=10, check=True)

            listener.settimeout(10)
            with ThreadPoolExecutor(1) as pool, redirect_stdout(io.StringIO()) as output:
                worker = pool.submit(serve)
                code = client.query(sock, ["", "systemctl", "status", "example.service"])
                worker.result()
            self.assertEqual(code, 3)
            self.assertEqual(output.getvalue(), "--no-pager --no-ask-password status example.service\n")

    def test_storage_socket_pins_local_daemons_and_discards_client_settings(self):
        with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_UNIX) as listener:
            sock = str(Path(tmp) / "storage.sock")
            listener.bind(sock)
            listener.listen()
            listener.settimeout(10)
            env = dict(os.environ, PATH=tmp + ":" + os.environ["PATH"], DOCKER_HOST="tcp://example.invalid",
                       DOCKER_CONFIG="/root/.docker", DOCKER_CONTEXT="other", NIX_REMOTE="other")
            connect = socket.socket.connect
            for kind, words in (("docker", ["docker", "system", "df", "-v"]),
                                ("nix", ["nix-store", "--gc", "--print-dead"])):
                tool = Path(tmp) / words[0]
                tool.write_text(f"#!{sys.executable}\nimport json, os, sys\n"
                                "print(json.dumps([sys.argv[1:], dict(os.environ)]))\nsys.exit(3)\n")
                tool.chmod(0o700)

                def serve():
                    with listener.accept()[0] as server:
                        subprocess.run([sys.executable, "-I", SRC / "host.py", "--storage", kind],
                                       stdin=server, stdout=server, env=env, timeout=10, check=True)

                def redirect(connection, path):
                    self.assertEqual(path, f"/run/matrix-system-helper-{kind}.sock")
                    connect(connection, sock)

                with ThreadPoolExecutor(1) as pool, patch.object(socket.socket, "connect", redirect):
                    worker = pool.submit(serve)
                    code, output = request("", *words)
                    worker.result()
                self.assertEqual(code, 3, output)
                args, settings = json.loads(output)
                self.assertEqual(args, words[1:])
                self.assertEqual(settings["HOME"], "/tmp")
                self.assertNotIn("DOCKER_CONTEXT", settings)
                if kind == "docker":
                    self.assertEqual(settings["DOCKER_HOST"], "unix:///run/docker.sock")
                    self.assertEqual(settings["DOCKER_CONFIG"], "/tmp/.docker")
                    self.assertEqual(settings["BUILDX_BUILDER"], "default")
                    self.assertNotIn("NIX_REMOTE", settings)
                else:
                    self.assertEqual(settings["NIX_REMOTE"], "daemon")
                    self.assertNotIn("DOCKER_HOST", settings)

    def test_short_reads_and_bounded_log_tail(self):
        self.assertEqual(host.run(["uname", "-r"]), (0, os.uname().release + "\n"))
        code, output = host.run([sys.executable, "-c", "print('x'*300000+'exit 17')"])
        self.assertEqual(code, 0)
        self.assertTrue(output.startswith("[Earlier output omitted]") and output.endswith("exit 17\n"))
        self.assertLess(len(output), 270000)
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, HOME=tmp):
            base = Path(tmp) / "Storage/Data/AppData/server"
            base.mkdir(parents=True)
            with patch.object(host, "run", return_value=(0, "1K\t./x\n" * 10000 + "10M\t.\n")):
                code, output = worker_request("du", ["du", "server-data"])
            self.assertEqual(code, 0)
            self.assertTrue(output.startswith("[Earlier output omitted]") and output.endswith(f"10M\t{base}\n"))
            self.assertLess(len(output), 270000)

    def test_nixos_modules(self):
        with tempfile.TemporaryDirectory() as tmp:
            fixture = Path(tmp) / "hosts.json"
            write_sample_vault(fixture, {
                "config-accounts": {"settings": "{}"},
                "config-services": {"settings": '{"card":"ABCD-1234"}'},
                "host-logos": {"user": "phone", "ip": "192.0.2.1", "sshPort": 2222,
                               "adbPort": 5557, "adbSerial": "example-usb"},
                "host-nebuchadnezzar": {"user": "owner", "ip": "192.0.2.2", "sshPort": 2222},
                "host-mjolnir": {"user": "server", "ip": "192.0.2.3", "sshPort": 2222},
                "host-osiris": {"user": "owner", "ip": "192.0.2.4", "public": True},
            })
            result = subprocess.check_output([
                "nix-instantiate", "--eval", "--strict", "--store", "dummy://",
                "--arg", "nixpkgs", "<nixpkgs>", "tests/system-helper-test.nix",
            ], cwd=ROOT, env=dict(os.environ, MATRIX_VAULT_FILE=str(fixture)))
            self.assertEqual(result.strip(), b"true")


if __name__ == "__main__":
    unittest.main()
