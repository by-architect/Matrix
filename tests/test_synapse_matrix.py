"""Offline tests of the Matrix room using the installed scripts and default rules."""

import asyncio
import json
import os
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


def evaluate(expr):
    return json.loads(subprocess.check_output(
        ["nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--json", "-E", expr],
        cwd=ROOT))


def load(name):
    module = ModuleType(name)
    module.__file__ = str(ROOT / "modules/server/synapse" / (name + ".nix"))
    program = evaluate(f"import ./modules/server/synapse/{name}.nix {{ pkgs.writeText = _: text: text; }}")
    exec(compile(program, module.__file__, "exec"), module.__dict__)
    return module


with patch.dict(sys.modules, aiohttp=Mock()), patch.object(sys, "path", sys.path.copy()):
    sys.modules["matrix_client"] = load("matrix-client-lib")
    room = load("matrix-bridge-script")


DEFAULTS = evaluate("""
  let
    module = import ./modules/server/synapse/matrix.nix {
      config.services.synapse.admin.username = "owner";
      config.networking.hostName = "mjolnir";
      pkgs = {};
      lib.mkOption = option: option;
      lib.concatStringsSep = builtins.concatStringsSep;
    };
  in builtins.mapAttrs (_: option: option.default or null) module.options.services.synapse.bridges.matrix
""")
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


class MatrixRoom(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.cfg = dict(DEFAULTS, hostName="mjolnir", owners=["@owner:test"])
        self.state = room.State(":memory:")
        self.addCleanup(self.state.db.close)
        self.state.set("room_id", "!alerts:test")
        self.session = MagicMock()
        response = self.session.put.return_value.__aenter__.return_value
        response.status = 200
        response.json = AsyncMock(return_value={"event_id": "$event"})
        self.bot = room.Bot(self.session, "https://example.invalid", "@matrix:test", None)
        self.bridge = room.Bridge(self.cfg, self.state, self.bot)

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
