"""Exercise the Logos download step without a network, phone or real credentials."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
WRAPPER = ROOT / "matrix/system/matrix/nixup-rebuild.sh"
PIN = ROOT / "modules/android/apps/dicio/release.json"


class DicioRelease(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name)
        self.pin = json.loads(PIN.read_text())
        self.pin["sha256"] = hashlib.sha256(b"signed apk").hexdigest()
        (self.home / "release.json").write_text(json.dumps(self.pin))
        (self.home / "vault.json").write_text(json.dumps({"items": {
            "matrix-system-accounts": {"settings": json.dumps({"gitItem": "fixture"})},
            "fixture": {"key": "sample-login"},
        }}))
        self.env = {
            "PATH": f"{self.home}:{os.environ['PATH']}", "HOME": str(self.home),
            "NIXUP_REBUILD": str(self.home / "nixup"), "TMPDIR": str(self.home),
            "DICIO_RELEASE": str(self.home / "release.json"),
            "MATRIX_VAULT_FILE": str(self.home / "vault.json"),
        }
        self.executable("nix-store", 'echo "$HOME/cache.apk"')
        self.executable("gh", '''
            [[ $GH_TOKEN == sample-login ]]
            printf '%s\\n' "$@" > "$HOME/github-args"
            [[ $8 == --output ]]
            [[ ! -f $HOME/offline ]]
            cat "$HOME/asset" > "$9"
        ''')
        self.executable("nixup", '''
            [[ -z ${GH_TOKEN:-}${GITHUB_TOKEN:-} ]]
            printf '%s\\n' "$@" > "$HOME/nixup-args"
            if [[ -n ${DICIO_APK:-} ]]; then
                cat "$DICIO_APK"
                echo "$DICIO_APK" > "$HOME/path"
            fi
        ''')
        (self.home / "asset").write_bytes(b"signed apk")

    def executable(self, name, body):
        path = self.home / name
        path.write_text("#!/usr/bin/env bash\nset -eu\n" + body + "\n")
        path.chmod(0o700)

    def invoke(self, *args, success=True):
        result = subprocess.run(["bash", WRAPPER, *args], env=self.env,
                                capture_output=True, text=True, check=False)
        self.assertNotIn("sample-login", result.stdout + result.stderr)
        if success:
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((self.home / "nixup-args").read_text().splitlines(), list(args))
        else:
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse((self.home / "nixup-args").exists())
        return result.stdout

    def test_private_release_and_cleanup(self):
        output = self.invoke("switch", "--flake", "/some path#logos", "--target-host", "adb")
        self.assertEqual(output, "signed apk")
        path = (self.home / "path").read_text().strip()
        self.assertEqual((self.home / "github-args").read_text().splitlines(), [
            "release", "download", self.pin["tag"], "--repo", "github.com/by-architect/DicioAndroid",
            "--pattern", self.pin["asset"], "--output", path,
        ])
        self.assertFalse(Path(path).exists())

    def test_cached_release(self):
        (self.home / "cache.apk").write_bytes(b"signed apk")
        self.assertEqual(self.invoke("dry-activate", "--flake=.#logos"), "signed apk")
        self.assertFalse((self.home / "github-args").exists())

    def test_missing_release_needs_an_identical_local_build(self):
        (self.home / "offline").touch()
        args = ["build", "--flake", ".#logos"]
        self.invoke(*args, success=False)
        local = self.home / "Projects/Matrix/builds" / self.pin["asset"]
        local.parent.mkdir(parents=True)
        local.write_bytes(b"something else")
        self.invoke(*args, success=False)
        local.write_bytes(b"signed apk")
        self.assertEqual(self.invoke(*args), "signed apk")

    def test_wrong_download_stops_before_nixup(self):
        (self.home / "asset").write_bytes(b"wrong apk")
        self.invoke("switch", "--flake", ".#logos", success=False)

    def test_other_phones_and_help_do_not_need_dicio(self):
        (self.home / "release.json").unlink()
        for args in [("switch", "--flake", ".#samsung"), ("--help",)]:
            self.assertEqual(self.invoke(*args), "")
        self.assertFalse((self.home / "github-args").exists())


if __name__ == "__main__":
    unittest.main()
