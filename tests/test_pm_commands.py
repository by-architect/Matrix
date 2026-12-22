"""Exercise the pm shell with real Git ignore checks and simulated writes."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]

# The only real Git calls here inspect ignore rules and list candidate files.
# Keep the test's working tree separate from the checkout and its index.
PREAMBLE = r'''
set -euo pipefail
PERSEPHONE_PROJECTS_ROOT="$PWD"
help_wanted() { return 1; }
cell() { printf '%s' "$2"; }
inspect() {
    command git --no-optional-locks --git-dir="$REPO" --work-tree="$PWD" \
        -c core.excludesFile=/dev/null "$@"
}
git() {
    case "$1" in
        -C) (cd "$2"; shift 2; git "$@") ;;
        check-ignore) inspect "$@" ;;
        symbolic-ref) return 0 ;;
        submodule|diff) return 1 ;;
        add)
            [[ "$2" == -A && "$3" == -- ]] || return 1
            shift 3
            printf '%s\n' "$@" > "$RESULT/arguments"
            inspect ls-files --others --exclude-standard -- "$@" > "$RESULT/files"
            ;;
        commit) cat "$3" > "$RESULT/message" ;;
        *) echo "Unexpected Git call $*" >&2; return 1 ;;
    esac
}
'''


class CommandTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.script = PREAMBLE + json.loads(subprocess.check_output([
            "nix-instantiate", "--eval", "--strict", "--json", "--expr",
            "import ./matrix/home/project-manager/pm-script.nix {}",
        ], cwd=ROOT))
        cls.repo = subprocess.check_output(["git", "rev-parse", "--absolute-git-dir"],
                                           cwd=ROOT, text=True).strip()

    def setUp(self):
        self.result = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.work = self.result / "work"
        self.work.mkdir()
        self.helper = self.result / "helper.py"
        self.helper.write_text("import sys\nprint('draft', *sys.argv[1:])\n")

    def run_pm(self, *args):
        env = dict(os.environ, REPO=self.repo, RESULT=str(self.result),
                   GIT_INDEX_FILE=str(self.result / "unused-index"), PM_COMMIT_HELPER=str(self.helper))
        return subprocess.check_output(["bash", "-c", self.script, "pm", "c", *args],
                                       cwd=self.work, text=True, env=env)

    def test_manual_message_leaves_ignored_and_visible_drafts_out(self):
        drafts = ["Commit.md", "commit.md", "commit-changes.md"]
        for path in [*drafts, "change.txt"]:
            (self.work / path).write_text("pending")
        for ignored in (drafts, ["Commit.md"], []):
            with self.subTest(ignored=ignored):
                (self.work / ".gitignore").write_text("".join(f"/{name}\n" for name in ignored))
                self.run_pm("ok")
                arguments = (self.result / "arguments").read_text().splitlines()
                for name in ignored:
                    self.assertFalse(any(arg.endswith(")" + name) for arg in arguments))
                self.assertEqual((self.result / "files").read_text().splitlines(), [".gitignore", "change.txt"])
                self.assertEqual((self.result / "message").read_text(), "ok\n")
                for name in drafts:
                    self.assertEqual((self.work / name).read_text(), "pending")

    def test_zero_uses_the_draft_instead_of_a_literal_message(self):
        self.assertEqual(self.run_pm(), "draft\n")
        self.assertEqual(self.run_pm("0"), "draft\n")
        self.assertEqual(self.run_pm("#0", "--verbose"), "draft --verbose\n")
        self.assertEqual(self.run_pm("--dry-run"), "draft --dry-run\n")
        self.assertEqual(self.run_pm("0", "--dry-run"), "draft --dry-run\n")
        self.assertFalse((self.result / "arguments").exists())


if __name__ == "__main__":
    unittest.main()
