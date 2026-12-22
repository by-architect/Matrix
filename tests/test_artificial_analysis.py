"""Offline checks for the AI models room. Run with pmc limited python3 -I tests/test_artificial_analysis.py."""

from pathlib import Path
import re
import subprocess
import sys
from types import ModuleType
import unittest
from unittest.mock import AsyncMock, Mock, patch


def load_script(name):
    """Evaluate the same Python source that the Nix module installs."""
    folder = Path(__file__).resolve().parents[1] / "modules/server/synapse"
    expr = f"import ./{name}.nix {{ pkgs.writeText = name: text: text; }}"
    source = subprocess.check_output(
        ["nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--raw", "-E", expr],
        cwd=folder, text=True)
    module = ModuleType(name)
    module.__file__ = str(folder / (name + ".nix"))
    exec(compile(source, module.__file__, "exec"), module.__dict__)
    return module


with patch.dict(sys.modules, aiohttp=Mock()), patch.object(sys, "path", sys.path.copy()):
    sys.modules["matrix_client"] = load_script("matrix-client-lib")
    aa = load_script("artificial-analysis-script")


def model(name, score=None, speed=None, price=None):
    return {
        "id": name, "name": name,
        "evaluations": {"artificial_analysis_intelligence_index": score},
        "performance": {"median_output_tokens_per_second": speed},
        "pricing": {"price_1m_input_tokens": price, "price_1m_output_tokens": price},
    }


class Rankings(unittest.TestCase):
    def test_prices_and_speed_on_both_api_tiers(self):
        item = model("Example", 60, 50)
        item["pricing"] = {"price_1m_input_tokens": 1, "price_1m_output_tokens": 5}
        self.assertEqual(aa.blended_price(item), 2)
        self.assertEqual(aa.price_performance(item), 30)
        self.assertEqual(aa.output_speed(item), 50)
        item["pricing"]["price_1m_blended_3_to_1"] = 3
        item["performance_v3"] = {"mean_output_tokens_per_second": 40}
        self.assertEqual(aa.price_performance(item), 20)
        self.assertEqual(aa.output_speed(item), 40)

    def test_missing_prices_and_free_models(self):
        missing = model("Missing")
        missing["pricing"]["price_1m_input_tokens"] = 1
        ranks = aa.LanguageRanks([missing, model("Free", 42, price=0)])
        self.assertEqual(set(ranks.leaders), {":free"})
        self.assertEqual(ranks.membership(":free"), ["Cheapest", "Most intelligent"])

    def test_ties_count_each_model_once_and_stop_at_ten(self):
        models = [model(f"Model {i:02}", 50, 10, 2) for i in range(12)]
        models.append(model("Model 00 (High)", 60, 5, 9))
        ranks = aa.LanguageRanks(models)
        self.assertEqual(ranks.leaders, aa.LanguageRanks(models[::-1]).leaders)
        self.assertEqual(len(ranks.places), 12)
        self.assertEqual(len(ranks.leaders), 10)
        self.assertEqual([r.place for r in ranks.leaders[":model 09"]], [10] * 4)
        self.assertNotIn(":model 10", ranks.leaders)


