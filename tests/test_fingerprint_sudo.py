"""Offline SSH settings, pairing, and fingerprint approval with a simulated reader."""
import importlib.util
import io
import json
import os
import runpy
from pathlib import Path
import pty
import pwd
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

ROOT = Path(__file__).resolve().parents[1]
write_sample_vault = runpy.run_path(str(ROOT / "tests/sample_vault.py"))["write_sample_vault"]
spec = importlib.util.spec_from_file_location("reader", ROOT / "matrix/system/fingerprint-sudo/agent.py")
reader = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reader)


class Reader(unittest.TestCase):
    def setUp(self):
        self.key = Ed25519PrivateKey.generate()
        self.public = self.key.public_key()
        self.identity = reader.string(b"ssh-ed25519") + reader.string(self.public.public_bytes_raw())
        self.challenge = os.urandom(32)
        self.sign = b"\x0d" + reader.string(self.identity) + reader.string(self.challenge) + bytes(4)
        self.confirm = mock.Mock(return_value=True)

    def exchange(self, *requests):
        source = io.BytesIO(b"".join(reader.string(data) for data in requests))
        dest = io.BytesIO()
        reader.serve(source, dest, self.key, self.confirm)
        return dest.getvalue()

    def test_only_one_approval_for_one_challenge(self):
        # OpenSSH tries session-bind, then pam_rssh lists keys and asks for a signature.
        result = self.exchange(b"\x1b" + reader.string(b"session-bind@openssh.com"),
                               b"\x0b", self.sign, self.sign)
        identities = b"\x0c" + (1).to_bytes(4, "big") + reader.string(self.identity) + reader.string(b"fingerprint sudo")
        expected = reader.string(b"\x05") + reader.string(identities)
        self.assertEqual(result[:len(expected)], expected)
        signature = result[-64:]
        self.assertEqual(result[len(expected):], reader.string(
            b"\x0e" + reader.string(reader.string(b"ssh-ed25519") + reader.string(signature))))
        self.public.verify(signature, self.challenge)
        self.confirm.assert_called_once_with()

    def test_rejected_scan_and_unrelated_requests_never_sign(self):
        for request in (b"\x11", b"\x13", self.sign[:-1], self.sign + b"x",
                        self.sign[:-1] + b"\x01", self.sign.replace(self.identity, bytes(len(self.identity)))):
            self.assertEqual(self.exchange(request), reader.string(b"\x05"))
        self.confirm.assert_not_called()
        self.confirm.return_value = False
        self.assertEqual(self.exchange(self.sign), reader.string(b"\x05"))
        self.confirm.assert_called_once_with()

    def test_unavailable_reader_and_concurrent_prompts_fall_back(self):
        with mock.patch("builtins.open", mock.mock_open()), mock.patch.object(reader.fcntl, "flock") as lock, \
                mock.patch.object(reader, "approve") as approve:
            lock.side_effect = BlockingIOError()
            self.assertFalse(reader.confirm("owner", "server"))
            approve.assert_not_called()
            lock.side_effect = None
            for error in [FileNotFoundError(), subprocess.TimeoutExpired("pamtester", 15),
                          subprocess.CalledProcessError(1, "notify-send")]:
                approve.side_effect = error
                self.assertFalse(reader.confirm("owner", "server"))

    @mock.patch.object(reader.subprocess, "check_output")
    def test_locked_remote_and_wrong_user_have_no_reader(self, output):
        active = "Name=owner\nActive=yes\nRemote=no\nLockedHint=no"
        for prop, value in (("Active=yes", "Active=no"), ("Remote=no", "Remote=yes"),
                            ("Name=owner", "Name=guest"), ("LockedHint=no", "LockedHint=yes")):
            output.side_effect = ["1", active.replace(prop, value)]
            self.assertIsNone(reader.local_session("owner"))
        output.side_effect = ["1", active]
        self.assertEqual(reader.local_session("owner"), "1")

    @mock.patch.object(reader, "local_session")
    @mock.patch.object(reader.subprocess, "run")
    def test_one_touch_with_local_notice_and_a_second_session_check(self, run, session):
        owner = pwd.getpwuid(os.getuid())
        session.return_value = "1"
        run.return_value.returncode = 0
        self.assertTrue(reader.approve(owner.pw_name, "server"))
        notice, scan = run.call_args_list
        self.assertIn("sudo on server", notice.args[0])
        self.assertFalse(any(arg.startswith("--action") for arg in notice.args[0]))
        self.assertEqual(notice.kwargs["user"], owner.pw_uid)
        self.assertEqual(scan.args[0], ["pamtester", "matrix-fingerprint-sudo", owner.pw_name, "authenticate"])
        self.assertIs(scan.kwargs["stdin"], subprocess.DEVNULL)
        run.return_value.returncode = 1
        self.assertFalse(reader.approve(owner.pw_name, "server"))
        run.return_value.returncode = 0
        session.side_effect = ["1", "1", "2"]
        self.assertFalse(reader.approve(owner.pw_name, "server"))


