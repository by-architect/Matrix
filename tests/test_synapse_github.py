"""Test GitHub room comments with sample repositories and no live requests."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from types import ModuleType, SimpleNamespace
import unittest
from unittest.mock import AsyncMock, Mock, patch


ROOT = Path(__file__).resolve().parents[1]


def evaluate(expr, vault="/nonexistent"):
    return json.loads(subprocess.check_output(
        ["nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--json", "-E", expr],
        cwd=ROOT, env={**os.environ, "MATRIX_VAULT_FILE": str(vault)}))


configs = evaluate("import ./tests/synapse-github-test.nix")
source = evaluate("import ./modules/server/synapse/github-script.nix { pkgs.writeText = _: text: text; }")
bridge = ModuleType("github_bridge")
with patch.dict(sys.modules, aiohttp=Mock(), matrix_client=SimpleNamespace(Matrix=object)):
    exec(compile(source, "github-script.nix", "exec"), bridge.__dict__)


def comment(ident, number=5, *, pull=False, bot=False):
    return {
        "id": ident, "user": {"type": "Bot" if bot else "User", "login": "reader"},
        "body": f"Reply {ident} <here>", "created_at": f"2026-01-01T00:00:{ident:02}Z",
        "issue_url": f"https://api.github.com/repos/Example/App/issues/{number}",
        "html_url": f"https://github.com/Example/App/{'pull' if pull else 'issues'}/{number}#issuecomment-{ident}",
    }


class IssueComments(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.cfg = configs["owned"]
        self.links = {link["key"]: link for link in self.cfg["links"]}
        self.link = self.links["example/app:comments"]
        self.state = bridge.State("", dry_run=True)
        self.addCleanup(self.state.db.close)
        self.state.put("room_id", "!github:test")
        self.github = SimpleNamespace(get=AsyncMock())
        self.room = bridge.Bridge(self.cfg, self.state, self.github)
        self.post = AsyncMock()
        self.room.ready[self.link["user"]] = SimpleNamespace(send_html=self.post)

    def test_mjolnir_uses_configured_accounts_or_login(self):
        expr = """
          let
            host = import ./hosts/mjolnir;
            cfg = host (builtins.mapAttrs (_: _: {}) (builtins.functionArgs host));
          in cfg.services.synapse.bridges.github.issueCommentOwners
        """
        with tempfile.TemporaryDirectory() as folder:
            sample = Path(folder) / "settings.json"
            for accounts in (["Example", "Team"], []):
                sample.write_text(json.dumps({"version": 3, "items": {
                    "matrix-system-services": {"settings": json.dumps({"githubOwners": accounts})},
                    "matrix-system-accounts": {"settings": json.dumps({"gitItem": "example.invalid"})},
                    "example.invalid": {"user": "Example"},
                }}))
                self.assertEqual(evaluate(expr, sample), accounts or ["Example"])

    def test_only_listed_repositories_of_matching_owners(self):
        self.assertEqual(len(self.links), len(self.cfg["links"]))
        added = set(self.links) - {link["key"] for link in configs["disabled"]["links"]}
        self.assertEqual(added, {"example/app:comments", "example/releases:comments", "team/library:comments"})
        self.assertTrue(all(self.links[key]["issuesOnly"] for key in added))
        self.assertFalse(self.links["example/mixed:comments"]["issuesOnly"])
        self.assertEqual(self.link["user"], self.links["example/app:issues"]["user"])

    async def test_newest_issue_reply_and_no_repeat(self):
        rows = [comment(5, pull=True), comment(4, bot=True), comment(3, number=42),
                comment(2), comment(1)]
        self.github.get.side_effect = [(200, "first", json.dumps(rows)),
                                       (200, None, '{"title":"A & B"}'),
                                       (200, "next", json.dumps(rows))]
        self.assertEqual(await self.room.poll(self.link), 1)
        self.assertEqual(await self.room.poll(self.link), 0)
        self.post.assert_awaited_once()
        room, plain, html = self.post.await_args.args
        self.assertEqual(room, "!github:test")
        self.assertEqual(plain, "reader -> commented on issue #5\nA & B\nReply 2 <here>\n" + rows[3]["html_url"])
        self.assertIn("Reply 2 &lt;here&gt;", html)
        self.assertIn("<b>A &amp; B</b>", html)
        self.assertIn(rows[3]["html_url"], html)
        self.assertEqual(self.post.await_args.kwargs["msgtype"], "m.notice")
        self.assertIn("/repos/Example/App/issues/comments?", self.github.get.await_args.args[0])
        self.assertEqual(self.github.get.await_args.args[1], "first")

    async def test_followed_issue_only_posts_through_its_timeline(self):
        follow = self.links["follow:example/app#42"]
        for link in [self.link, follow]:
            self.state.save_link(link["key"], primed=1, primed_at=1)
        row = comment(6, number=42)
        self.github.get.side_effect = [
            (200, None, json.dumps([row])),
            (200, None, '{"title":"Followed","state":"open"}'),
            (200, None, json.dumps([dict(row, event="commented")]))]
        self.assertEqual(await self.room.poll(self.link), 0)
        self.assertEqual(await self.room.poll(follow), 1)
        self.post.assert_awaited_once()
        self.assertIn("commented on issue #42", self.post.await_args.args[1])
        self.room.followed_issues.clear()
        self.github.get.side_effect = [(200, None, json.dumps([row]))]
        self.assertEqual(await self.room.poll(self.link), 0)

    def test_mixed_comments_keep_pull_requests(self):
        raw = json.dumps([comment(3, pull=True), comment(2), comment(1, bot=True)])
        items = bridge.comment_items(raw, "comments")
        self.assertEqual([item["pull"] for item in items], [True, False])

    async def test_after_start_only_new_replies_are_posted(self):
        self.state.save_link(self.link["key"], primed=1, primed_at=1)
        self.room.titles[("example/app", 5)] = "Already known"
        rows = [comment(4), comment(3, pull=True), comment(2)]
        self.github.get.return_value = (200, "list", json.dumps(rows))
        self.assertEqual(await self.room.poll(self.link), 2)
        self.github.get.assert_awaited_once()
        self.assertIn("Reply 2", self.post.await_args_list[0].args[1])
        self.assertIn("Reply 4", self.post.await_args_list[1].args[1])


if __name__ == "__main__":
    unittest.main()
