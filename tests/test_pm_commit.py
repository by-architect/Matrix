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
        self.index = None
        self.auto_merge = b""
        self.manual = b""
        self.marker_size = b"unspecified"
        self.staged_markers = False
        self.untouched = set()
        self.output = self.enterContext(redirect_stdout(StringIO()))
        self.commands = self.enterContext(patch.object(pm, "git", side_effect=self.git))

    def git(self, command, *args, index=None, data=None):
        if command == "rev-parse":
            return {("--show-toplevel",): bytes(Path.cwd()), ("--absolute-git-dir",): b"metadata",
                    ("--git-path", "index"): b"metadata/index\n",
                    ("--revs-only", "AUTO_MERGE^{tree}"): self.auto_merge,
                    ("--revs-only", "HEAD"): b"HEAD"}[args]
        if command == "ls-files":
            return b""
        if command == "status":
            return self.status
        if command == "check-attr":
            self.assertEqual(args[:-1], ("-z", "conflict-marker-size", "--"))
            return args[-1].encode() + b"\0conflict-marker-size\0" + self.marker_size + b"\0"
        if command == "-c":
            self.assertEqual(args[1:4], ("diff", "--cached", "--check"))
            if self.staged_markers:
                raise subprocess.CalledProcessError(2, ["git", "diff"], output=b"manual.py:1: leftover conflict marker")
            return b""
        if command == "diff":
            if "--cached" in args:
                self.assertIn(self.auto_merge.decode(), args)
                self.assertIn("--diff-filter=u", args)
                return self.manual
            if "--name-only" in args:
                self.assertIn(self.auto_merge.decode(), args)
                return b"\0".join(path.encode() for path in args[args.index("--") + 1:] if path not in self.untouched)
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
            if self.index is None:
                # A merge must start with Git's index, including its staged
                # changes and deletions. Simulate those with a list of paths.
                self.assertTrue(Path("metadata/MERGE_HEAD").is_file())
                self.assertNotEqual(index.resolve(), Path("metadata/index").resolve())
                self.assertEqual(index.read_bytes(), Path("metadata/index").read_bytes())
                self.index = index
                self.selected = index.read_text().splitlines()
            self.assertEqual(index, self.index)
            if command == "update-index":
                self.assertEqual(args[:3], ("--add", "--cacheinfo", "100644"))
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

    def start_merge(self, status, draft, staged=""):
        Path("metadata").mkdir()
        Path("metadata/MERGE_HEAD").touch()
        Path("metadata/index").write_text(staged)
        self.auto_merge = b"a" * 40
        self.status = status
        self.draft.write_text(draft)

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

    def test_merge_preview_and_commit_keep_automatic_changes_and_later_work_separate(self):
        draft = ("[FIX] Resolve merge\n\nFiles:\n- resolved.py\n- new test.py\n\n"
                 "[FIX] Follow up\n\nFiles:\n- next.py\n")
        self.start_merge(b"UU resolved.py\0AM new test.py\0D  old.py\0MM incoming.py\0"
                         b" M next.py\0?? other.py\0", draft, "new test.py\nold.py\nincoming.py\n")
        Path("resolved.py").write_bytes(self.final)
        self.run_pm("--dry-run")
        preview = self.output.getvalue()
        self.assertIn("completes the merge", preview)
        self.assertIn("- old.py\n- incoming.py\n\n[FIX] Follow up", preview)
        self.assertNotIn("other.py", preview)
        self.assertEqual(self.draft.read_text(), draft)
        self.assertLessEqual({call.args[0] for call in self.commands.call_args_list},
                             {"rev-parse", "ls-files", "status", "diff", "check-attr", "-c"})
        self.run_pm()
        self.assertEqual(self.commits, [
            ("[FIX] Resolve merge\n", {"resolved.py", "new test.py", "old.py", "incoming.py"}),
            ("[FIX] Follow up\n", {"next.py"}),
        ])
        self.assertEqual(self.resets, [{"resolved.py", "new test.py"}, {"next.py"}])
        self.assertEqual([call.args[3:] for call in self.commands.call_args_list if call.args[0] == "add"],
                         [("resolved.py", "new test.py"), ("next.py",)])
        self.assertNotIn("read-tree", [call.args[0] for call in self.commands.call_args_list])
        self.assertFalse(self.draft.exists())

    def test_merge_failure_keeps_the_resolution_and_the_whole_draft_for_retry(self):
        draft = "[FIX] Resolve merge\nFiles:\n- shared.py\n"
        self.start_merge(b"AA shared.py\0A  new.py\0", draft, "new.py\n")
        Path("shared.py").write_bytes(self.final)
        self.fail_on = 1
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_pm()
        self.assertEqual(Path("metadata/index").read_text(), "new.py\n")
        self.assertEqual(Path("shared.py").read_bytes(), self.final)
        self.assertEqual(self.draft.read_text(), draft)
        self.assertFalse(self.resets)

    def test_merge_requires_every_conflict_in_the_first_entry_and_checks_markers(self):
        draft = "[FIX] Resolve merge\nFiles:\n- shared.py\n"
        self.start_merge(b"UU shared.py\0", draft)
        for code, content, error in [
            (b"UU", b"<<<<<<< HEAD\n", "markers"),
            (b"AA", b"a\r\n||||||| base\r\n", "markers"),
            (b"UU", b"=======\n", "markers"),
            (b"UU", b">>>>>>> other", "markers"),
            (b"UU", b"image\0data", "binary"),
            (b"UD", b"ours", "manually"),
            (b"DD", b"", "manually"),
        ]:
            with self.subTest(code=code, content=content):
                self.status = code + b" shared.py\0"
                Path("shared.py").write_bytes(content)
                with self.assertRaisesRegex(ValueError, error):
                    self.run_pm()
        self.marker_size = b"5"
        self.status = b"UU shared.py\0"
        Path("shared.py").write_bytes(b"<<<<< HEAD\n")
        with self.assertRaisesRegex(ValueError, "markers"):
            self.run_pm("--dry-run")
        self.status = b"UU missing.py\0 M shared.py\0"
        with self.assertRaisesRegex(ValueError, "missing.py.*first entry"):
            self.run_pm()
        self.assertFalse(self.commits)
        self.assertEqual(self.draft.read_text(), draft)
        self.assertIsNone(self.index)

    def test_merge_can_split_a_resolution_only_with_all_edits_accounted_for(self):
        draft = ("[FIX] Merge\nFiles:\n- shared.py @1,3\n\n"
                 "[FIX] Next\nFiles:\n- shared.py @2\n")
        self.start_merge(b"UU shared.py\0", draft)
        Path("shared.py").write_bytes(self.final)
        self.draft.write_text(draft.replace("@1,3", "@1"))
        with self.assertRaisesRegex(ValueError, "every edit"):
            self.run_pm()
        self.draft.write_text(draft)
        self.run_pm()
        self.assertEqual(self.blobs, [b"insert\nkeep\nremove\nstay\nnew", self.final])
        self.assertEqual(self.resets, [{"shared.py"}, {"shared.py"}])

    def test_merge_does_not_choose_a_side_for_an_untouched_markerless_conflict(self):
        self.start_merge(b"UU shared.py\0", "[FIX] Merge\nFiles:\n- shared.py\n")
        self.untouched.add("shared.py")
        Path("shared.py").write_text("our version")
        with self.assertRaisesRegex(ValueError, "unchanged conflict"):
            self.run_pm()
        self.assertFalse(self.commits)

    def test_merge_rejects_unlisted_manual_staging_or_partly_staged_work(self):
        self.start_merge(b"M  manual.py\0 M next.py\0", "[FIX] Merge\nFiles:\n- next.py\n")
        self.manual = b"manual.py\0"
        with self.assertRaisesRegex(ValueError, "staged file manual.py"):
            self.run_pm()
        self.draft.write_text("[FIX] Merge\nFiles:\n- manual.py\n")
        self.status = b"MM manual.py\0"
        with self.assertRaisesRegex(ValueError, "partly staged"):
            self.run_pm()
        self.status = b"M  manual.py\0"
        self.manual = b""
        self.staged_markers = True
        with self.assertRaisesRegex(ValueError, "markers"):
            self.run_pm()
        self.assertFalse(self.commits)

    def test_merge_accepts_a_staged_resolution_identical_to_head(self):
        self.start_merge(b"", "[FIX] Keep our version\nFiles:\n- shared.py\n")
        self.manual = b"shared.py\0"
        self.run_pm()
        self.assertEqual(self.commits, [("[FIX] Keep our version\n", set())])
        self.assertFalse(self.resets)

    def test_already_staged_merge_can_commit_without_restaging(self):
        self.start_merge(b"M  shared.py\0", "[FIX] Merge\nFiles:\n- shared.py\n", "shared.py\n")
        self.auto_merge = b""
        self.run_pm()
        self.assertEqual(self.commits, [("[FIX] Merge\n", {"shared.py"})])
        self.assertFalse(self.resets)
        self.assertNotIn("add", [call.args[0] for call in self.commands.call_args_list])

    def test_cherry_pick_and_revert_still_require_manual_completion(self):
        Path("metadata").mkdir()
        for operation in ("CHERRY_PICK_HEAD", "REVERT_HEAD"):
            marker = Path("metadata", operation)
            marker.touch()
            with self.assertRaisesRegex(ValueError, "cherry-pick or revert"):
                self.run_pm("--dry-run")
            marker.unlink()
        self.assertFalse(self.commits)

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
