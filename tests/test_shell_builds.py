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
        self.script.write_text("""set -euo pipefail
PMC_FALLBACK_PATH=
C_DIM= C_RESET= C_ERROR= C_INFO= C_BOLD= C_SUCCESS= C_WARNING=
help_wanted() { return 1; }
""" + script)
        self.env = dict(os.environ, PMC_SHELL_PYTHON=sys.executable, PROJECT_BUILDS="1",
                        PMC_VERSION="test", PMC_BUILD_MEMORY="25%", HOME=str(self.work),
                        PMC_PROJECTS_ROOT=str(self.work / "Projects"), PMC_TEST_LIB=str(self.script),
                        PATH=str(self.work) + os.pathsep + os.environ["PATH"])
        self.env.pop("PMC_AS_LIB", None)
        self.env.pop("PMC_MEMORY", None)

    def local(self, *args, cwd=None):
        env = self.env.copy()
        env.pop("PROJECT_BUILDS")
        return subprocess.run(["bash", self.script, *args], cwd=cwd or self.work, env=env,
                              capture_output=True, text=True, timeout=10)

    def tool(self, name, body="touch ran"):
        path = self.work / name
        path.write_text("#!/usr/bin/env bash\n" + body + "\n")
        path.chmod(0o700)
        return path

    def test_real_nix_checks_without_a_build_service(self):
        config = (ROOT / "modules/server/t3code/project-nix.conf").read_text()
        data = self.work / "data"
        (self.work / "nix.conf").write_text(config.replace("@dataPath@", str(data)))
        self.env.pop("NIX_REMOTE", None)
        self.env.update(NIX_CONF_DIR=str(self.work), NIX_CONFIG="experimental-features = nix-command flakes")
        flake = self.work / "example"
        flake.mkdir()
        (flake / "flake.nix").write_text("""
          {
            outputs = { self }: {
              checks.${builtins.currentSystem}.local = derivation {
                name = "project-check";
                system = builtins.currentSystem;
                builder = "/bin/sh";
                args = [ "-c" "printf checked > $out" ];
              };
            };
          }
        """)
        for cmd in (["nix-instantiate", "--parse", "example/flake.nix"],
                    ["nix", "flake", "check", "--offline", "--impure", "path:" + str(flake)],
                    ["nix", "eval", "--expr", "6 * 7"]):
            with self.subTest(cmd=cmd):
                result = self.local("limited", "--", *cmd)
                self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "42")
        outputs = (data / "nix/store").glob("*-project-check")
        self.assertEqual([output.read_text() for output in outputs], ["checked"])

    def test_local_build_and_test_scripts_work_through_pmc_and_its_library(self):
        project = self.work / "Projects/Sample"
        folder = project / "branches/main"
        folder.mkdir(parents=True)
        (project / "scripts").mkdir()
        (folder / "Cargo.toml").touch()
        self.tool("cargo", 'printf "%s\\n" "$@"')
        result = self.local("build", "debug", cwd=folder)
        self.assertEqual((result.returncode, result.stdout), (0, "build\n"), result.stderr)
        check = project / "scripts/test-web-unit.sh"
        check.write_text('PMC_AS_LIB=1 source "$PMC_TEST_LIB"\npmc_script "Web tests"\nlimited cargo test\n')
        result = self.local("scripts", "test-web", cwd=folder)
        self.assertEqual((result.returncode, result.stdout), (0, "test\n"), result.stderr)
        self.tool("matrix")
        with check.open("a") as script:
            script.write("limited matrix build phone\n")
        blocked = self.local("scripts", "test-web", cwd=folder)
        self.assertNotEqual(blocked.returncode, 0)
        self.assertIn("config builds on", blocked.stderr)
        self.assertFalse((folder / "ran").exists())
        bundle = project / "scripts/build-web-debug.sh"
        bundle.write_text("echo bundled\n")
        result = self.local("web", "build", "debug", cwd=folder)
        self.assertEqual((result.returncode, result.stdout), (0, "bundled\n"), result.stderr)

    def test_android_builds_require_permission_after_kind_or_script_selection(self):
        project = self.work / "Projects/App"
        scripts = project / "scripts"
        scripts.mkdir(parents=True)
        (project / "settings.gradle").write_text("id 'com.android.application'")
        (scripts / "build-apk-debug.sh").write_text("touch ran\n")
        for command in [("build", "debug"), ("apk", "run"), ("scripts", "build-apk")]:
            with self.subTest(command=command):
                result = self.local(*command, cwd=project)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("config builds on", result.stderr)
                self.assertFalse((project / "ran").exists())

    def test_limited_gates_device_and_system_actions_but_not_project_work(self):
        for name in ("matrix", "nix", "nixos-rebuild", "gradlew", "adb", "flutter", "eval-hosts.sh"):
            self.tool(name)
        for command in [
            ("matrix", "build", "phone"), ("matrix", "update"), ("nixos-rebuild", "switch"),
            ("env", "VAR=value", str(self.work / "matrix"), "build"),
            ("nix", "run", ".#nixup-rebuild", "--", "switch"),
            ("nix", "build", ".#nixosConfigurations.test.config.system.build.toplevel"),
            ("eval-hosts.sh", "--build"), ("flutter", "build", "apk"), ("./gradlew", "assembleDebug"),
            ("./gradlew", "test", ":app:installDebug"), ("adb", "-s", "phone", "install", "app.apk"),
        ]:
            with self.subTest(command=command):
                result = self.local("limited", *command)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("config builds on", result.stderr)
                self.assertFalse((self.work / "ran").exists())
        for command in [("nix", "eval", ".#nixosConfigurations.test.config.system.build.toplevel"),
                        ("nix", "build", "--dry-run", ".#nixosConfigurations.test.config.system.build.toplevel"),
                        ("eval-hosts.sh",), ("flutter", "build", "web"), ("nixos-rebuild", "dry-build"),
                        ("nix", "build", ".#package"), ("./gradlew", "test"), ("adb", "devices")]:
            with self.subTest(command=command):
                result = self.local("limited", *command)
                self.assertEqual(result.returncode, 0, result.stderr)
                (self.work / "ran").unlink()

    def test_local_job_keeps_its_arguments_and_status_even_when_the_service_is_down(self):
        self.tool("check", 'printf "%s\\n" "$1"; exit 42')
        for enabled in ("", "1"):
            with self.subTest(enabled=enabled):
                result = subprocess.run(["bash", self.script, "limited", "check", "a b"],
                                        cwd=self.work, env=dict(self.env, PROJECT_BUILDS=enabled),
                                        capture_output=True, text=True, timeout=5)
                self.assertEqual((result.returncode, result.stdout), (42, "a b\n"), result.stderr)

    def test_off_and_unavailable_never_run_a_system_build(self):
        self.tool("matrix")
        for enabled, message in [("", "config builds on"), ("1", "could not put pmc")]:
            result = subprocess.run(["bash", self.script, "limited", "matrix", "build"],
                                    cwd=self.work, env=dict(self.env, PROJECT_BUILDS=enabled),
                                    capture_output=True, text=True, timeout=5)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(message, result.stderr)
            self.assertFalse((self.work / "ran").exists())

    def test_peer_parent_is_the_calling_shell_and_a_reply_alone_is_insufficient(self):
        self.tool("matrix", "echo from-project; exit 42")
        with socket.socket(socket.AF_UNIX) as server:
            server.bind(str(self.sock))
            server.listen()
            server.settimeout(3)
            for moved in (False, True):
                with subprocess.Popen(["bash", self.script, "limited", "matrix", "build"],
                                      env=self.env, cwd=self.work,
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