class Room(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.config = dict(owners=["@owner:test"], intervalSeconds=10800, media=[],
                           initialModels=0, scoreWaitHours=72, followDays=7)
        self.state = aa.State(":memory:")
        self.addCleanup(self.state.db.close)
        self.state.set("room_id", "!models:test")
        self.api = Mock(remaining=None)
        self.models = [model(f"Base {i:02}", 90 - i, 100 - i, i + 1) for i in range(12)]
        self.matrix = aa.Bot(None, "https://example.invalid", "@models:test", None)
        self.messages = []

        async def capture(method, path, *, json_body):
            self.assertEqual(method, "PUT")
            self.assertIn("/send/m.room.message/", path)
            self.messages.append(json_body)
            return {"event_id": f"${self.matrix.next_txn()}"}

        self.matrix._request = capture

    async def check(self):
        # A fresh bridge on every check must remember the previous membership.
        self.messages.clear()
        self.api.pages = AsyncMock(return_value=({}, self.models))
        await aa.Bridge(self.config, self.state, self.api, self.matrix).check(aa.LANGUAGE)
        self.api.pages.assert_awaited_once()

    def assert_alert(self, message):
        self.assertEqual(message["msgtype"], "m.text")
        self.assertEqual(message["m.mentions"], {"user_ids": self.config["owners"]})
        self.assertNotIn("m.relates_to", message)

    def assert_quiet(self, message):
        self.assertEqual(message["msgtype"], "m.notice")
        self.assertEqual(message["m.mentions"], {})

    async def test_first_summary_only_once(self):
        self.config["initialModels"] = 3
        await self.check()
        self.assertEqual(len(self.messages), 4)
        for message in self.messages[:-1]:
            self.assert_quiet(message)
        summary = self.messages[-1]
        self.assert_alert(summary)
        self.assertIn("Top 10", summary["body"])
        self.assertEqual(summary["body"].count("#10 "), 4)
        self.assertNotIn("Base 10", summary["body"])
        self.assertEqual(len(set(re.findall('data-mx-color="(#[a-f0-9]+)"', summary["formatted_body"]))), 4)
        self.models.reverse()
        await self.check()
        self.assertEqual(self.messages, [])

    async def test_existing_room_and_changes_within_top_ten(self):
        self.state.add_models(aa.LANGUAGE, [m["id"] for m in self.models], 1, aa.SEEDED)
        await self.check()
        self.assertEqual(len(self.messages), 1)
        self.assert_alert(self.messages[0])
        self.models[5]["performance_v3"] = {"mean_output_tokens_per_second": 200}
        await self.check()
        self.assertEqual(self.messages, [])

    async def test_summary_ranks_across_pages_and_escapes_names(self):
        api = aa.Api(None, None)
        api.get = AsyncMock(side_effect=[
            {"data": self.models, "pagination": {"has_more": True}},
            {"data": [model("A < B", 98, 300, 0.1)]},
        ])
        await aa.Bridge(self.config, self.state, api, self.matrix).check(aa.LANGUAGE)
        summary, = self.messages
        self.assert_alert(summary)
        self.assertEqual(summary["body"].count("#1 A < B"), 4)
        self.assertEqual(summary["formatted_body"].count("#1 A &lt; B"), 4)
        self.assertNotIn("Base 09", summary["body"])

    async def test_one_alert_for_several_categories_and_settings(self):
        await self.check()
        self.models.extend([model("New & <fast> (High)", 95, 20, 5),
                            model("New & <fast> (Low)", 55, 250, 0.1),
                            model("Ordinary", 20, 5, 50)])
        await self.check()
        alert, quiet = self.messages
        self.assert_alert(alert)
        self.assert_quiet(quiet)
        self.assertIn("Fastest #1 (Low, 250 tokens/s)", alert["body"])
        self.assertIn("Cheapest #1", alert["body"])
        self.assertIn("Best price/performance #1 (Low, 550 points/$)", alert["body"])
        self.assertIn("Most intelligent #1", alert["body"])
        self.assertIn("New &amp; &lt;fast&gt;", alert["formatted_body"])
        self.assertEqual(alert["formatted_body"].count("data-mx-color"), 4)
        self.assertNotIn("data-mx-color", quiet["formatted_body"])
        await self.check()
        self.assertEqual(self.messages, [])

    async def test_late_speed_alert_and_quiet_edits(self):
        await self.check()
        item = model("Late", 40)
        self.models.append(item)
        await self.check()
        self.assert_quiet(self.messages[0])
        item["performance_v3"] = {"mean_output_tokens_per_second": 101}
        await self.check()
        alert, edit = self.messages
        self.assert_alert(alert)
        self.assertIn("#1 Late", alert["body"])
        self.assert_quiet(edit)
        self.assertIn("Fastest #1", edit["m.new_content"]["body"])
        item["performance_v3"]["mean_output_tokens_per_second"] = 99.5
        await self.check()
        edit, = self.messages
        self.assert_quiet(edit)
        self.assertIn("Fastest #2", edit["m.new_content"]["body"])

    async def test_top_speed_does_not_wait_for_intelligence(self):
        await self.check()
        self.models.extend([model("Speedy", speed=150), model("Waiting")])
        await self.check()
        alert, = self.messages
        self.assert_alert(alert)
        self.assertIn("Fastest #1", alert["body"])
        self.assertEqual(list(self.state.pending(aa.LANGUAGE)), ["Waiting"])

    async def test_new_setting_of_an_older_model(self):
        await self.check()
        self.models.append(model("Base 00 (Low)", 20, 25, 0.01))
        await self.check()
        message, = self.messages
        self.assert_quiet(message)
        self.assertIn("intelligence: 90 (#1 of 12)", message["body"])
        self.assertIn("Cheapest #1 (Low, $0.01 per 1M tokens)", message["body"])

    async def test_reentry_and_rank_only_changes(self):
        await self.check()
        self.models.append(model("Edge", 10, 91.5))
        await self.check()
        self.assertIn("Fastest #10", self.messages[0]["body"])
        self.models[10]["performance"] = {"median_output_tokens_per_second": 95.5}
        await self.check()
        alert, edit = self.messages
        self.assert_alert(alert)
        self.assertIn("Base 10", alert["body"])
        self.assertNotIn("Edge", alert["body"])
        self.assert_quiet(edit)
        self.assertNotIn("Fastest", edit["m.new_content"]["body"])
        self.models[10]["performance"] = None
        await self.check()
        alert, edit = self.messages
        self.assert_alert(alert)
        self.assertIn("#10 Edge", alert["body"])
        self.assert_quiet(edit)
        self.assertIn("Fastest #10", edit["m.new_content"]["body"])

    async def test_failed_send_retries_only_undelivered_alerts(self):
        await self.check()
        self.models.extend([model("A", 95), model("B", 96)])
        send = self.matrix._request

        async def fail_second(*args, **kwargs):
            if self.messages:
                raise RuntimeError("unavailable")
            return await send(*args, **kwargs)

        with patch.object(self.matrix, "_request", fail_second):
            with self.assertRaisesRegex(RuntimeError, "unavailable"):
                await self.check()
        self.assert_alert(self.messages[0])
        await self.check()
        alert, = self.messages
        self.assert_alert(alert)
        self.assertEqual(alert["body"].splitlines()[0], "B")

    async def test_media_does_not_participate_in_language_rankings(self):
        await self.check()
        saved = self.state.get("top_ten")
        self.messages.clear()
        self.config.update(media=["text-to-image"], mediaIntervalSeconds=86400)
        self.state.add_models("text-to-image", ["old"], 1, aa.SEEDED)
        self.api.get = AsyncMock(return_value={"data": [dict(model("Image"), elo=1200)]})
        await aa.Bridge(self.config, self.state, self.api, self.matrix).check("text-to-image")
        post, = self.messages
        self.assertIn("elo: 1,200 (#1 of 1)", post["body"])
        self.assertEqual(post["m.mentions"], {})
        self.assertEqual(self.state.get("top_ten"), saved)


if __name__ == "__main__":
    unittest.main()
