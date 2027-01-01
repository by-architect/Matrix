"""Offline tests of the Matrix room using the installed scripts and default rules."""

import asyncio
import json
import os
import runpy
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
from types import ModuleType
import unittest
from unittest.mock import AsyncMock, MagicMock, Mock, patch


ROOT = Path(__file__).resolve().parents[1]
write_sample_vault = runpy.run_path(str(ROOT / "tests/sample_vault.py"))["write_sample_vault"]


def evaluate(expr, vault="/nonexistent"):
    return json.loads(subprocess.check_output(
        ["nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--json", "-E", expr],
        cwd=ROOT, env={**os.environ, "MATRIX_VAULT_FILE": str(vault)}))


def load(name):
    module = ModuleType(name)
    module.__file__ = str(ROOT / "modules/server/synapse" / (name + ".nix"))
    program = evaluate(f"import ./modules/server/synapse/{name}.nix {{ pkgs.writeText = _: text: text; }}")
    exec(compile(program, module.__file__, "exec"), module.__dict__)
    return module


with patch.dict(sys.modules, aiohttp=Mock()), patch.object(sys, "path", sys.path.copy()):
    sys.modules["matrix_client"] = load("matrix-client-lib")
    room = load("matrix-bridge-script")


def bridge_config():
    """Render the service's actual config using sample hosts and the real access rules."""
    with tempfile.TemporaryDirectory() as folder:
        vault = Path(folder) / "hosts.json"
        names = ("mjolnir", "nebuchadnezzar", "logos", "samsung", "osiris")
        write_sample_vault(vault, {
            "host-" + name: dict(user="test", ip=name, sshPort=2222, public=name == "osiris")
            for name in names
        })
        command = evaluate("""
          let
            lib = builtins // {
              mkOption = option: option;
              mkMerge = builtins.foldl' (a: b: a // b) {};
              mkIf = cond: attrs: if cond then attrs else {};
              optionalAttrs = lib.mkIf;
              filterAttrs = keep: attrs: builtins.removeAttrs attrs
                (builtins.filter (n: !(keep n attrs.${n})) (builtins.attrNames attrs));
            };
            pkgs = {
              openssh = "/ssh";
              python3.withPackages = _: "python";
              runCommand = _: _: _: "bridge";
              writeText = _: text: text;
              writeShellScriptBin = _: text: text;
            };
            config.networking.hostName = "mjolnir";
            config.system.nixos.release = "26.05";
            config.services.synapse = {
              admin.username = "owner"; serverName = "test"; dataPath = "/unused"; port = 8008;
              bridges.matrix = (builtins.mapAttrs (_: opt: opt.default or null)
                module.options.services.synapse.bridges.matrix) // { matrixPackage = "/matrix"; password = "test"; };
            };
            module = import ./modules/server/synapse/matrix.nix { inherit config lib pkgs; };
          in module.config.systemd.services.matrix-server-synapse-matrix.serviceConfig.ExecStart
        """, vault)
    return json.JSONDecoder().raw_decode(command.split(" --config ", 1)[1])[0]


DEFAULTS = bridge_config()
LOG = evaluate("(import ./matrix/system/matrix/common-script.nix {}) + (import ./matrix/system/matrix/log-script.nix {})")


def record(service, command, status="success", host="mjolnir", **fields):
    now = int(time.time())
    return dict(host=host, date=str(now), epoch=str(now), service=service,
                command=command, status=status, **fields)


def ssh(message, port=2300):
    return record("systemd", "sshd", log=f"{message} from 192.0.2.1 port {port} ssh2")


def pin(tries):
    return record("android", "password", "fail", host="logos", alert=True,
                  data=f"via=lock-screen user=0 tries={tries}", log=f"Wrong PIN ({tries} in a row)")


