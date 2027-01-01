"""Desktop shortcuts with synthetic process data. Never send a real signal."""

import importlib.util
from pathlib import Path
import signal
import tempfile
import unittest
from unittest.mock import patch


def load(name, file):
    path = Path(__file__).resolve().parents[1] / "modules" / file
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


desktop = load("desktop", "home-manager/desktop/main/emergency-interrupt.py")
worker = load("worker", "system/apps/desktop/interrupt-nix-worker.py")


class EmergencyInterrupt(unittest.TestCase):
    def setUp(self):
        self.proc = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.object(desktop, "PROC", self.proc))
        self.kill = self.enterContext(patch.object(signal, "pidfd_send_signal"))
        self.run = self.enterContext(patch.object(desktop.subprocess, "run"))
        self.browsing = desktop.Process(11, 1000, 1, "browser", 20, 100000, 8000)
        self.compiling = desktop.Process(12, 30001, 1, "rustc", 50, 100, 4000)
        self.workers = {30001: "nixbld1"}

    def fake_process(self, p):
        path = self.proc / str(p.pid)
        path.mkdir(exist_ok=True)
        fields = ["0"] * 22
        fields[0:2] = ["R", str(p.parent)]
        fields[11:13] = [str(p.ticks - 1), "1"]
        fields[19], fields[21] = str(p.start), str(p.pages)
        (path / "stat").write_text(f"{p.pid} ({p.name}) " + " ".join(fields))
        (path / "cgroup").write_text("0::/system.slice/nix-daemon.service/build\n")
        return path

    def test_cpu_compares_recent_activity_and_memory_uses_resident_pages(self):
        first = {11: self.browsing, 12: self.compiling}
        second = {11: self.browsing._replace(ticks=100001), 12: self.compiling._replace(ticks=130)}
        with patch.object(desktop, "snapshot", side_effect=[first, second, first]), patch.object(desktop.time, "sleep"):
            self.assertEqual(desktop.select("cpu", 1000, self.workers), second[12])
            self.assertEqual(desktop.select("memory", 1000, self.workers), first[11])

    def test_cpu_ignores_idle_and_reused_pids(self):
        first = {11: self.browsing, 12: self.compiling}
        second = {11: self.browsing, 12: self.compiling._replace(ticks=150, start=80)}
        with patch.object(desktop, "snapshot", side_effect=[first, second]), patch.object(desktop.time, "sleep"):
            self.assertIsNone(desktop.select("cpu", 1000, self.workers))

    def test_snapshot_excludes_session_ancestors_root_and_other_users(self):
        data = {i: self.browsing._replace(pid=i, name=name) for i, name in enumerate(
            ["Hyprland", ".Hyprland-wrapp", "niri", "umbriel", "systemd", "quickshell", "swaylock"], 30)}
        data.update({11: self.browsing, 12: self.compiling,
                     13: self.browsing._replace(pid=13, uid=0),
                     14: self.browsing._replace(pid=14, uid=1001),
                     15: self.browsing._replace(pid=15, parent=16),
                     16: self.browsing._replace(pid=16)})
        for p in data.values():
            self.fake_process(p)
        with patch.object(desktop, "read_process", side_effect=data.get), patch.object(desktop.os, "getpid", return_value=15):
            self.assertEqual(set(desktop.snapshot(1000, self.workers)), {11, 12})
            (self.proc / "12/cgroup").write_text("0::/system.slice/other.service\n")
            self.assertEqual(set(desktop.snapshot(1000, self.workers)), {11})

    def test_user_target_is_pinned_and_checked_again(self):
        self.fake_process(self.browsing._replace(name="odd ) name"))
        p = desktop.read_process(11)
        self.assertEqual((p.name, p.start, p.ticks, p.pages), ("odd ) name", 20, 100000, 8000))
        with patch.object(desktop.os, "pidfd_open", return_value=99), patch.object(desktop.os, "close"):
            self.fake_process(p._replace(start=21))
            with self.assertRaises(ProcessLookupError):
                desktop.interrupt(p, {})
            self.kill.assert_not_called()
            desktop.interrupt(desktop.read_process(11), {})
            self.kill.assert_called_once_with(99, signal.SIGKILL)
            self.run.assert_not_called()

    def test_only_numbered_build_accounts_with_a_helper_are_eligible(self):
        passwd = self.proc / "passwd"
        passwd.write_text("nixbld1:x:30001:100::/:\nnixbld2:x:0:100::/:\nnixbldfake:x:900:100::/:\n")
        helper = self.proc / "helper"
        with patch.object(desktop, "Path", return_value=passwd), patch.object(desktop, "WORKER", helper):
            self.assertEqual(desktop.builders(), {})
            helper.touch()
            self.assertEqual(desktop.builders(), self.workers)

    def test_worker_uses_only_the_build_account_and_fixed_helper(self):
        with patch.object(desktop, "WORKER", self.proc):
            desktop.interrupt(self.compiling, self.workers)
        self.run.assert_called_once_with(["/run/wrappers/bin/sudo", "-n", "-u", "nixbld1", "--",
                                          str(self.proc), "12", "50"], check=True)
        self.kill.assert_not_called()

    def test_helper_checks_uid_cgroup_and_start_time(self):
        path = self.fake_process(self.compiling)
        self.enterContext(patch.object(worker, "Path", return_value=self.proc))
        self.enterContext(patch.object(worker.os, "pidfd_open", return_value=98))
        self.enterContext(patch.object(worker.os, "close"))
        uid = self.enterContext(patch.object(worker.os, "getuid", return_value=0))
        self.assertFalse(worker.interrupt(12, 50))
        uid.return_value = 30001
        with patch.object(Path, "stat") as stat:
            stat.return_value.st_uid = 30002
            self.assertFalse(worker.interrupt(12, 50))
            stat.return_value.st_uid = 30001
            self.assertFalse(worker.interrupt(12, 51))
            (path / "cgroup").write_text("0::/system.slice/other.service\n")
            self.assertFalse(worker.interrupt(12, 50))
            self.kill.assert_not_called()
            (path / "cgroup").write_text("0::/system.slice/nix-daemon.service\n")
            self.assertTrue(worker.interrupt(12, 50))
            self.kill.assert_called_once_with(98, signal.SIGKILL)

    def test_dry_run_never_calls_the_helper(self):
        self.enterContext(patch.dict(desktop.os.environ, XDG_RUNTIME_DIR=str(self.proc)))
        self.enterContext(patch.object(desktop.os, "getuid", return_value=1000))
        self.enterContext(patch.object(desktop.sys, "argv", ["emergency-interrupt", "memory", "--dry-run"]))
        self.enterContext(patch.object(desktop, "builders", return_value=self.workers))
        self.enterContext(patch.object(desktop, "select", return_value=self.compiling))
        with patch("builtins.print") as output:
            desktop.main()
            output.assert_called_once_with("Would force-stop rustc (PID 12, memory)")
        self.run.assert_not_called()
        self.kill.assert_not_called()


if __name__ == "__main__":
    unittest.main()
