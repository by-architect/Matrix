"""Run the Proton policy, CLI and NixOS wiring without a real radio or vault."""
import base64
import importlib.util
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "matrix/system/security-manager"
NAME = "key-wireguard-proton-main_free"
KEY = base64.b64encode(b"s" * 32).decode()
PUB = base64.b64encode(b"p" * 32).decode()
ITEM = {"key": KEY, "pub": PUB, "host": "192.0.2.1", "port": "4321"}
SUFFIX = "-network_trusted_wifi.json"


class Proton(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        spec = importlib.util.spec_from_file_location("proton", SRC / "proton.py")
        self.vpn = v = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(v)
        v.STORE = self.root / "store"
        v.STORE.mkdir()
        v.RUN = self.root
        v.ACTIVE = self.root / "active.conf"
        v.LINK = self.root / "link"
        v.PROFILE = self.root / "saved.conf"
        v.STATE = self.root / "state.json"
        v.VAULT = self.root / "vault.json"
        v.VAULT.write_text(json.dumps({"items": {NAME: ITEM}}))
        self.commands = []
        self.radio = "wlan0:wifi:connected:abc\n"
        self.network = "infrastructure\nExample Cafe\nwpa-psk\n"
        self.stamp = 0
        self.route = "dev wg-proton src 10.2.0.2"
        v.run = self.run_command

    def run_command(self, *args, data=None):
        self.commands.append(args)
        if args[0] == "nmcli":
            return self.radio if "device" in args else self.network
        if args[0] == "nft":
            self.rules = data
        elif args[:2] == ("wg-quick", "up"):
            self.vpn.LINK.touch()
        elif args[:2] == ("wg-quick", "down"):
            self.vpn.LINK.unlink()
        elif args[0] == "wg":
            return f"{PUB}\t{self.stamp}"
        elif args[:4] == ("ip", "-4", "route", "get"):
            return self.route
        elif args[0] != "ip":
            self.fail("Unexpected command")
        return ""

    def act(self, action="check"):
        self.vpn.reconcile(action, NAME, self.root, SUFFIX, ["phone"])
        if self.vpn.STATE.exists():
            return json.loads(self.vpn.STATE.read_text())["state"]

    def test_guard_is_installed_without_a_network_or_credentials(self):
        self.vpn.VAULT.unlink()
        self.act("guard")
        self.assertEqual(self.commands, [("nft", "-f", "-")])
        for rule in ("table inet", "hook output", "hook forward", 'oifname "wl*" drop',
                     "udp sport 68 udp dport 67", "meta mark 52176", "timeout 25s"):
            self.assertIn(rule, self.rules)
        self.assertNotIn("elements =", self.rules)
        self.assertEqual(self.act("refresh"), "missing")
        self.assertFalse(self.vpn.LINK.exists())
        self.assertNotIn("elements =", self.rules)

    def test_automatic_tunnel_disconnect_and_reconnect(self):
        self.assertEqual(self.act("refresh"), "connecting")
        programs = [c[0] for c in self.commands]
        self.assertLess(programs.index("nft"), programs.index("wg-quick"))
        self.assertNotIn(KEY, str(self.commands) + self.vpn.STATE.read_text())
        self.assertEqual(self.vpn.PROFILE.stat().st_mode & 0o777, 0o600)
        self.vpn.VAULT.unlink()
        self.stamp = int(time.time())
        self.assertEqual(self.act(), "on")
        self.route = "dev wlan0 src 192.0.2.8"
        self.assertEqual(self.act(), "connecting")
        self.route = "dev wg-proton src 10.2.0.2"
        self.stamp -= 200
        self.assertEqual(self.act(), "connecting")
        self.assertEqual(self.act("disconnect"), "blocked")
        self.assertEqual(self.act(), "blocked")
        self.assertNotIn("elements =", self.rules)
        self.assertFalse(self.vpn.LINK.exists())
        self.act("reset")
        self.assertEqual(self.act(), "connecting")
        self.assertEqual(self.act("refresh"), "connecting")
        self.assertTrue(self.vpn.LINK.exists())

    def test_autoconnect_off_restores_direct_wifi_across_a_reboot(self):
        self.assertEqual(self.act("refresh"), "connecting")
        self.assertEqual(self.act("autoconnect-off"), "off")
        self.assertFalse(self.vpn.LINK.exists())
        self.assertFalse(json.loads(self.vpn.STATE.read_text())["autoconnect"])
        self.assertTrue(self.rules.endswith("delete table inet matrix_proton\n"))
        self.assertEqual(self.commands[-2][:2], ("wg-quick", "down"))
        self.commands.clear()
        self.act("reset")
        self.assertEqual(self.act(), "off")
        self.assertEqual(self.commands, [])
        self.act("remove")
        self.act("guard")
        self.assertEqual(self.act("refresh"), "off")
        self.assertEqual(self.act(), "off")
        self.assertFalse(self.vpn.LINK.exists())
        self.assertNotIn("hook output", self.rules)
        self.assertEqual(self.act("autoconnect-on"), "connecting")
        self.assertIn("hook output", self.rules)
        self.assertTrue(json.loads(self.vpn.STATE.read_text())["autoconnect"])
        self.assertFalse((self.vpn.RUN / "direct").exists())

    def test_autoconnect_does_not_override_a_manual_tunnel(self):
        self.act("refresh")
        self.act("connect")
        self.assertEqual(self.act("autoconnect-off"), "connecting")
        self.assertIn("hook output", self.rules)
        self.assertEqual(self.act("disconnect"), "off")
        self.assertNotIn("hook output", self.rules)
        self.assertEqual(self.act("connect"), "connecting")
        self.assertIn("hook output", self.rules)
        self.assertFalse((self.vpn.RUN / "direct").exists())
        self.assertEqual(self.act("disconnect"), "off")
        self.assertEqual(self.act("autoconnect-on"), "connecting")
        self.assertEqual(self.act("disconnect"), "blocked")
        self.assertEqual(self.act("autoconnect-on"), "connecting")

    def test_restore_host_default_and_respect_trust_when_enabling(self):
        with patch.dict(os.environ, MATRIX_PROTON_AUTOCONNECT="off"):
            self.assertEqual(self.act("refresh"), "off")
            self.assertEqual(self.act("autoconnect-on"), "connecting")
            self.assertEqual(self.act("autoconnect-default"), "off")
            self.assertFalse((self.vpn.STORE / "autoconnect").exists())
        self.network = "infrastructure\nPhone-hotspot\nsae\n"
        self.assertEqual(self.act("autoconnect-on"), "off")
        self.assertIn('elements = { "wlan0" }', self.rules)
        self.network = "infrastructure\nCafe\nnone\n"
        self.assertEqual(self.act(), "connecting")

    def test_missing_profile_can_still_be_disabled(self):
        self.vpn.VAULT.unlink()
        self.assertEqual(self.act("refresh"), "missing")
        self.assertEqual(self.act("autoconnect-off"), "off")
        self.assertNotIn("hook output", self.rules)
        self.assertEqual(self.act("autoconnect-on"), "missing")
        self.assertIn("hook output", self.rules)

    def test_synced_trust_and_secure_hotspots(self):
        def mark(machine, stamp, trust):
            (self.root / (machine + SUFFIX)).write_text(json.dumps({
                "Example Cafe": {"at": stamp, "trusted": trust}}))
        mark("workstation", "2026-02-01", True)
        self.assertEqual(self.act("refresh"), "off")
        self.assertIn('elements = { "wlan0" }', self.rules)
        mark("server", "2026-03-01", False)
        self.assertEqual(self.act(), "connecting")
        self.assertNotIn("elements =", self.rules)
        mark("server", "2026-04-01", True)
        self.assertEqual(self.act(), "off")
        self.network = "infrastructure\nExample Cafe\nnone\n"
        self.assertEqual(self.act(), "connecting")
        self.network = "infrastructure\nPhone-hotspot\nsae\n"
        self.assertEqual(self.act(), "off")
        self.network = "infrastructure\nPhone-hotspot\n\n"
        self.assertEqual(self.act(), "connecting")

    def test_manual_and_non_wifi_connections(self):
        self.radio = "enp1s0:ethernet:connected:def\nwwan0:gsm:connected:abc\n"
        self.assertEqual(self.act("refresh"), "off")
        self.assertNotIn('oifname "en*" drop', self.rules)
        self.assertEqual(self.act("connect"), "connecting")
        self.assertEqual(self.act(), "connecting")
        self.assertEqual(self.act("disconnect"), "off")
        self.vpn.PROFILE.unlink()
        self.vpn.VAULT.unlink()
        with self.assertRaises(ValueError):
            self.act("connect")
        self.assertEqual(self.act(), "off")

    def test_profile_normalization_rotation_and_removal(self):
        config = (f"[Interface]\nPrivateKey={KEY}\nAddress=10.2.0.2/32\nDNS=10.2.0.1\n"
                  f"PreUp=arbitrary-command\n[Peer]\nPublicKey={PUB}\nEndpoint=192.0.2.1:4321\n")
        self.vpn.VAULT.write_text(json.dumps({"items": {"wireguard-proton-main-free": {"notes": config}}}))
        self.assertEqual(self.act("refresh"), "connecting")
        saved = self.vpn.PROFILE.read_text()
        self.assertEqual(saved, self.vpn.profile(ITEM))
        self.assertNotIn("PreUp", saved)
        self.assertIn("AllowedIPs = 0.0.0.0/0", saved)
        self.vpn.VAULT.write_text(json.dumps({"items": {NAME: dict(ITEM, host="192.0.2.9")}}))
        self.assertEqual(self.act("refresh"), "connecting")
        self.assertIn("192.0.2.9", self.vpn.ACTIVE.read_text())
        self.vpn.VAULT.write_text(json.dumps({"items": {NAME: dict(ITEM, host="bad\nPreUp=bad")}}))
        self.assertEqual(self.act("refresh"), "missing")
        self.assertFalse(self.vpn.LINK.exists())
        self.assertFalse(self.vpn.PROFILE.exists())
        self.assertFalse(self.vpn.ACTIVE.exists())

    def test_bad_profile_explains_the_field_without_disclosing_values(self):
        for item, issue in [
            ({"_duplicates": 2}, "More than one"),
            (dict(ITEM, _archived=True), "archived"),
            (dict(ITEM, host="private.example.invalid"), "numeric IPv4"),
            (dict(ITEM, port="bad"), "port"),
            (dict(ITEM, key="bad"), "private key"),
            (dict(ITEM, pub="bad"), "server public key"),
            (dict(ITEM, dns="bad"), "DNS"),
            ({"notes": "[Interface]\nprivate.example.invalid\n"}, "Invalid WireGuard configuration"),
        ]:
            with self.subTest(issue=issue):
                self.vpn.VAULT.write_text(json.dumps({"items": {NAME: item}}))
                self.assertEqual(self.act("refresh"), "missing")
                self.assertEqual(self.act(), "missing")
                state = self.vpn.STATE.read_text()
                self.assertIn(issue, json.loads(state)["profileError"])
                self.assertNotIn("private.example.invalid", state)
                self.assertNotIn(KEY, state)
                self.assertNotIn(PUB, state)
                self.assertFalse(self.vpn.LINK.exists())
                self.assertIn('oifname "wl*" drop', self.rules)
        self.assertEqual(self.act("autoconnect-off"), "off")
        fixed = dict(ITEM, key=KEY + "\n", pub=" " + PUB, host=ITEM["host"] + " ")
        self.vpn.VAULT.write_text(json.dumps({"items": {NAME: fixed}}))
        self.assertEqual(self.act("autoconnect-on"), "connecting")
        self.assertEqual(self.vpn.PROFILE.read_text(), self.vpn.profile(ITEM))
        self.assertNotIn("profileError", json.loads(self.vpn.STATE.read_text()))

    def test_removing_the_policy_cleans_up(self):
        self.act("refresh")
        self.act("remove")
        self.assertFalse(self.vpn.LINK.exists())
        self.assertFalse(self.vpn.STATE.exists())
        self.assertTrue(self.rules.endswith("delete table inet matrix_proton\n"))

    def test_cli_switches_and_status(self):
        script = subprocess.check_output(["nix-instantiate", "--eval", "--raw", "--store", "dummy://",
            "-E", """import ./matrix/system/security-manager/proton-cli.nix {
                pkgs = {}; lib = {}; help = {}; openvpn = ""; printer.mkApp = app: app.text;
            }"""], cwd=ROOT, text=True)
        cli = """set -eu
help_wanted() { return 1; }
warn() { echo "$@"; }
systemctl() { echo "$@"; }
OPENVPN=
STATE=state.json
""" + script
        def call(*args):
            return subprocess.check_output(["bash", "-c", cli, "matrix-proton", *args],
                                           cwd=self.root, text=True)
        self.act("refresh")
        self.assertTrue(json.loads(call("status", "--json"))["proton"])
        self.assertIn("Auto-connect  on", call("autoconnect"))
        for choice in ("on", "off", "default"):
            self.assertIn(f"start matrix-proton-autoconnect-{choice}.service", call("autoconnect", choice))
        self.act("autoconnect-off")
        self.assertFalse(json.loads(call("status", "--json"))["autoconnect"])
        self.assertIn("Auto-connect  off", call("status"))
        self.assertIn("start matrix-proton-connect.service", call("connect"))
        self.assertIn("start matrix-proton-disconnect.service", call("down"))
        self.vpn.VAULT.write_text(json.dumps({"items": {NAME: dict(ITEM, host="invalid")}}))
        self.act("refresh")
        self.assertIn("numeric IPv4", call("status"))
        self.assertNotIn("autoconnect off", call("status"))
        self.act("autoconnect-on")
        self.assertIn("autoconnect off", call("status"))

    def test_nixos_wiring(self):
        fixture = self.root / "fixture.json"
        runpy.run_path(str(ROOT / "tests/sample_vault.py"))["write_sample_vault"](fixture, {
            "host-sample": {"user": "tester", "ip": "192.0.2.10", "sshPort": 22},
            "key-wireguard-proton-sample": ITEM,
        })
        result = subprocess.check_output(["nix-instantiate", "--eval", "--strict", "--json", "-E", """
          let
            host = modules: (import <nixpkgs/nixos/lib/eval-config.nix> {
              modules = [ ./matrix/system/security-manager {
                networking.hostName = "sample";
                networking.networkmanager.enable = true;
                system.stateVersion = "26.05";
              } ] ++ modules;
            }).config;
            active = host [ ./matrix/system/openvpn ];
            legacy = host [ { services.security-manager.protonProfile = "key-example"; } ];
            disabled = host [ { services.security-manager.proton-key-vault = null; } ];
            pkgs = import <nixpkgs> {};
            raw = import ./matrix/system/security-manager/proton.nix {
              config = active;
              lib = pkgs.lib;
              pkgs = pkgs // { writeShellScript = _: text: text; };
            };
          in {
            profile = active.services.security-manager.proton-key-vault;
            previous = legacy.services.security-manager.proton-key-vault;
            worker = raw.config.content.systemd.services.matrix-proton-refresh.serviceConfig.ExecStart;
            auto = active.services.security-manager.protonAutoConnect;
            off = (host [{ services.security-manager.protonAutoConnect = false; }]).services.security-manager.protonAutoConnect;
            toggle = active.systemd.services.matrix-proton-autoconnect-off.serviceConfig.ExecStart;
            condition = active.systemd.services.matrix-proton-check.unitConfig.ConditionPathExists;
            polkit = active.security.polkit.extraConfig;
            guard = active.systemd.units."matrix-proton-guard.service".requiredBy;
            order = active.systemd.services.matrix-proton-guard.before;
            hooks = map (h: h.type) active.networking.networkmanager.dispatcherScripts;
            cli = active.services.security-manager.package.drvPath;
            disabled = disabled.systemd.services ? matrix-proton-guard;
          }"""], cwd=ROOT, env=dict(os.environ, MATRIX_VAULT_FILE=str(fixture)))
        data = json.loads(result)
        self.assertEqual(data["profile"], "key-wireguard-proton-sample")
        self.assertEqual(data["previous"], "key-example")
        self.assertIn(data["profile"], data["worker"])
        self.assertNotIn(KEY, data["worker"])
        self.assertTrue(data["auto"])
        self.assertFalse(data["off"])
        self.assertTrue(data["toggle"].endswith(" autoconnect-off"))
        self.assertEqual(data["condition"], "!/run/matrix-proton/direct")
        self.assertIn("autoconnect-(on|off|default)", data["polkit"])
        self.assertIn("NetworkManager.service", data["guard"])
        self.assertIn("NetworkManager.service", data["order"])
        self.assertEqual(data["hooks"], ["pre-up", "pre-down", "basic"])
        self.assertFalse(data["disabled"])


if __name__ == "__main__":
    unittest.main()
