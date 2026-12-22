"""Run with pmc limited python3 -I tests/test_pm_commit.py. Git writes are simulated."""
from contextlib import chdir, redirect_stdout
from io import StringIO
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "matrix/home/project-manager"))
import pm_commit as pm


DRAFT = """#42 [FIX] Repair login

- Keep the token when retrying.

Files:
- login form.py
- shared.py @1,3

#73 [FEATURE] Add logout

- End the session.

Files:
- shared.py @2
- old.py
"""


class CommitTest(unittest.TestCase):
    def setUp(self):
        folder = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(chdir(folder))
        self.draft = Path("Commit.md")
        self.draft.write_text(DRAFT)
        self.original = b"keep\nremove\nstay\nold"
        self.final = b"insert\nkeep\nstay\nnew"
        self.status = (b"?? Commit.md\0?? login form.py\0 M shared.py\0 D old.py\0"
                       b"M  unrelated.py\0?? nested/\0")
        self.commits = []
        self.blobs = []
        self.resets = []
        self.fail_on = None
        self.output = self.enterContext(redirect_stdout(StringIO()))
        self.commands = self.enterContext(patch.object(pm, "git", side_effect=self.git))

    def git(self, command, *args, index=None, data=None):
        if command == "rev-parse":
            return {("--show-toplevel",): bytes(Path.cwd()), ("--absolute-git-dir",): b"metadata",
                    ("--revs-only", "HEAD"): b"HEAD"}[args]
        if command == "ls-files":
            return b""
        if command == "status":
            return self.status
        if command == "diff":
            # Exercise the real Git diff format, including missing final newlines.
            Path("before").write_bytes(self.original)
            Path("after").write_bytes(self.final)
            result = subprocess.run(["git", "diff", "--no-index", "--unified=0", "--no-color",
                                     "--no-ext-diff", "--no-textconv", "before", "after"],
                                    stdout=subprocess.PIPE)
            self.assertEqual(result.returncode, 1)
            return result.stdout
        if command == "cat-file":
            return self.original
        if command == "read-tree":
            self.index = index
            self.assertIsNotNone(index)
            self.selected = []
        elif command == "hash-object":
            self.blobs.append(data)
            return b"f" * 40
        elif command == "reset":
            self.assertIsNone(index)
            self.assertEqual(args[:3], ("--quiet", "HEAD", "--"))
            self.resets.append(set(args[3:]))
        else:
            self.assertEqual(index, self.index)
            if command == "update-index":
                self.assertEqual(args[:2], ("--cacheinfo", "100644"))
                self.selected.append(args[-1])
            elif command == "add":
                self.assertEqual(args[:2], ("-A", "--"))
                self.selected.extend(args[2:])
            elif command == "commit":
                self.assertIn("--cleanup=whitespace", args)
                if self.fail_on == len(self.commits) + 1:
                    raise subprocess.CalledProcessError(1, ["git", "commit"])
                self.commits.append((data.decode(), set(self.selected)))
                self.selected.clear()
            else:
                self.fail(f"Unexpected Git command {command}")
        return b""

    def run_pm(self, *args):
        with patch.object(sys, "argv", ["pm c", *args]):
            pm.main()

    def test_two_issues_split_the_same_file_and_keep_other_staged_work_out(self):
        self.run_pm()
        self.assertEqual(self.commits, [
            ("#42 [FIX] Repair login\n\n- Keep the token when retrying.\n", {"login form.py", "shared.py"}),
            ("#73 [FEATURE] Add logout\n\n- End the session.\n", {"shared.py", "old.py"}),
        ])
        self.assertEqual(self.blobs, [b"insert\nkeep\nremove\nstay\nnew", self.final])
        self.assertEqual(self.resets, [files for _, files in self.commits])
        self.assertFalse(self.draft.exists())

    def test_failure_leaves_only_unfinished_work_and_renumbers_selections(self):
        self.fail_on = 2
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_pm()
        self.assertEqual(self.draft.read_text(), DRAFT[DRAFT.index("#73"):].replace("@2", "@1"))
        self.assertEqual(len(self.resets), 1)
        self.original = self.blobs[0]
        self.fail_on = None
        self.run_pm()
        self.assertEqual(self.blobs[-1], self.final)
        self.assertEqual(len(self.commits), 2)
        self.assertFalse(self.draft.exists())

    def test_first_failure_preserves_the_draft_and_index(self):
        self.fail_on = 1
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_pm()
        self.assertEqual(self.draft.read_text(), DRAFT)
        self.assertFalse(self.resets)

    def test_preview_is_read_only_and_accepts_lowercase_name(self):
        path = self.draft.rename("commit.md")
        self.run_pm("--dry-run")
        self.assertEqual(self.output.getvalue(), DRAFT)
        self.assertEqual(path.read_text(), DRAFT)
        self.assertLessEqual({call.args[0] for call in self.commands.call_args_list},
                             {"rev-parse", "ls-files", "status", "diff", "cat-file"})

    def test_validate_all_entries_before_starting(self):
        for invalid in ("", "#{id} [FIX] Placeholder", "#2 #3 Two issues", "#1 Bad\nFiles:",
                        DRAFT.replace("#73", "#{id}"), DRAFT.replace("@2", "@7"),
                        DRAFT.replace("@2", "@1"), DRAFT.replace(" @2", ""),
                        DRAFT.replace("@2", "@2,2"), DRAFT.replace("old.py", "../outside"),
                        DRAFT.replace("old.py", "Commit.md"), DRAFT.replace("old.py", "*"),
                        DRAFT + "\n#74 Missing file list\n"):
            with self.subTest(text=invalid):
                self.draft.write_text(invalid)
                with self.assertRaises(ValueError):
                    self.run_pm()
                self.assertEqual(self.draft.read_text(), invalid)
        self.assertNotIn("read-tree", [call.args[0] for call in self.commands.call_args_list])

    def test_single_entry_without_list_omits_drafts_and_nested_repositories(self):
        self.status += b"?? commit-changes.md\0"
        self.draft.write_text("#2 [FIX] Single entry\n")
        self.run_pm()
        self.assertEqual(self.commits[0][1], {"shared.py", "login form.py", "old.py", "unrelated.py"})

    def test_splitting_keeps_unassigned_edits_out_and_preserves_line_endings(self):
        self.original = b"old\r\nkeep\r\nlast\r\n"
        self.final = b"new\r\nkeep\r\n"
        self.draft.write_text("#20 First edit only\nFiles:\n- shared.py @1\n")
        self.run_pm()
        self.assertEqual(self.blobs, [b"new\r\nkeep\r\nlast\r\n"])

    def test_partly_staged_file_is_left_intact(self):
        self.status = self.status.replace(b" M shared.py", b"MM shared.py")
        with self.assertRaisesRegex(ValueError, "partly staged"):
            self.run_pm()
        self.assertEqual(self.draft.read_text(), DRAFT)
        self.assertFalse(self.commits)

    def test_unselected_edits_of_a_staged_file_stay_staged(self):
        self.status = self.status.replace(b" M shared.py", b"M  shared.py")
        self.draft.write_text("#20 Delete one line\nFiles:\n- shared.py @2\n")
        self.run_pm()
        self.assertEqual(self.blobs, [b"keep\nstay\nold"])
        self.assertFalse(self.resets)

    def test_a_draft_cannot_replace_a_merge_result(self):
        Path("metadata").mkdir()
        Path("metadata/MERGE_HEAD").touch()
        with self.assertRaisesRegex(ValueError, "merge"):
            self.run_pm()
        self.assertFalse(self.commits)
        self.assertEqual(self.draft.read_text(), DRAFT)

    def test_two_commits_can_reference_one_issue(self):
        self.draft.write_text(DRAFT.replace("#73", "#42"))
        self.run_pm()
        self.assertEqual([message.split()[0] for message, _ in self.commits], ["#42", "#42"])

    def test_no_issue_keeps_the_title_unnumbered(self):
        self.draft.write_text("[FEATURE] Add logout\n\n- End the session.\n\nFiles:\n- shared.py\n")
        self.run_pm()
        self.assertEqual(self.commits, [("[FEATURE] Add logout\n\n- End the session.\n", {"shared.py"})])

    def test_numbered_and_unnumbered_entries_can_share_a_file(self):
        for first, second in (("#42 ", ""), ("", "#73 "), ("", "")):
            with self.subTest(first=first, second=second):
                self.commits.clear()
                self.draft.write_text(DRAFT.replace("#42 ", first).replace("#73 ", second))
                self.run_pm()
                self.assertEqual([message.splitlines()[0] for message, _ in self.commits],
                                 [first + "[FIX] Repair login", second + "[FEATURE] Add logout"])

    def test_file_list_does_not_default_to_everything_when_lowercase(self):
        self.draft.write_text("#20 Remove old file\nfiles:\n- old.py\n")
        self.run_pm()
        self.assertEqual(self.commits[0][1], {"old.py"})


if __name__ == "__main__":
    unittest.main()
