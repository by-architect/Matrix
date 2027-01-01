"""Exercise the manual SSD preparation script on ordinary files with stand-in commands."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
UUID = "ABCD1234ABCD1234"
PART = "11111111-2222-3333-4444-555555555555"
NEW = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"


class PrepareMusic(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name)
        for name in ("mnt/test", "mnt/local-storage/Storage/Voice/Music/Artists",
                     "dev/disk/by-uuid", "dev/disk/by-partuuid", "tools"):
            (self.work / name).mkdir(parents=True)
        (self.work / "mnt/local-storage/Storage/Voice/Music/Artists/song").write_text("data")
        (self.work / "music-ssd.py").write_text("--from-ntfs")
        self.disk = self.work / "dev/disk/by-partuuid" / PART
        self.disk.touch()
        (self.work / "dev/disk/by-uuid" / UUID).symlink_to(self.disk)
        self.log = self.work / "calls"
        self.log.touch()
        script = (ROOT / "scripts/prepare-music-ssd.sh").read_text()
        script = (script.replace("/dev/disk/", "./dev/disk/").replace("/dev/tty", "/dev/stdin")
                  .replace("-b $", "-f $").replace("/mnt/", "./mnt/")
                  .replace("cat /proc/sys/kernel/random/uuid", "echo " + NEW)
                  .replace("$EUID != 0", "1 != 0"))
        (self.work / "prepare.sh").write_text(script)
        # Never pass a privileged command to the environment, even when a test fails.
        stub = self.work / "tools/stub"
        stub.write_text(r'''#!/usr/bin/env bash
set -eu
echo "${0##*/} $*" >> calls
case "${0##*/}:$1" in
    uname:*) echo mjolnir ;;
    findmnt:--fstab) echo "UUID=$OLD ntfs3" ;;
    findmnt:*)
        case "${!#}" in
            TARGET) echo ./mnt/local-storage ;;
            SOURCE) echo ./original ;;
            UUID) echo "$NEW" ;;
            *) exit 77 ;;
        esac ;;
    lsblk:*)
        case "$2" in
            TYPE) echo part ;;
            SIZE) echo "${SIZE:-250000000000}" ;;
            PKNAME) if [[ $3 == ./original ]]; then echo "${SOURCE_DISK:-sda}"; else echo sdb; fi ;;
            PARTUUID) echo "$PART" ;;
            FSTYPE,UUID) echo "ntfs $OLD" ;;
            FSTYPE) echo ext4 ;;
            MOUNTPOINTS) echo "${MOUNTS:-}" ;;
            NAME,*) : ;;
            *) exit 77 ;;
        esac ;;
    mountpoint:*) exit 1 ;;
    nix:build)
        [[ $* == 'build --no-link --print-out-paths nixpkgs#e2fsprogs.bin' ]]
        echo "$PWD/e2fsprogs"
        exit "${NIX_ERROR:-0}" ;;
    sudo:blkid) echo "${ACTUAL:-$OLD}" ;;
    sudo:dd) [[ $3 == of=/dev/null ]] && exit "${READ_ERROR:-0}"; exit 77 ;;
    sudo:/*/mkfs.ext4)
        [[ ${!#} == "./dev/disk/by-partuuid/$PART" && $7 == "$NEW" ]]
        mv "./dev/disk/by-uuid/$OLD" "./dev/disk/by-uuid/$NEW" ;;
    sudo:udevadm|sudo:mount|systemctl:--user) [[ ${2:-} != is-active ]] ;;
    nx-vault:*) : ;;
    *) exit 77 ;;
esac
''')
        stub.chmod(0o755)
        for command in ("sudo", "systemctl", "findmnt", "lsblk", "nx-vault", "uname", "mountpoint",
                        "sm", "rsync", "diff", "mkfs.ext4", "udevadm", "nix"):
            (stub.parent / command).symlink_to(stub)

    def prepare(self, reply="ERASE " + UUID, **env):
        return subprocess.run(["bash", "prepare.sh", "./mnt/test"], cwd=self.work,
                              env={"PATH": str(self.work / "tools") + ":" + os.environ["PATH"],
                                   "XDG_STATE_HOME": str(self.work), "OLD": UUID, "NEW": NEW,
                                   "PART": PART, **env}, input=reply + "\n", text=True, capture_output=True)

    def test_refuse(self):
        for env in ({"reply": "no"}, {"ACTUAL": "different"}, {"MOUNTS": "/mnt/elsewhere"},
                    {"SIZE": "1000000000000"}, {"SOURCE_DISK": "sdb"}, {"READ_ERROR": "1"}):
            result = self.prepare(**env)
            self.assertNotEqual(result.returncode, 0, env)
        self.assertNotIn("/mkfs.ext4 -m", self.log.read_text())
        self.assertNotIn("nx-vault", self.log.read_text())

    def test_format_once_then_resume(self):
        for _ in range(2):
            result = self.prepare()
            self.assertEqual(result.returncode, 0, result.stderr + self.log.read_text())
        calls = self.log.read_text()
        self.assertEqual(calls.count("sudo " + str(self.work / "tools/mkfs.ext4")), 1)
        self.assertNotIn("nix build", calls)
        self.assertEqual(calls.count(f"nx-vault ./mnt/test --from-ntfs {UUID} {PART} --apply"), 2)

    def test_missing_formatter(self):
        # Isolate PATH even when the test machine already provides mkfs.ext4.
        tools = self.work / "tools"
        formatter = self.work / "e2fsprogs/bin/mkfs.ext4"
        formatter.parent.mkdir(parents=True)
        for command in ("bash", "dirname", "realpath", "grep", "find", "mkdir", "cat", "mv"):
            (tools / command).symlink_to(shutil.which(command))
        (tools / "mkfs.ext4").unlink()
        for status in ("1", "0"):
            failed = self.prepare(PATH=str(tools), NIX_ERROR=status)
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("No formatting attempted", failed.stderr)
        self.assertNotIn("sudo dd", self.log.read_text())
        self.assertNotIn("/mkfs.ext4 -m", self.log.read_text())
        formatter.symlink_to(tools / "stub")
        first = self.prepare(PATH=str(tools))
        self.assertEqual(first.returncode, 0, first.stderr)
        calls = self.log.read_text()
        self.assertEqual(calls.count(f"sudo {formatter} -m"), 1)
        resumed = self.prepare(PATH=str(tools), NIX_ERROR="1")
        self.assertEqual(resumed.returncode, 0, resumed.stderr)
        self.assertNotIn("nix build", self.log.read_text()[len(calls):])

    def test_remote_scripts_removed_on_success_and_failure(self):
        ssh = self.work / "tools/ssh"
        ssh.write_text('''#!/usr/bin/env bash
set -eu
[[ $1 == -t && $2 == mjolnir ]]
exec bash -c "$3"
''')
        ssh.chmod(0o755)
        (self.work / "prepare-music-ssd.sh").write_text('''set -eu
dir=$(dirname "$0")
echo "$dir" > location
[[ $1 == ./mnt/test && -f $dir/music-ssd.py ]]
exit "$RESULT"
''')
        for code in (0, 17):
            result = subprocess.run(["bash", "prepare.sh", "--on-mjolnir", "./mnt/test"],
                                    cwd=self.work, text=True, capture_output=True,
                                    env={"PATH": str(self.work / "tools") + ":" + os.environ["PATH"],
                                         "RESULT": str(code)})
            self.assertEqual(result.returncode, code, result.stderr)
            location = Path((self.work / "location").read_text().strip())
            self.assertTrue(location.name.startswith("matrix-music."))
            self.assertFalse(location.exists())
            self.assertTrue((self.work / "music-ssd.py").exists())


if __name__ == "__main__":
    unittest.main()
