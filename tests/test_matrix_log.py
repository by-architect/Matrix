"""Container lines in the errors log: the real logger and reader, with a fake journal."""
import json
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


LIB = evaluate("import ./matrix/helpers/printer-helper-lib.nix {}")
LOGGER = evaluate("import ./matrix/system/matrix/logger-script.nix {}")
READER = evaluate("(import ./matrix/system/matrix/common-script.nix {}) + (import ./matrix/system/matrix/log-script.nix {})")

NOW = "2026-12-28T11:26:55.442Z "
ROUTINE = [
    NOW + "OCSF CONFIG:UNKNOWN [INFO] Provider file snapshot updated [file_count:0]",
    NOW + "OCSF NET:OPEN [INFO] ALLOWED /bin/codex(1) -> host.example.invalid:8017",
    NOW + "INFO openshell_supervisor: Flushed activity summary to gateway",
    "\x1b[2m" + NOW + "\x1b[0m\x1b[32m INFO\x1b[0m server: ready",
    'time="2026-12-28T11:26:55Z" level=info msg="no error here"',
    '{"level":"info","msg":"started"}',
    "[INFO] started",
]
WARNINGS = [
    NOW + "OCSF NET:OPEN [MED] DENIED /bin/curl(1) -> blocked.example.invalid:443",
    NOW + "WARN server: slow answer",
]
ERRORS = [
    NOW + "OCSF FINDING:BLOCKED [HIGH] replay",
    NOW + "ERROR server: could not read the INFO file",
    'level=error msg="the last line had level=info"',
    "Traceback (most recent call last):",
    "INFORMATION_SCHEMA is missing",
]


def entry(message, **fields):
    # journalctl -o json gives a line with control characters as its bytes.
    text = list(message.encode()) if "\x1b" in message else message
    return {"__REALTIME_TIMESTAMP": "1798457215442000", "_HOSTNAME": "example", "PRIORITY": "3",
            "_SYSTEMD_UNIT": "docker.service", "CONTAINER_NAME": "sandbox", "MESSAGE": text} | fields


# The same words from anything but a container keep the journal's priority.
SERVICE = entry("[INFO] odd but marked as an error", _SYSTEMD_UNIT="example.service")
del SERVICE["CONTAINER_NAME"]
JOURNAL = [entry(m) for m in ROUTINE + WARNINGS + ERRORS] + [SERVICE]
EXPECTED = ["warn"] * len(WARNINGS) + ["fail"] * (len(ERRORS) + 1)


class MatrixLog(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.folder = Path(directory.name)
        (self.folder / "journal").write_text("".join(json.dumps(e) + "\n" for e in JOURNAL))

    def read(self, records, kind="system"):
        """What `matrix log <kind> --json` makes of these lines."""
        script = "set -euo pipefail\nLOG_PATHS_JSON=paths CURRENT_HOST=example\n" + READER
        script += f'\nlog_jq json "$(log_structure {kind} example)"\n'
        (self.folder / "paths").write_text(json.dumps([{"name": kind, "host": "example", "path": "/x"}]))
        out = sp.run(["bash", "-c", script], cwd=self.folder, text=True, capture_output=True, check=True,
                     input="".join(json.dumps(r) + "\n" for r in records)).stdout
        return [json.loads(line.split("\t", 1)[1]) for line in out.splitlines()]

    def persist(self, selector):
        """What matrix-logger writes for this selector."""
        target = self.folder / "out.json"
        (self.folder / "config").write_text(json.dumps(
            {"targets": [{"name": "system", "selector": selector, "path": str(target)}]}))
        script = """set -euo pipefail
            LOGGER_CONFIG=config LOGGER_DIR=. LOGGER_MAX_BYTES=9999999 LOGGER_RETRY_SECONDS=1
            C_RESET= C_BOLD= C_DIM= C_ACCENT= C_SUCCESS= C_ERROR= C_WARNING= C_MUTED= C_INFO= C_HEADING=
            MATRIX_HELP_SPEC='{}'
            journalctl() { [ -e done ] || { touch done; cat journal; }; }
            logger() { cat > /dev/null; }
        """ + LIB + LOGGER
        proc = sp.Popen(["bash", "-c", script], cwd=self.folder,
                        stdout=sp.DEVNULL, stderr=sp.DEVNULL)
        try:
            # The last entry is one that every selector keeps.
            for _ in range(200):
                if target.exists() and "odd but marked" in target.read_text():
                    break
                time.sleep(0.05)
        finally:
            proc.terminate()
            proc.wait(timeout=10)
        (self.folder / "done").unlink()
        return [json.loads(line) for line in target.read_text().splitlines()]

    def test_errors_log_leaves_out_routine_container_lines(self):
        for name, records in (("reader", self.read(JOURNAL)), ("logger", self.persist("-p err..emerg"))):
            with self.subTest(name):
                self.assertEqual([r["status"] for r in records], EXPECTED)
                self.assertEqual([r["log"] for r in records],
                                 WARNINGS + ERRORS + [SERVICE["MESSAGE"]])

    def test_lines_saved_before_the_fix_are_read_right(self):
        saved = [{"host": "example", "service": "systemd", "command": "docker", "status": "fail",
                  "log": m, "epoch": "1798457215"} for m in ROUTINE + WARNINGS + ERRORS]
        self.assertEqual([r["status"] for r in self.read(saved)], EXPECTED[:-1])

    def test_other_logs_keep_every_line(self):
        statuses = ["success"] * len(ROUTINE) + EXPECTED
        self.assertEqual([r["status"] for r in self.read(JOURNAL, "containers")], statuses)
        self.assertEqual([r["status"] for r in self.persist("-u docker.service")], statuses)


if __name__ == "__main__":
    unittest.main()
