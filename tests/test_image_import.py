"""Exercise the production supervisor with real pipes, child processes and flock."""

import fcntl
import json
import os
from pathlib import Path
import signal
import subprocess as sp
import sys
import tempfile
import time
import unittest


MODULE = Path(__file__).resolve().parents[1] / "modules/server/openshell"
RUNNER = """
import os, sys
sys.path.insert(0, sys.argv.pop(1))
import load_image
load_image.TIMEOUT = float(os.environ.get('LIMIT', 6))
load_image.GRACE = .3
load_image.PROGRESS = .1
load_image.RETRY_DELAY = .05
sys.exit(load_image.main())
"""
COMMON = """
import os, signal, sys, time
from pathlib import Path
case = os.environ['CASE']
def record(name):
    with Path(name).open('a') as f:
        print(os.getpid(), file=f)
def hang():
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    if case == 'early':
        os.write(1, b'A')
    time.sleep(20)
"""
STREAM = COMMON + """
record('producers')
if case == 'producer':
    print('broken layer', file=sys.stderr)
    sys.exit(19)
if case in ('hang', 'early', 'space', 'stop', 'premature'):
    hang()
if case == 'large':
    time.sleep(.3)
for _ in range(64):
    sys.stdout.buffer.write(b'A' * 1024 * 1024)
"""
DOCKER = COMMON + """
assert os.environ['DOCKER_HOST'] == 'unix:///run/docker.sock'
assert 'DOCKER_CONTEXT' not in os.environ
if sys.argv[1] == 'image':
    sys.exit(0 if Path('loaded').exists() else 1)
if sys.argv[1] == 'info':
    print(Path.cwd())
    sys.exit()
assert sys.argv[1] == 'load'
record('consumers')
if case == 'producer' or case == 'hang' or case == 'stop':
    hang()
if case == 'real':
    sys.stdin.buffer.read(65536)
if case in ('early', 'real', 'space', 'premature', 'lease', 'retry'):
    if case == 'premature':
        sys.exit()
    if case != 'retry' or len(Path('consumers').read_text().splitlines()) == 1:
        # Wait until the writer has recorded its PID and, for 'early',
        # installed its signal handler before rejecting the stream.
        if case in ('early', 'retry'):
            assert sys.stdin.buffer.read(1) == b'A'
        if case == 'space':
            print('no space left on device', file=sys.stderr)
        elif case in ('lease', 'retry'):
            print('failed commit on ref: commit failed: lease does not exist: not found', file=sys.stderr)
        else:
            print('import rejected', file=sys.stderr)
        sys.exit(23)
if case == 'archive':
    assert sys.argv[2:] == ['--input', 'archive.tar']
else:
    remaining = 64 * 1024 * 1024
    while block := sys.stdin.buffer.read(1024 * 1024):
        remaining -= len(block)
    assert remaining == 0
if case != 'missing':
    Path('loaded').touch()
print('Loaded image')
"""