class Settings(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        folder = Path(directory.name)
        items = {
            "host-nebuchadnezzar": {"user": "owner", "ip": "192.0.2.10", "sshPort": 2222},
            "host-mjolnir": {"user": "remote", "ip": "192.0.2.20", "sshPort": 2223},
            "host-logos": {"user": "mobile", "ip": "192.0.2.30"},
            "host-osiris": {"user": "public", "ip": "192.0.2.40", "public": True},
            "key-tailscale": {"tailnet": "example.invalid"},
            "config-fingerprint-sudo-logos-to-mjolnir": {"pub": "phone"},
            "config-fingerprint-sudo-osiris-to-mjolnir": {"pub": "public"},
        }

        def render():
            vault = folder / "vault.json"
            write_sample_vault(vault, items)
            command = ["nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--json"]
            if path := os.getenv("HOME_MANAGER_PATH"):
                command += ["--argstr", "homeManager", path]
            result = subprocess.check_output(command + ["tests/fingerprint-sudo-test.nix"],
                                             cwd=ROOT, env=os.environ | {"MATRIX_VAULT_FILE": str(vault)})
            return json.loads(result)

        cls.before = render()
        if shutil.which("shellcheck"):
            subprocess.run(["shellcheck", "-s", "bash", "-"], input=cls.before["maker"], text=True, check=True)
        cls.config = folder / "ssh_config"
        cls.config.write_text(cls.before["client"])
        # Run the actual key maker in a temporary folder as the test user.
        with tempfile.TemporaryDirectory(dir=os.getenv("MATRIX_TEST_KEY_DIR")) as private:
            maker = cls.before["maker"].replace('if (( EUID != 0 )); then exec /run/wrappers/bin/sudo "$0"; fi', "")
            maker = maker.replace("/var/lib/matrix-fingerprint-sudo", private + "/keys")
            assert "/run/wrappers/" not in maker and "/var/lib/" not in maker
            def publish():
                return json.loads(subprocess.check_output(["bash", "-c", maker]))["items"]
            cls.pair, = publish()
            cls.again, = publish()
            key = Path(private) / "keys/mjolnir"
            cls.mode = key.stat().st_mode & 0o777
            cls.pub = serialization.load_ssh_private_key(key.read_bytes(), password=None).public_key().public_bytes(
                serialization.Encoding.OpenSSH, serialization.PublicFormat.OpenSSH).decode()
        items[cls.pair["name"]] = cls.pair["fields"]
        cls.after = render()

    def test_pairing_only_publishes_the_destination_public_key(self):
        self.assertEqual(self.mode, 0o600)
        self.assertEqual(self.again, self.pair)
        self.assertEqual(self.pair["fields"], {"pub": self.pub, "expiry": "never",
                                               "generate": "matrix vault create-key fingerprint-sudo"})
        self.assertEqual(self.after["keys"], self.pub + "\n")

    def test_sudo_keeps_password_and_uses_a_separate_fingerprint_only_check(self):
        self.assertNotIn("libpam_rssh", self.before["sudo"])
        self.assertIsNone(self.before["keys"])
        auth = [line for line in self.after["sudo"].splitlines() if line.startswith("auth ")]
        self.assertIn("auth sufficient ", auth[0])
        self.assertIn("libpam_rssh.so auth_key_file=/etc/matrix-fingerprint-sudo/$user", auth[0])
        self.assertIn("pam_unix.so", auth[1])
        scan = [line for line in self.after["fingerprint"].splitlines() if line.startswith("auth ")]
        self.assertEqual(len(scan), 1)
        self.assertIn("pam_fprintd.so max-tries=1 timeout=12", scan[0])

    def ssh(self, *args, terminal=True):
        master, slave = pty.openpty()
        try:
            output = subprocess.check_output(["ssh", "-G", "-F", self.config, *args],
                                             stderr=slave if terminal else subprocess.DEVNULL, text=True)
            return dict(line.split(" ", 1) for line in output.splitlines() if " " in line)
        finally:
            os.close(master)
            os.close(slave)

    def test_terminal_uses_only_its_own_destination_socket(self):
        for args in (["mjolnir"], ["mjolnir.example.invalid"], ["-p", "2223", "remote@192.0.2.20"],
                     ["-t", "mjolnir", "sudo", "-k", "id"]):
            options = self.ssh(*args)
            self.assertEqual(options["forwardagent"], "/run/matrix-fingerprint-sudo-mjolnir.sock")
            self.assertEqual(options["controlmaster"], "false")
            self.assertNotIn("controlpath", options)

    def test_background_jobs_and_other_destinations_do_not_forward(self):
        for args in (["-N", "mjolnir"], ["mjolnir", "true"], ["-s", "mjolnir", "sftp"],
                     ["other@mjolnir"], ["-p", "22", "mjolnir"], ["logos"], ["osiris"], ["nebuchadnezzar"]):
            options = self.ssh(*args)
            self.assertEqual(options["forwardagent"], "no")
            self.assertEqual(options["controlmaster"], "auto")
        self.assertEqual(self.ssh("mjolnir", terminal=False)["forwardagent"], "no")


if __name__ == "__main__":
    unittest.main()
