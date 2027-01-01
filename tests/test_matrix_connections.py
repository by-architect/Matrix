"""Desktop connection controls with local stand-ins for system tools."""
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import sys
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "matrix/system/matrix/connections.py"
spec = importlib.util.spec_from_file_location("connections", SCRIPT)
c = importlib.util.module_from_spec(spec)
spec.loader.exec_module(c)
ADDR = "00:11:22:33:44:55"
NAME = r"Office:2\5"
WIFI = f"{ADDR}:yes:45:WPA2:{NAME}\n00:11:22:33:44:66:no:90:WPA2:{NAME}\n00:11:22:33:44:77:no:91:--:Open\n"


class Connections(unittest.TestCase):
    def test_wifi_preserves_names_and_prefers_active_ap(self):
        rows = c.wifi_rows(WIFI + "bad\n00:11:22:33:44:88:no:2:WPA3:\n")
        self.assertEqual([r["name"] for r in rows], [NAME, "Open"])
        self.assertEqual(rows[0]["id"], ADDR)
        self.assertTrue(rows[0]["locked"])
        self.assertFalse(rows[1]["locked"])

    def test_no_hardware(self):
        with patch.object(c, "run", return_value=None):
            self.assertEqual(c.snapshot(), dict.fromkeys((*c.KINDS, "tailscale")))
            with self.assertRaises(c.Unavailable):
                c.toggle("bluetooth")

    def test_scan_and_password_prompt(self):
        with patch.object(c, "run", return_value=WIFI) as run:
            c.scan("wifi")
            self.assertEqual(run.call_args.args[-2:], ("--rescan", "yes"))
            run.side_effect = [None, WIFI, ""]
            self.assertTrue(c.select("wifi", ADDR)["passwordRequired"])
            c.select("wifi", ADDR, "test value")
            self.assertNotIn("test value", run.call_args.args)
            self.assertEqual(run.call_args.kwargs["stdin"], "test value\n")
            self.assertIn("--ask", run.call_args.args)
            with self.assertRaises(c.Unavailable):
                c.select("wifi", "--help")

    def test_bluetooth_auto_power_and_discovery(self):
        with patch.object(c, "run", side_effect=["Powered: no", "ok", "ok"]) as run:
            c.scan("bluetooth")
            self.assertEqual([call.args[-2:] for call in run.call_args_list[1:]], [("power", "on"), ("scan", "on")])
        device = f"Device {ADDR} Test headphones\n"
        with patch.object(c, "run", side_effect=["Powered: yes", device, device, device, "Failed to connect"]) as run:
            rows = c.bluetooth()["items"]
            self.assertEqual(len(rows), 1)
            self.assertTrue(rows[0]["active"])
            with self.assertRaises(c.Unavailable):
                c.select("bluetooth", ADDR)
            self.assertEqual(run.call_args.args[-2:], ("connect", ADDR))

    def test_audio_selection_and_mute(self):
        graph = json.dumps([{"id": 10, "type": "PipeWire:Interface:Node",
                             "info": {"props": {"media.class": "Audio/Source", "node.description": "USB mic"}}}])
        with patch.object(c, "run", side_effect=[graph, "Volume: 0.50 [MUTED]", "id 10, type Node", graph, graph, "", ""]) as run:
            state = c.audio()
            self.assertIsNone(state["speaker"])
            self.assertFalse(state["mic"]["on"])
            self.assertTrue(state["mic"]["items"][0]["active"])
            with self.assertRaises(c.Unavailable):
                c.select("speaker", "10")
            c.select("mic", "10")
            self.assertEqual(run.call_args.args, ("wpctl", "set-default", "10"))
            c.toggle("mic")
            self.assertEqual(run.call_args.args, ("wpctl", "set-mute", "@DEFAULT_AUDIO_SOURCE@", "toggle"))

    def test_tailscale(self):
        for before, action in [("Running", "down"), ("Stopped", "up")]:
            with patch.object(c, "run", side_effect=[json.dumps({"BackendState": before}), ""]) as run:
                c.toggle("tailscale")
                self.assertEqual(run.call_args.args[:2], ("tailscale", action))

    def test_matrix_dispatcher_without_desktop(self):
        dispatcher = subprocess.check_output(["nix-instantiate", "--store", "dummy://", "--eval",
                                              "--strict", "--raw", "-E",
                                              "import ./matrix/system/matrix/matrix-script.nix {}"], cwd=ROOT, text=True)
        env = {"PATH": "/nonexistent", "CONNECTIONS_PYTHON": sys.executable, "CONNECTIONS_SCRIPT": str(SCRIPT)}
        output = subprocess.check_output([shutil.which("bash"), "-ec", "help_wanted() { return 1; }\n" + dispatcher,
                                          "matrix", "connections", "--json"], env=env)
        self.assertEqual(json.loads(output), dict.fromkeys((*c.KINDS, "tailscale")))


if __name__ == "__main__":
    unittest.main()