class StorageAlerts(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.cfg = DEFAULTS.copy()
        self.state = room.State(":memory:")
        self.addCleanup(self.state.db.close)
        self.bridge = room.Bridge(self.cfg, self.state, None)
        self.bridge.post = AsyncMock()
        self.storage = self.bridge.storage

    @staticmethod
    def disk(percent, mount="/"):
        return dict(mount=mount, device="/dev/example", percent=percent, state="ok",
                    size=100 * 2**30, free=(100 - percent) * 2**30)

    async def check(self, host, *disks):
        with patch.object(room, "capture", AsyncMock(return_value=json.dumps(disks))):
            await self.storage.check(host)

    def test_only_trusted_computers_and_phones_are_checked(self):
        self.assertEqual(self.storage.hosts, {
            name: dict(ip=name, user="test", sshPort=2222, system=system)
            for name, system in (("mjolnir", "nixos"), ("nebuchadnezzar", "nixos"),
                                 ("logos", "android"), ("samsung", "android"))
        })
        self.assertEqual(self.cfg["storageRemindHours"], 6)

    async def test_thresholds_and_escalation_on_each_volume_and_host(self):
        await self.check("mjolnir", self.disk(79))
        self.bridge.post.assert_not_awaited()
        await self.check("mjolnir", self.disk(80), self.disk(90, "/mnt/data & backups"))
        await self.check("nebuchadnezzar", self.disk(94))
        await self.check("mjolnir", self.disk(89))
        await self.check("mjolnir", self.disk(90))
        warning, drive, remote, critical = self.bridge.post.await_args_list
        for message in (warning, drive, remote, critical):
            self.assertTrue(message.args[2])
        self.assertIn("mjolnir · / · Storage warning · 80% used", warning.args[0])
        self.assertIn("20.0 GB free of 100.0 GB", warning.args[0])
        self.assertIn("/mnt/data &amp; backups", drive.args[1])
        self.assertIn("nebuchadnezzar · / · Storage critical · 94% used", remote.args[0])
        self.assertIn("mjolnir · / · Storage critical · 90% used", critical.args[0])
        self.assertNotEqual(warning.args[1].split(">")[0], critical.args[1].split(">")[0])
        self.assertFalse(self.bridge.digest)

    async def test_restarts_missing_readings_reminders_and_recovery(self):
        with patch.object(room.time, "time", return_value=100):
            await self.check("nebuchadnezzar", self.disk(92))
        self.storage = room.Storage(self.bridge)
        with patch.object(room.time, "time", return_value=200):
            await self.check("nebuchadnezzar")
            await self.check("nebuchadnezzar", dict(self.disk(0), state="unreadable"), {}, self.disk(98))
            self.assertEqual(self.bridge.post.await_count, 1)
        with patch.object(room.time, "time", return_value=100 + 6 * 3600):
            await self.check("nebuchadnezzar", self.disk(98))
            self.assertEqual(self.bridge.post.await_count, 2)
            await self.check("nebuchadnezzar", self.disk(84))
            await self.check("nebuchadnezzar", self.disk(60))
            self.assertEqual(self.bridge.post.await_count, 2)
            await self.check("nebuchadnezzar", self.disk(80))
            self.assertEqual(self.bridge.post.await_count, 3)

    async def test_android_internal_storage_and_cards(self):
        output = ("banner\n/storage/emulated/0|f2fs|4096|1000|200|200\n"
                  "/storage/ABCD-1234|exfat|4096|1000|100|100\n"
                  "/storage/EEEE-FFFF|tmpfs|4096|1000|2|2\n"
                  "/storage/1234-5678|exfat|4096|0|0|0\n")
        with patch.object(room, "capture", AsyncMock(return_value=output)) as read:
            for host in ("logos", "samsung"):
                await self.storage.check(host)
                command = read.await_args.args[0]
                self.assertIn("test@" + host, command)
                self.assertIn("-S", command)
                self.assertIn("/storage/emulated/0", command[-1])
        self.assertEqual(self.bridge.post.await_count, 4)
        for i, host in enumerate(("logos", "samsung")):
            internal, card = self.bridge.post.await_args_list[2*i:2*i+2]
            self.assertIn(f"{host} · Internal storage · Storage warning · 80% used", internal.args[0])
            self.assertIn(f"{host} · SD card /storage/ABCD-1234 · Storage critical · 90% used", card.args[0])

    def test_phone_command_reads_internal_storage_once_and_each_card(self):
        with tempfile.TemporaryDirectory() as directory:
            storage = Path(directory) / "storage"
            for name in ("emulated/0", "self", "ABCD-1234", "other card"):
                (storage / name).mkdir(parents=True)
            (storage / "self/primary").symlink_to(storage / "emulated/0")
            command = room.PHONE_STORAGE.replace("/storage/", "./storage/")
            output = subprocess.check_output(["bash", "-c", command], cwd=directory, text=True)
        rows = [line.split("|") for line in output.splitlines()]
        self.assertCountEqual([row[0] for row in rows],
                              ["./storage/emulated/0", "./storage/ABCD-1234", "./storage/other card"])
        self.assertTrue(all(len(row) == 6 and int(row[2]) > 0 for row in rows))

    async def test_unavailable_readings_keep_the_computers_own_warnings(self):
        with patch.object(room, "capture", AsyncMock(return_value="")):
            await self.storage.check("nebuchadnezzar")
        self.bridge.ingest(record("storage-watch", "disk", "warn", host="nebuchadnezzar",
                                  name="/", data="used=91%"))
        self.assertTrue(self.bridge.queue.get_nowait()[2].important)
        await self.check("mjolnir", self.disk(81), dict(self.disk(0, "/mnt"), state="unreadable"))
        self.bridge.ingest(record("storage-watch", "disk", "warn", name="/mnt", data="used=94%"))
        self.assertTrue(self.bridge.queue.get_nowait()[2].important)

    async def test_duplicate_logs_are_filtered_but_disk_faults_are_preserved(self):
        await self.check("mjolnir", self.disk(89))
        self.bridge.post.reset_mock()
        self.bridge.ingest(record("storage-watch", "disk", "warn", name="/", data="used=91%"))
        self.assertTrue(self.bridge.queue.empty())
        self.bridge.ingest(record("storage-watch", "disk", "warn", name="/", log="unreadable"))
        self.bridge.ingest(record("storage-watch", "disk", "fail", name="/var",
                                  data="used=32% inodes=96%", log="96% of inodes used"))
        self.assertEqual(self.bridge.queue.qsize(), 2)
        self.bridge.post.side_effect = [RuntimeError("offline"), None]
        with self.assertRaisesRegex(RuntimeError, "offline"):
            await self.check("mjolnir", self.disk(92))
        await self.check("mjolnir", self.disk(92))
        self.assertEqual(self.bridge.post.await_count, 2)


class MatrixRoom(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.cfg = DEFAULTS.copy()
        self.state = room.State(":memory:")
        self.addCleanup(self.state.db.close)
        self.state.set("room_id", "!alerts:test")
        self.session = MagicMock()
        response = self.session.put.return_value.__aenter__.return_value
        response.status = 200
        response.json = AsyncMock(return_value={"event_id": "$event"})
        self.bot = room.Bot(self.session, "https://example.invalid", "@matrix:test", None)
        self.bridge = room.Bridge(self.cfg, self.state, self.bot)
        self.news = room.SecurityNews(self.bridge)

    async def test_stable_release_warns_in_matrix_once_even_if_already_released(self):
        def rss(*titles):
            items = "".join(f"<item><title>{title}</title></item>" for title in titles)
            return f"<rss><channel>{items}</channel></rss>"

        await self.news.releases(rss("NixOS 26.05 released", "NixOS 26.11 beta", "Nix 27.05 released"))
        self.session.put.assert_not_called()
        stable = rss("NixOS 26.11 released", "NixOS 26.05 released", "NixOS 27.05 release candidate")
        await self.news.releases(stable)
        await room.SecurityNews(self.bridge).releases(stable)
        self.session.put.assert_called_once()
        call = self.session.put.call_args
        self.assertIn("rooms/%21alerts%3Atest/", call.args[0])
        notice = call.kwargs["json"]
        for word in ["26.11", "26.05", "manual", "https://nixos.org/blog/announcements/2026/nixos-2611/"]:
            self.assertIn(word, notice["body"])
        self.assertEqual(notice["m.mentions"]["user_ids"], self.cfg["owners"])
        await self.news.releases(rss("NixOS 27.05 released"))
        self.assertEqual(self.session.put.call_count, 2)

    async def test_general_advisories_are_one_line_in_a_separate_private_room(self):
        self.bot._request = AsyncMock(return_value={"room_id": "!news:test"})
        old = dict(ghsa_id="GHSA-aaaa-bbbb-cccc", cve_id="CVE-2025-1111", summary="Old",
                   type="reviewed", severity="high", published_at="2025-01-01T00:00:00Z")
        new = dict(old, ghsa_id="GHSA-dddd-eeee-ffff", cve_id="CVE-2026-2222",
                   published_at="2026-01-01T00:00:00Z", html_url="https://untrusted.invalid",
                   summary="Browser <bug>\ncan leak files. https://untrusted.invalid " + "text " * 80)
        high = json.dumps([old, new, dict(new, withdrawn_at="2026-01-02", cve_id="CVE-2026-3333"),
                           dict(new, severity="low", cve_id="CVE-2026-4444")])
        await self.news.news("high", high)
        restarted = room.SecurityNews(self.bridge)
        await restarted.news("high", high)
        self.bot._request.assert_awaited_once()
        request = self.bot._request.await_args
        self.assertEqual(request.args, ("POST", "createRoom"))
        create = request.kwargs["json_body"]
        self.assertEqual((create["name"], create["preset"], create["invite"]),
                         ("Security", "private_chat", self.cfg["owners"]))
        self.assertEqual(self.state.get("room_id"), "!alerts:test")
        self.session.put.assert_called_once()
        call = self.session.put.call_args
        self.assertIn("rooms/%21news%3Atest/", call.args[0])
        message = call.kwargs["json"]
        self.assertEqual(len(message["body"].splitlines()), 1)
        self.assertLess(len(message["body"]), 320)
        self.assertIn("Browser &lt;bug&gt; can leak", message["formatted_body"])
        self.assertNotIn("untrusted", str(message))
        self.assertIn("High · CVE-2026-2222", message["body"])
        self.assertIn("https://github.com/advisories/GHSA-dddd-eeee-ffff", message["body"])
        critical = dict(new, ghsa_id="GHSA-1111-2222-3333", severity="critical", cve_id=None)
        await restarted.news("critical", json.dumps([critical]))
        self.assertIn("Critical · GHSA-1111-2222-3333", self.session.put.call_args.kwargs["json"]["body"])
        await restarted.news("critical", json.dumps([dict(critical, cve_id="CVE-2026-5555")]))
        self.assertEqual(self.session.put.call_count, 2)

    async def test_known_attacks_only_send_new_reports_and_retry_failed_delivery(self):
        self.state.set("security_room_id", "!news:test")
        first = dict(cveID="CVE-2025-1111", shortDescription="An attack.", dateAdded="2025-01-01")
        second = dict(first, cveID="CVE-2026-2222", dateAdded="2026-01-01",
                      shortDescription="Example contains a permissions vulnerability in the viewer "
                                       "that could allow a local user to read private files due to a bug.")
        catalog = json.dumps(dict(count=2, vulnerabilities=[second, first]))
        self.bot.post = AsyncMock(side_effect=[RuntimeError("offline"), "ok", "ok"])
        with self.assertRaises(RuntimeError):
            await self.news.news("attacks", catalog)
        await room.SecurityNews(self.bridge).news("attacks", catalog)
        await self.news.news("attacks", catalog)
        self.assertEqual(self.bot.post.await_count, 2)
        args = self.bot.post.await_args.args
        self.assertEqual(args[0], "!news:test")
        self.assertIn("A flaw in Example could allow a local user to read private files.", args[1])
        self.assertIn("https://www.cve.org/CVERecord?id=CVE-2026-2222", args[1])
        self.assertEqual(args[-1], self.cfg["owners"])
        third = dict(first, cveID="CVE-2026-3333", dateAdded=second["dateAdded"])
        await self.news.news("attacks", json.dumps(dict(count=3, vulnerabilities=[third, second, first])))
        self.assertEqual(self.bot.post.await_count, 3)
        self.assertIn("CVE-2026-3333", self.bot.post.await_args.args[1])

    async def test_update_reader_limits_public_host_to_its_own_start_and_names(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            targets = dict(osiris=dict(system="nixos", ip="public", port=22, user="test"),
                           nebuchadnezzar=dict(system="nixos", ip="laptop", port=22, user="test"),
                           logos=dict(system="android", ip="phone", port=22, user="test"),
                           other=dict(system="nix", ip="other", port=22, user="test"))
            (folder / "targets").write_text(json.dumps(targets))
            (folder / "empty").write_text("[]")
            event = dict(__REALTIME_TIMESTAMP=str(int(time.time()) * 1000000),
                         MATRIX_HOST="forged", MATRIX_SERVICE="matrix", MATRIX_COMMAND="security-update",
                         MATRIX_STATUS="started", MATRIX_NAME="curl, openssl", MATRIX_LOG="unrelated")
            (folder / "journal").write_text("".join(json.dumps(e) + "\n" for e in [
                event, dict(event, MATRIX_COMMAND="password"), dict(event, MATRIX_STATUS="success"),
                dict(event, MATRIX_NAME="bad\nname")]))
            for tool, body in {
                "ssh": 'echo "$*" >> connections\n[[ "$*" == *"StrictHostKeyChecking=yes"* ]]\nexec bash -c "${!#}"',
                "journalctl": '[[ "$*" == *"-t matrix-security-update-start"* ]]\ncat journal',
            }.items():
                path = folder / tool
                path.write_text("#!/usr/bin/env bash\nset -eu\n" + body)
                path.chmod(0o755)
            env = dict(os.environ, PATH=directory + os.pathsep + os.environ["PATH"], CURRENT_HOST="mjolnir",
                       HOSTS_JSON="empty", DEVICES_JSON="empty", LOG_PATHS_JSON="empty", BUILD_TARGETS="targets")
            output = subprocess.check_output(
                ["bash", "-c", "set -euo pipefail\n" + LOG + "\ncmd_log security-update --json --no-pager"],
                cwd=folder, env=env, text=True, timeout=5)
            calls = (folder / "connections").read_text()
            self.assertNotIn("test@phone", calls)
            self.assertNotIn("test@other", calls)
        events = list(map(json.loads, output.splitlines()))
        self.assertCountEqual([e["host"] for e in events], ["mjolnir", "nebuchadnezzar", "osiris"])
        self.cfg.update(busyAfter=1, quietLimit=0)
        for event in events:
            self.assertIsNone(event.get("log"))
            self.bridge.ingest(event)
            self.bridge.ingest(event)
        self.assertEqual(self.bridge.queue.qsize(), 3)
        sender = asyncio.create_task(self.bridge.sender())
        try:
            await asyncio.wait_for(self.wait_until_sent(), timeout=1)
        finally:
            sender.cancel()
            await asyncio.gather(sender, return_exceptions=True)
        for event, call in zip(events, self.session.put.call_args_list, strict=True):
            self.assertIn("rooms/%21alerts%3Atest/", call.args[0])
            message = call.kwargs["json"]
            self.assertIn(event["host"], message["body"])
            self.assertIn("Starting security update for curl, openssl", message["body"])
            self.assertEqual(message["m.mentions"]["user_ids"], self.cfg["owners"])

    async def test_computer_storage_watch_to_room_mention(self):
        # Exercise the installed status command and the Matrix payload. The
        # same physical disk mounted twice produces one alert at the room's
        # 80% threshold, while the desktop still considers it healthy.
        script = evaluate("""(import ./matrix/helpers/printer-helper-lib.nix {})
                           + (import ./matrix/system/storage-watch/storage-watch-script.nix {})""")
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            (folder / "exclude").write_text("[]")
            (folder / "mounts").write_text(json.dumps({"filesystems": [
                {"source": "/dev/example", "target": "/", "fstype": "ext4"},
                {"source": "/dev/example", "target": "/nix/store", "fstype": "ext4"},
                {"source": "tmpfs", "target": "/tmp", "fstype": "tmpfs"},
            ]}))
            status = folder / "storage-watch"
            status.write_text("""#!/usr/bin/env bash
                set -euo pipefail
                cd "$(dirname "$0")"
                EXCLUDE_FILE=exclude STORAGE_WATCH_MOUNTS_OVERRIDE=mounts
                WARN_PERCENT=90 FAIL_PERCENT=95
                timeout() { echo '4096 1000 200 200 1000 800'; }
                lsblk() { echo 'example disk'; }
            """ + script)
            status.chmod(0o755)
            with patch.object(room, "DISK_STATUS", str(status)):
                await asyncio.wait_for(self.bridge.storage.check("mjolnir"), timeout=3)
        self.session.put.assert_called_once()
        message = self.session.put.call_args.kwargs["json"]
        self.assertEqual(message["msgtype"], "m.text")
        self.assertEqual(message["m.mentions"], {"user_ids": ["@owner:test"]})
        self.assertIn("mjolnir · / · Storage warning · 80% used", message["body"])
        self.assertIn(room.STATUS["warn"][1], message["formatted_body"])

    def test_network_scans_links_and_routine_sessions_never_reach_the_room(self):
        self.cfg["postErrors"] = True
        self.state.add_device("mjolnir", "aa:bb", 1)
        for event in [
            record("security-manager", "network-device", data="ip=192.0.2.5 mac=cc:dd"),
            record("ssh-link", "watch", "started"), record("ssh-link", "link"),
            record("ssh-link", "link", "fail"), record("ssh-link", "mount", "warn"),
            ssh("Accepted publickey for alice"),
            record("systemd", "sshd-auth", log="Connection closed by invalid user alice"),
            record("systemd", "session-42.scope", log="pam_unix(sshd:session): session opened"),
        ]:
            self.bridge.ingest(event)
        self.assertEqual(self.state.devices("mjolnir"), {"aa:bb"})
        self.assertTrue(self.bridge.queue.empty())
        self.assertEqual(self.bridge.digest, [])
        self.assertFalse(self.bridge.pending)

    def test_opt_in_groups_only_successful_connections(self):
        self.cfg["notifyLogins"] = True
        for port in (2300, 2301):
            self.bridge.ingest(ssh("Accepted publickey for alice", port))
            self.bridge.ingest(ssh("Failed publickey for alice", port))
        self.assertEqual(self.bridge.queue.qsize(), 3)
        for urgent in (True, True, False):
            self.assertEqual(self.bridge.queue.get_nowait()[2].urgent, urgent)

    def test_password_copy_matches_once_in_either_order(self):
        for index, order in enumerate(((0, 1), (1, 0))):
            user = f"visitor{index}"
            raw = ssh(f"Failed password for {user}")
            copy = record("security-manager", "password", "fail", name=user,
                          data="via=sshd program=sshd-session from=192.0.2.1",
                          log=f"Wrong password for {user} over SSH from 192.0.2.1")
            copy["epoch"] = str(int(raw["epoch"]) + 1)
            events = (raw, copy)
            for i in order:
                self.bridge.ingest(events[i])
                self.assertEqual(self.bridge.queue.qsize(), 1)
            self.bridge.ingest(ssh(f"Failed password for {user}", 2301))
            self.assertEqual(self.bridge.queue.qsize(), 2)
            for _ in range(2):
                self.assertTrue(self.bridge.queue.get_nowait()[2].urgent)

    async def test_failures_alert_once_each_ahead_of_routine_messages(self):
        self.bridge.ingest(record("security-manager", "build", log="New generation"))
        events = [
            pin(1), pin(2),
            record("security-manager", "password", "fail", host="nebuchadnezzar", log="Wrong password"),
            ssh("Failed password for alice"),
            ssh("Failed publickey for alice", 2301), ssh("Failed publickey for alice", 2302),
            ssh("Failed keyboard-interactive/pam for alice"),
            ssh("Invalid user visitor"), ssh("Invalid user visitor", 2301),
            record("security-manager", "access", "fail", log="SSH login with an unknown key"),
        ]
        self.cfg.update(busyAfter=1, quietLimit=0)
        self.bridge.ingest(record("android", "password", "warn", host="logos", data="via=fingerprint"))
        for event in events:
            self.bridge.ingest(event)
            # The same record can arrive through a journal and a file a second apart.
            self.bridge.ingest(dict(event, epoch=str(int(event["epoch"]) + 1)))
        self.assertFalse(self.bridge.digest)
        self.assertEqual(self.bridge.queue.qsize(), len(events) + 1)
        sender = asyncio.create_task(self.bridge.sender())
        try:
            await asyncio.wait_for(self.wait_until_sent(), timeout=2)
        finally:
            sender.cancel()
            await asyncio.gather(sender, return_exceptions=True)
        messages = [call.kwargs["json"] for call in self.session.put.call_args_list]
        self.assertEqual(len(messages), len(events) + 1)
        self.assertEqual(messages[-1]["msgtype"], "m.notice")
        for event, message in zip(events, messages):
            self.assertIn(event["host"], message["body"])
            self.assertEqual(message["msgtype"], "m.text")
            self.assertEqual(message["m.mentions"], {"user_ids": self.cfg["owners"]})
        restarted = room.Bridge(self.cfg, self.state, self.bot)
        for event in events:
            restarted.ingest(event)
        self.assertTrue(restarted.queue.empty())

    async def wait_until_sent(self):
        while self.bridge.pending:
            await asyncio.sleep(0.01)

    def test_android_detects_changed_failure_time_even_after_a_correct_pin(self):
        script = evaluate("""(import ./modules/android/services/password-watch {
          config = {}; pkgs = {}; lib = {};
        }).config.systemd.services.password-watch.script""")
        # Use a single lock screen poll with a saved counter. Leave the
        # unrelated live fingerprint reader out of this fixture.
        start = script.index("/system/bin/logcat")
        end = script.index("declare -A seen")
        script = (script[:start] + "reader=$$\n" + script[end:]).replace(
            "/system/bin/dumpsys lock_settings", "cat sample").replace(
            "/var/lib/password-watch/last", "last")
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            log = folder / "password.json"
            log.touch()
            (folder / "sample").write_text(
                "SoftwareRateLimiter\n  userId=0\n  numFailures=0\n  timeSinceBootOfLastFailure=PT5S\n")
            setup = r"""
                set -eu
                HOST=logos HOME_DIR=$PWD FILE=$PWD/password.json
                echo "$(awk '/^btime/ { print $2 }' /proc/stat)" > last
                echo "userId=0 0 PT0S" >> last
                sleep() { [[ "$1" = 1 ]] || exit 1; exit 0; }
            """
            subprocess.run(["bash", "-c", setup + script], cwd=folder, check=True,
                           stdout=subprocess.PIPE, timeout=3)
            event = json.loads(log.read_text())
            self.assertTrue(event["alert"])
            self.bridge.ingest(event)
            item = self.bridge.queue.get_nowait()[2]
            self.assertTrue(item.urgent)
            self.assertIn("logos · A wrong PIN", room.render_record(item, time.time())[0])

    async def test_phone_and_journal_streams_recover_independently(self):
        # Run the real Bash reader, jq projection, file follower and bridge.
        # Only SSH and the system journal are simulated.
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)

            def fixture(name, value):
                path = folder / name
                path.write_text(json.dumps(value) + "\n")
                return str(path)

            def executable(name, body):
                path = folder / name
                path.write_text("#!/usr/bin/env bash\nset -eu\n" + body)
                path.chmod(0o755)

            def machine(name):
                return dict(hostName=name, ssh=dict(ip=name, port=22), userName="test")

            executable("ssh", """
                case "$*" in
                  *test@slow*) exec sleep infinity ;;
                  *test@logos*) ;;
                  *) exit 1 ;;
                esac
                # First unreachable, then a disconnect just after a record.
                if [[ ! -f tried ]]; then touch tried; exit 255; fi
                if [[ ! -f dropped ]]; then touch dropped; cat phone; exit 255; fi
                exec bash -c "${!#}"
            """)
            executable("journalctl", """
                [[ "$*" == *"-f -n 200 "*"matrix-security-manager-password"* ]]
                cat journal
                exec sleep infinity
            """)
            fixture("journal", {
                "_HOSTNAME": "mjolnir", "__REALTIME_TIMESTAMP": str(int(time.time()) * 1000000),
                "MATRIX_SERVICE": "security-manager", "MATRIX_COMMAND": "password",
                "MATRIX_STATUS": "fail", "MATRIX_LOG": "Wrong password at the lock screen",
            })
            phone = Path(fixture("phone", pin(1)))
            hosts = [machine("mjolnir"), machine("slow")]
            watcher = room.Watcher(self.cfg, self.bridge)
            tmp = tempfile.mkdtemp(dir=folder)
            env = watcher.env(tmp)
            env.update(
                PATH=directory + os.pathsep + env["PATH"], CURRENT_HOST="mjolnir",
                HOSTS_JSON=fixture("hosts", hosts), DEVICES_JSON=fixture("devices", hosts + [machine("logos")]),
                LOG_PATHS_JSON=fixture("paths", [dict(name="password", host="logos", path="$HOME/phone")]),
                HOME=directory,
            )
            proc = await asyncio.create_subprocess_exec(
                "bash", "-c", "set -euo pipefail\n" + LOG + "\ncmd_log password --watch --json",
                cwd=folder, env=env, stdout=asyncio.subprocess.PIPE)
            reader = asyncio.create_task(watcher.read_records(proc.stdout))

            async def next_alert(timeout):
                priority, _, item = await asyncio.wait_for(self.bridge.queue.get(), timeout)
                self.assertEqual(priority, 0)
                self.assertTrue(item.urgent)
                return item.record

            try:
                # The slow host never answers. The others must still send.
                self.assertEqual((await next_alert(1.5))["host"], "mjolnir")
                self.assertEqual((await next_alert(4))["log"], pin(1)["log"])
                for tries, timeout in [(2, 4), (3, 1.5)]:
                    # Second PIN during the disconnect, third on a live tail.
                    with phone.open("a") as output:
                        print(json.dumps(pin(tries)), file=output)
                    event = await next_alert(timeout)
                    self.assertEqual(event["host"], "logos")
                    self.assertEqual(event["log"], pin(tries)["log"])
                self.assertTrue(self.bridge.queue.empty())
            finally:
                # OpenShell can signal a single child but denies group signals.
                # In that case, stop only the readers in this test directory.
                try:
                    os.killpg(os.getpgrp(), 0)
                except PermissionError:
                    for cwd in Path("/proc").glob("[0-9]*/cwd"):
                        pid = int(cwd.parent.name)
                        try:
                            if pid != proc.pid and cwd.readlink() == folder:
                                os.kill(pid, signal.SIGTERM)
                        except (FileNotFoundError, PermissionError, ProcessLookupError):
                            pass
                await asyncio.wait_for(watcher.stop(proc, tmp), 4)
                await asyncio.wait_for(reader, 1)


if __name__ == "__main__":
    unittest.main()
