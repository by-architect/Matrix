"""Check the default instructions using temporary Claude and Codex homes."""
from pathlib import Path
import runpy
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
PM = ROOT / "matrix/home/project-manager"
WORKFLOW = PM / "agent-workflow.md"
instructions = runpy.run_path(ROOT / "modules/home-manager/apps/codex/merge-instructions.py")
sys.path.insert(0, str(PM))
import pm_commit


class AgentWorkflowTest(unittest.TestCase):
    def setUp(self):
        home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.claude = home / ".claude/CLAUDE.md"
        self.codex = home / ".codex/AGENTS.md"

    def install(self):
        instructions["install"](WORKFLOW, self.claude, self.codex)

    def test_fresh_install_shares_rules_and_is_repeatable(self):
        self.install()
        self.assertTrue(self.codex.is_symlink())
        self.assertTrue(self.codex.samefile(self.claude))
        previous = self.codex.read_bytes()
        self.install()
        self.assertEqual(previous, self.codex.read_bytes())
        self.assertEqual(self.codex.read_text().count(WORKFLOW.read_text()), 1)

    def test_migrate_only_the_old_section_and_keep_separate_codex_rules(self):
        self.claude.parent.mkdir()
        self.codex.parent.mkdir()
        other_rules = "# End-of-turn explanation\n\nKeep this.\n\n# Personal\nAlso keep this.\n"
        self.claude.write_text("# Git commit & README draft workflow\n\n## commit-changes.md file\n\n"
                               "```\n#{id} [FIX] Old placeholder\n```\n\n" + other_rules)
        self.codex.write_text("# Personal\nCodex only\n")
        self.codex.chmod(0o600)
        self.install()
        self.assertFalse(self.codex.is_symlink())
        self.assertEqual(self.codex.stat().st_mode & 0o777, 0o600)
        self.assertTrue(self.claude.read_text().endswith(other_rules))
        self.assertNotIn("{id}", self.claude.read_text())
        self.assertNotIn("Codex only", self.claude.read_text())
        self.assertTrue(self.codex.read_text().endswith("# Personal\nCodex only\n"))
        for path in (self.claude, self.codex):
            self.assertIn(WORKFLOW.read_text(), path.read_text())

    def test_refresh_only_replaces_marked_text(self):
        merge = instructions["merge"]
        before = "Custom rules\n\n"
        text = before + merge("Other rules\n", "Previous instructions")
        self.assertEqual(merge(text, "New instructions"), before + merge("Other rules\n", "New instructions"))
        with self.assertRaises(ValueError):
            merge(text.replace(instructions["END"], ""), "New instructions")

    def test_workflow_example_is_a_valid_mixed_draft(self):
        draft = WORKFLOW.read_text().split("```md\n")[1].split("```")[0]
        first, second = pm_commit.parse_draft(draft)
        self.assertTrue(first.message.startswith("[FEATURE] "))
        self.assertTrue(second.message.startswith("#42 [FIX] "))
        self.assertEqual(first.files["src/session.py"], [1, 3])
        self.assertEqual(second.files["src/session.py"], [2])


if __name__ == "__main__":
    unittest.main()
