"""`matrix security shield` with a made-up journal: the real script, offline."""
import json
import os
from pathlib import Path
import subprocess as sp
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]


def evaluate(expression):
    return sp.run(["nix", "eval", "--impure", "--raw", "--store", "dummy://",
                   "--extra-experimental-features", "nix-command", "--expr", expression],
                  cwd=ROOT, check=True, capture_output=True, text=True).stdout


SCRIPT = "\n".join([
    "set -euo pipefail",
    "C_RESET= C_BOLD= C_DIM= C_ACCENT= C_SUCCESS= C_ERROR= C_WARNING= C_MUTED= C_INFO= C_HEADING=",
    "MATRIX_HELP_SPEC='{}' CURRENT_HOST=example SHIELD_JSON=shield LOGIN_LOG_FILE= VPN_CLI= TOR_CLI= SECURITY_OPEN_FILE=open",
    "readlink() { echo /system/now; }",
    evaluate("import ./matrix/helpers/printer-helper-lib.nix {}"),
    # The kernel's lines for the firewall, tailscaled's for the tailnet's rules, sshd's for the logins.
    """journalctl() {
         case "$*" in
           *"refused connection"*) cat knocks; [ -s knocks ] ;;
           *tailscaled*) cat drops; [ -s drops ] ;;
           *sshd*) cat logins ;;
           *) echo readable ;;
         esac
       }""",
    evaluate("import ./matrix/system/security-manager/security-manager-script.nix {}"),
])


def entry(message, ago):
    return json.dumps({"MESSAGE": message, "__REALTIME_TIMESTAMP": str(int((time.time() - ago) * 1e6))}) + "\n"


def refused(ip, port, card, ago):
    return entry(f"refused connection: IN={card} OUT= MAC=aa:bb SRC={ip} DST=192.0.2.1 LEN=60 TOS=0x00 PREC=0x00 "
                 f"TTL=50 ID=4242 DF PROTO=TCP SPT=40000 DPT={port} WINDOW=64240 RES=0x00 SYN URGP=0 ", ago)


