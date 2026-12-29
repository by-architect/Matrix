"""Exercise the service without contacting a real peer, worker or model."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stdout
import importlib.util
import io
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "matrix/system/system-helper"


def load(name):
    spec = importlib.util.spec_from_file_location(name, SRC / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


host = load("host")
client = load("client")
CONFIG = {"name": "workstation", "reachable": {
    "server": {"ip": "192.0.2.10", "sshPort": 9022, "user": "owner", "system": "nixos"},
    "phone": {"ip": "192.0.2.11", "sshPort": 2222, "user": "guest", "system": "android"},
}}


def request(*args):
    return host.serve(CONFIG, io.BytesIO(json.dumps(args).encode() + b"\n"))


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

    def test_short_reads_and_bounded_log_tail(self):
        self.assertEqual(host.run(["uname", "-r"]), (0, os.uname().release + "\n"))
        code, output = host.run([sys.executable, "-c", "print('x'*300000+'exit 17')"])
        self.assertEqual(code, 0)
        self.assertTrue(output.startswith("[Earlier output omitted]") and output.endswith("exit 17\n"))
        self.assertLess(len(output), 270000)

    def test_nixos_modules(self):
        with tempfile.TemporaryDirectory() as tmp:
            fixture = Path(tmp) / "hosts.json"
            fixture.write_text(json.dumps({"version": 3, "items": {
                "config-accounts": {"settings": "{}"},
                "config-services": {"settings": '{"card":"ABCD-1234"}'},
                "host-logos": {"user": "phone", "ip": "192.0.2.1", "sshPort": 2222},
                "host-nebuchadnezzar": {"user": "owner", "ip": "192.0.2.2", "sshPort": 2222},
                "host-mjolnir": {"user": "server", "ip": "192.0.2.3", "sshPort": 2222},
                "host-osiris": {"user": "owner", "ip": "192.0.2.4", "public": True},
            }}))
            result = subprocess.check_output([
                "nix-instantiate", "--eval", "--strict", "--store", "dummy://",
                "--arg", "nixpkgs", "<nixpkgs>", "tests/system-helper-test.nix",
            ], cwd=ROOT, env=dict(os.environ, MATRIX_VAULT_FILE=str(fixture)))
            self.assertEqual(result.strip(), b"true")


if __name__ == "__main__":
    unittest.main()