class ImageImport(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.lock = self.root / "docker.lock"
        self.lock.touch()
        self.size = self.root / "size"
        self.size.write_text(str(64 * 1024 * 1024))
        self.program("docker", DOCKER)
        self.program("stream", STREAM)

    def program(self, name, source):
        path = self.root / name
        path.write_text(f"#!{sys.executable}\n{source}")
        path.chmod(0o700)

    def start(self, case, **env):
        source = ["--stream", "./stream", "--size", "size"]
        if case == "archive":
            (self.root / "archive.tar").touch()
            source = ["--archive", "archive.tar"]
        return self.enterContext(sp.Popen(
            [sys.executable, "-I", "-B", "-c", RUNNER, str(MODULE), str(self.lock), "test:local", *source],
            cwd=self.root, env=dict(PATH=str(self.root), CASE=case, DOCKER_HOST="ssh://example.invalid",
                                    DOCKER_CONTEXT="remote", **env),
            stdout=sp.PIPE, stderr=sp.STDOUT, text=True))

    def pids(self, name):
        path = self.root / name
        return list(map(int, path.read_text().split())) if path.exists() else []

    def finished(self, job, code):
        output = job.communicate(timeout=9)[0]
        self.assertEqual(job.returncode, code, output)
        for pid in self.pids("producers") + self.pids("consumers"):
            self.assertFalse(Path(f"/proc/{pid}").exists(), f"left child {pid} running")
        with self.lock.open() as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return output

    def test_importer_failure_stops_a_producer_ignoring_term(self):
        output = self.finished(self.start("early"), 23)
        self.assertIn("import rejected", output)
        self.assertIn("docker load failed (exit 23)", output)
        self.assertEqual(len(self.pids("producers")), 1)

    def test_real_nixpkgs_tar_writer_with_an_early_docker_exit(self):
        nixpkgs = sp.check_output(["nix-instantiate", "--find-file", "nixpkgs"], text=True).strip()
        source = Path(nixpkgs) / "pkgs/build-support/docker/stream_layered_image.py"
        with (self.root / "layer").open("wb") as layer:
            layer.truncate(8 * 1024 * 1024)
        config = dict(created="2026-01-01", mtime="2026-01-01", uid=0, gid=0, uname="root", gname="root",
                      store_dir=str(self.root), from_image=None, store_layers=[[str(self.root / "layer")]])
        (self.root / "conf").write_text(json.dumps(config))
        self.program("stream", COMMON + f"record('producers')\nos.execv(sys.executable, "
                     f"[sys.executable, {str(source)!r}, 'conf'])\n")
        output = self.finished(self.start("real"), 23)
        self.assertIn("Creating layer 1", output)
        self.assertNotIn("timed out", output)

    def test_producer_failure_stops_docker_and_preserves_status(self):
        output = self.finished(self.start("producer"), 19)
        self.assertIn("broken layer", output)
        self.assertIn("producer failed (exit 19)", output)

    def test_no_false_success_on_premature_consumer_exit_or_missing_tag(self):
        self.assertIn("before the stream finished", self.finished(self.start("premature"), 1))
        self.assertIn("missing after docker load", self.finished(self.start("missing"), 1))

    def test_missing_lease_retries_only_once(self):
        output = self.finished(self.start("lease"), 23)
        self.assertIn("lease does not exist", output)
        self.assertEqual(output.count("retrying"), 1)
        self.assertEqual(len(self.pids("consumers")), 2)

    def test_fresh_stream_after_transient_failure(self):
        output = self.finished(self.start("retry"), 0)
        self.assertIn("attempt 2/2", output)
        self.assertEqual(len(set(self.pids("producers"))), 2)

    def test_exhaustion_during_import_is_final(self):
        output = self.finished(self.start("space"), 23)
        self.assertIn("no space left on device", output)
        self.assertIn("free space", output)
        self.assertNotIn("retrying", output)
        self.assertEqual(len(self.pids("consumers")), 1)

    def test_check_includes_staging_and_unpacking_before_start(self):
        space = os.statvfs(self.root)
        self.size.write_text(str(space.f_bavail * space.f_frsize * 3 // 4))
        output = self.finished(self.start("short"), 1)
        self.assertIn("insufficient space", output)
        self.assertIn("staging and layers", output)
        self.assertFalse(self.pids("producers") or self.pids("consumers"))

    def test_timeout_kills_both_sides(self):
        output = self.finished(self.start("hang", LIMIT="1"), 124)
        self.assertIn("timed out", output)
        self.assertTrue(self.pids("producers") and self.pids("consumers"))

    def test_service_stop_reaps_children_and_unlocks(self):
        job = self.start("stop")
        for _ in range(100):
            if self.pids("producers") and self.pids("consumers"):
                break
            time.sleep(.02)
        self.assertTrue(self.pids("producers") and self.pids("consumers"))
        with self.lock.open() as lock:
            with self.assertRaises(BlockingIOError):
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        job.send_signal(signal.SIGTERM)
        self.assertIn("signal 15", self.finished(job, 143))

    def test_large_stream_waits_for_prune_then_verifies_and_reuses_image(self):
        with self.lock.open() as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            job = self.start("large")
            self.assertIn("waiting for another Docker import or cleanup", job.stdout.readline())
            self.assertFalse(self.pids("producers") or self.pids("consumers"))
        output = self.finished(job, 0)
        self.assertIn("streaming", output)
        self.assertIn("ready", output)
        self.assertIn("already loaded", self.finished(self.start("large"), 0))
        self.assertEqual(len(self.pids("consumers")), 1)

    def test_archive_uses_the_same_loader_without_a_producer(self):
        self.assertIn("ready", self.finished(self.start("archive"), 0))
        self.assertFalse(self.pids("producers"))


if __name__ == "__main__":
    unittest.main()