class MatrixSecurity(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.folder = Path(directory.name)
        (self.folder / "shield").write_text(json.dumps({"firewall": {"logRefused": True}}))
        for name in ("knocks", "drops", "logins"):
            (self.folder / name).write_text("")

    def shield(self, *args):
        return sp.run(["bash", "-c", SCRIPT, "security-manager", "shield", *args], cwd=self.folder,
                      check=True, capture_output=True, text=True, env=os.environ | {"HOME": str(self.folder)}).stdout

    def test_knocks_are_grouped_by_who_knocked(self):
        (self.folder / "knocks").write_text(
            refused("203.0.113.9", 23, "wlan0", 50) + refused("203.0.113.9", 22, "wlan0", 40)
            + refused("203.0.113.9", 22, "wlan0", 30) + refused("100.64.0.14", 2422, "tailscale0", 20)
            + refused("192.168.1.89", 445, "wlan0", 10) + entry("refused connection: cut off", 5))
        answer = json.loads(self.shield("knock", "--json"))
        self.assertTrue(answer["logged"])
        self.assertEqual([(s["ip"], s["class"], s["via"], s["count"]) for s in answer["sources"]], [
            ("192.168.1.89", "lan", ["wlan0"], 1),
            ("100.64.0.14", "tailnet", ["tailscale0"], 1),
            ("203.0.113.9", "outside", ["wlan0"], 3),
        ])
        self.assertEqual(answer["sources"][2]["ports"], [
            {"proto": "tcp", "port": 22, "count": 2}, {"proto": "tcp", "port": 23, "count": 1}])
        self.assertIn("tcp 22 x2, tcp 23", self.shield("knock"))

    def test_who_the_tailnets_rules_keep_out_counts_too(self):
        # They are dropped before the firewall sees them.
        (self.folder / "drops").write_text(
            entry("Drop: TCP{100.64.0.14:40000 > 100.64.0.11:2422} 60 no rules matched", 30)
            + entry("2026/12/28 14:02:11 Drop: UDP{[fd7a:115c:a1e0::14]:5353 > [fd7a:115c:a1e0::11]:53} 80 no rules matched", 20)
            + entry("Drop: ICMPv4{100.64.0.14:0 > 100.64.0.11:0} 84 no rules matched", 10))
        (self.folder / "knocks").write_text(refused("100.64.0.14", 22, "tailscale0", 40))
        found = [(s["ip"], s["class"], s["via"], [(p["proto"], p["port"]) for p in s["ports"]]) for s in json.loads(self.shield("knock", "--json"))["sources"]]
        self.assertEqual(found, [
            ("fd7a:115c:a1e0::14", "tailnet", ["tailscale0"], [("udp", 53)]),
            ("100.64.0.14", "tailnet", ["tailscale0"], [("tcp", 22), ("tcp", 2422)]),
        ])

    def test_a_quiet_firewall_and_one_that_logs_nothing(self):
        self.assertEqual(json.loads(self.shield("knock", "--json"))["sources"], [])
        self.assertIn("nobody knocked", self.shield("knock"))
        (self.folder / "shield").write_text(json.dumps({"firewall": {}}))
        self.assertFalse(json.loads(self.shield("knock", "--json"))["logged"])
        self.assertIn("does not log what it refuses", self.shield("knock"))

    def test_packages_without_a_fix_worst_first(self):
        never = json.loads(self.shield("packages", "--json"))
        self.assertEqual((never["checked"], never["run"], never["packages"]), (None, None, []))
        self.assertIn("not checked yet", self.shield("packages"))

        def problem(name, cve, score, since, held=False):
            return {"name": name, "version": "1.0", "cve": cve, "score": score, "text": "words", "since": since, "held": held}
        systems = {
            "/system/old": {"checked": 900, "problems": [problem("gone", "CVE-2026-1000", 9.9, 1)]},
            "/system/now": {"checked": 800, "problems": [
                problem("small", "CVE-2026-1001", None, 700), problem("big", "CVE-2026-1002", 5.0, 600),
                problem("big", "CVE-2026-1003", 9.8, 650), problem("held", "CVE-2026-1004", 7.0, 500, True)]},
        }
        (self.folder / "open").write_text(json.dumps({"systems": systems}))
        answer = json.loads(self.shield("packages", "--json"))
        self.assertEqual((answer["checked"], answer["current"]), (800, True))
        self.assertEqual([(p["name"], p["score"], p["held"], p["since"], [x["cve"] for x in p["problems"]]) for p in answer["packages"]], [
            ("big", 9.8, False, 600, ["CVE-2026-1003", "CVE-2026-1002"]),
            ("held", 7, True, 500, ["CVE-2026-1004"]),
            ("small", 0, False, 700, ["CVE-2026-1001"])])
        # Before the first check of a new system, the newest list there is.
        del systems["/system/now"]
        (self.folder / "open").write_text(json.dumps({"systems": systems}))
        answer = json.loads(self.shield("packages", "--json"))
        self.assertEqual((answer["current"], [p["name"] for p in answer["packages"]]), (False, ["gone"]))

    def test_a_failed_security_update_says_why(self):
        builds = self.folder / ".local/state/matrix/builds"
        builds.mkdir(parents=True)
        for name, status, end in [("1", 0, "Waiting for fixes."), ("2", 1, "Save the local changes first.")]:
            (builds / f"security-{name}.log").write_text(f"Checking.\n{end}\n\nmatrix security-update example finished (exit {status})\n")
            (builds / f"security-{name}.log.status").write_text(f"{status}\n")
        run = json.loads(self.shield("packages", "--json"))["run"]
        self.assertEqual((run["ok"], run["why"]), (False, "Save the local changes first."))
        self.assertIn("Save the local changes first.", self.shield("packages"))
        # One that still runs has no status, and the one before it counts.
        (builds / "security-3.log").write_text("Checking.\n")
        self.assertFalse(json.loads(self.shield("packages", "--json"))["run"]["ok"])
        (builds / "security-3.log.status").write_text("0\n")
        self.assertTrue(json.loads(self.shield("packages", "--json"))["run"]["ok"])

    def test_logins_still_know_where_they_come_from(self):
        (self.folder / "logins").write_text(
            entry("Accepted publickey for sam from 100.64.0.12 port 5 ssh2: ED25519 SHA256:x", 9)
            + entry("Connection closed by authenticating user sam 192.168.1.7 port 6 [preauth]", 8)
            + entry("Invalid user admin from 203.0.113.9 port 7", 7))
        found = {s["ip"]: (s["class"], s["accepted"], s["failed"], s["invalid"]) for s in json.loads(self.shield("login", "--json"))["sources"]}
        self.assertEqual(found, {"100.64.0.12": ("tailnet", 1, 0, 0), "192.168.1.7": ("lan", 0, 1, 0), "203.0.113.9": ("outside", 0, 0, 1)})


if __name__ == "__main__":
    unittest.main()
