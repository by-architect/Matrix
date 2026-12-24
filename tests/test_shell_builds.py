"""Exercise the pmc client over a real local socket without changing any control groups."""
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "modules/server/t3code"))
import build_scope


class BuildScopeTest(unittest.TestCase):
    container = "a" * 64
    group = Path("/user.slice/user-1000.slice/user@1000.service/pmc.slice/project-builds.service")

    @classmethod
    def setUpClass(cls):
        cls.pmc = subprocess.check_output([
            "nix-instantiate", "--eval", "--raw", "--expr",
            "import ./matrix/home/project-manager/pmc-script.nix {}",
        ], cwd=ROOT, text=True)

    def setUp(self):
        self.work = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.sock = self.work / "scope.sock"
        self.script = self.work / "pmc"
        # Substitute a marker only for the kernel's read-only group file.
        script = self.pmc.replace("/sandbox/.pmc-builds/scope.sock", str(self.sock))
        script = script.replace('"/proc/${1:-$BASHPID}/cgroup"', '"$PWD/group"')
        self.script.write_text("set -euo pipefail\nPMC_FALLBACK_PATH=\nC_DIM= C_RESET= C_ERROR=\n" + script)
        self.env = dict(os.environ, PMC_SHELL_PYTHON=sys.executable, PROJECT_BUILDS="1",
                        PMC_VERSION="test", PMC_BUILD_MEMORY="25%")
        self.env.pop("PMC_AS_LIB", None)
        self.env.pop("PMC_MEMORY", None)

    def test_off_and_unavailable_never_run_the_payload(self):
        for enabled, message in [("", "config builds on"), ("1", "could not put pmc")]:
            result = subprocess.run(["bash", self.script, "limited", "touch", "ran"],
                                    cwd=self.work, env=dict(self.env, PROJECT_BUILDS=enabled),
                                    capture_output=True, text=True, timeout=5)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(message, result.stderr)
            self.assertFalse((self.work / "ran").exists())

    def test_peer_parent_is_the_calling_shell_and_a_reply_alone_is_insufficient(self):
        with socket.socket(socket.AF_UNIX) as server:
            server.bind(str(self.sock))
            server.listen()
            server.settimeout(3)
            for moved in (False, True):
                with subprocess.Popen(["bash", self.script, "limited", "bash", "-c",
                                       "echo from-project; exit 42"], env=self.env, cwd=self.work,
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as task:
                    client, _ = server.accept()
                    with client:
                        peer, uid, _ = struct.unpack("3i", client.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
                        self.assertEqual(uid, os.getuid())
                        self.assertIn(f"PPid:\t{task.pid}\n", Path(f"/proc/{peer}/status").read_text())
                        with patch.object(build_scope, "parent", side_effect=[task.pid, 1, task.pid]), \
                                patch.object(build_scope, "cgroup", return_value=self.group), \
                                patch.object(build_scope.subprocess, "run") as call:
                            build_scope.attach(client, self.container, self.group)
                            self.assertEqual(call.call_args.args[0][-6:], [
                                "AttachProcessesToUnit", "ssau", self.group.name, "", "1", str(task.pid)])
                        if moved:
                            (self.work / "group").write_text("0::/../.." + str(self.group))
                        client.sendall(b"1")
                    out, err = task.communicate(timeout=5)
                    if moved:
                        self.assertEqual((out, task.returncode), ("from-project\n", 42), err)
                    else:
                        self.assertIn("Could not verify pmc.slice", err)
                        self.assertEqual(out, "")

    def test_rejects_wrong_owner_container_and_non_project_parents(self):
        uid = os.getuid()
        client = Mock()
        docker = Path("/system.slice/docker-" + self.container + ".scope")
        status = f"Uid:\t{uid} {uid} {uid} {uid}\nPPid:\t111\nNSpid:\t222 10\n"
        for owner, peer_group, parent_group, parent_status in [
                (uid + 1, docker, docker, status),
                (uid, self.group, docker, status),
                (uid, docker, Path("/docker/" + "b" * 64), status),
                (uid, docker, docker, status.replace("222 10", "111 1")),
                (uid, docker, docker, status.replace("222 10", "111")),
                (uid, docker, docker, status.replace("Uid:\t", "Uid:\t99999 "))]:
            client.getsockopt.return_value = struct.pack("3i", 222, owner, 100)
            with patch.object(build_scope, "cgroup", side_effect=[peer_group, parent_group]), \
                    patch.object(Path, "read_text", side_effect=[status, parent_status]), \
                    patch.object(build_scope.subprocess, "run") as call, self.assertRaises(ValueError):
                build_scope.attach(client, self.container, self.group)
            call.assert_not_called()


if __name__ == "__main__":
    unittest.main()
