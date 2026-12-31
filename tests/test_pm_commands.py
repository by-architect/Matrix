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
PERSEPHONE_PROJECTS_ROOT="${TEST_PROJECTS_ROOT:-$PWD}"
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
        branch) [[ $2 == --show-current ]] && echo main ;;
        rev-parse) [[ $* == 'rev-parse --verify --quiet HEAD' ]] && cat head ;;
        fetch)
            [[ $* == "fetch origin $BRANCH" ]] || return 2
            echo "Fetched $3"
            ;;
        merge)
            [[ $* == 'merge FETCH_HEAD' ]] || return 2
            echo "$MERGE_OUTPUT"
            [[ $MERGE_OUTPUT != CONFLICT ]] || return 1
            echo after > head
            ;;
        rev-list)
            [[ $* == 'rev-list --count before..FETCH_HEAD --' ]] || return 2
            cat incoming
            ;;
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

    def run_merge(self, count, output, *args, branch="main"):
        pm = self.result / "pm"
        pm.write_text("#!/usr/bin/env bash\n" + self.script)
        pm.chmod(0o700)
        (self.work / "head").write_text("before")
        (self.work / "incoming").write_text(str(count))
        return subprocess.run([pm, "pm", *args], cwd=self.work, text=True, capture_output=True,
                              env=dict(os.environ, MERGE_OUTPUT=output, BRANCH=branch))

    def test_merge_counts_incoming_history_and_keeps_verbose_output(self):
        for count, output, unit in [(0, "Already up to date.", "commits"), (1, "Fast-forward", "commit"),
                                    (4, "Merge made by the ort strategy.", "commits")]:
            with self.subTest(count=count):
                result = self.run_merge(count, output)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, f".: merge main success ({count} {unit} merged)\n")
        result = self.run_merge(2, "Fast-forward", "--verbose", "topic", branch="topic")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Fetched topic\nFast-forward\n", result.stdout)
        self.assertTrue(result.stdout.endswith(".: merge topic success (2 commits merged)\n"))

    def test_merge_conflict_reports_failure_without_a_count(self):
        result = self.run_merge(3, "CONFLICT")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("merge main failed", result.stdout)
        self.assertIn("CONFLICT", result.stdout)
        self.assertNotIn("merged", result.stdout)

    def test_merge_counts_nested_repositories_separately(self):
        child = self.work / "child"
        (child / ".git").mkdir(parents=True)
        (child / "incoming").write_text("1")
        for args in ([], ["--verbose"]):
            (child / "head").write_text("before")
            result = self.run_merge(3, "Fast-forward", *args)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.count("(1 commit merged)"), 1)
            self.assertEqual(result.stdout.count("(3 commits merged)"), 1)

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

    def test_matrix_branch_panes_use_config_and_keep_project_settings_separate(self):
        for name in ("matrix-shell", "matrix-project-shell"):
            tool = self.result / name
            tool.write_text('#!/usr/bin/env python3\nimport json, sys\nprint(json.dumps(sys.argv))\n')
            tool.chmod(0o700)
        config = str(self.result / "matrix-shell")
        project = str(self.result / "matrix-project-shell")
        path = self.work / "Matrix/branches/debug branch"

        def launch(folder, *args, configured=True):
            folder.mkdir(parents=True, exist_ok=True)
            env = dict(os.environ, TEST_PROJECTS_ROOT=str(self.work), PM_IN_SANDBOX="0",
                       PM_CONFIG_SHELL=config if configured else "", PATH=str(self.result) + ":" + os.environ["PATH"])
            return json.loads(subprocess.check_output(["bash", "-c", self.script, "pm", "shell", *args],
                                                      cwd=folder, env=env))

        self.assertEqual(launch(path, "--branch", "claude"), [config, "config", "--path", str(path), "claude"])
        resume = launch(path, "--branch", "resume")
        self.assertEqual(resume[:-1], [config, "config", "--path", str(path), "bash", "-c"])
        for history in (False, True):
            if history:
                session = self.result / ".claude/projects/example/session.jsonl"
                session.parent.mkdir(parents=True)
                session.touch()
            command = self.result / "claude"
            command.write_text('#!/usr/bin/env bash\necho "claude $*"\n')
            command.chmod(0o700)
            actual = subprocess.check_output(["bash", "-c", resume[-1]], cwd=path, text=True,
                env=dict(os.environ, HOME=str(self.result), PATH=str(self.result) + ":" + os.environ["PATH"]))
            self.assertEqual(actual.strip(), "claude --continue" if history else "claude")
        for action in ("config", "claude", "resume"):
            self.assertEqual(launch(path, action), [project, action])
        for other in ("MatrixCopy/branches/main", "Other/branches/main", "Matrix/branches-web/main"):
            self.assertEqual(launch(self.work / other, "--branch", "resume"), [project, "resume"])
        self.assertEqual(launch(path, "--branch", "claude", configured=False), [project, "claude"])


if __name__ == "__main__":
    unittest.main()
