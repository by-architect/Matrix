# artificial-analysis-script — the Python program behind artificial-analysis.nix.
#
# Logs in as a normal Matrix user, makes the "AI models" room and posts each
# model Artificial Analysis lists that it has not posted before.
# Inside this Nix string, '' is written ''' and ${ is written ''${.
{ pkgs }:

pkgs.writeText "bridge.py" ''
#!/usr/bin/env python3
"""Post every new AI model that Artificial Analysis lists into one Matrix room.

Artificial Analysis (https://artificialanalysis.ai/) benchmarks AI models and
publishes the results through an API. A free key gives each language model's
Intelligence, Coding and Agentic indexes and the six capability indexes, what
running the Intelligence Index cost, the prices, the speed and the latency. A
Pro key adds the single benchmarks, the hallucination rate (AA-Omniscience),
the tokens the index took, the context window and the model's size, and those
are shown whenever the answer has them. Image, video, speech and music models
come with their arena score, for the lists named in `media`.

The bridge never reads the room. Each check fetches a whole list and posts
new models. The first language check posts the newest few and one summary
of the ten fastest, cheapest, best value and most intelligent models. An
existing room gets the summary once too. After that only entries into a top
ten mention the owners, including older models with new measurements.

The settings of one model ("(High)", "(Low)", ...) are one message: the best
setting's numbers, and the other settings' scores on one line. A message is
edited for `followDays` while Artificial Analysis fills in what it did not
have yet. A language model without an Intelligence score waits up to
`scoreWaitHours` unless it already ranks for speed or price.

The free key allows 100 requests a day (one per 200 language models, one per
media list), so the time of each list's last check is kept in the state, and a
restart does not check again before it is due.
"""

import argparse
import asyncio
import bisect
import json
import logging
import math
import os
import re
import sqlite3
import sys
import time
import urllib.parse

from html import escape
from typing import NamedTuple

import aiohttp

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from matrix_client import Matrix

log = logging.getLogger("artificial-analysis")

API = "https://artificialanalysis.ai/api/v2"
SITE = "https://artificialanalysis.ai"
USER_AGENT = "matrix-artificial-analysis-bridge"

LANGUAGE = "language"

# Each media list: its free endpoint, its page on the site, and its name in a
# message. The keys are the names `media` takes.
MEDIA = {
    "text-to-image": ("/media/text-to-image/models/free",
                      "/image/leaderboard/text-to-image", "text to image"),
    "image-editing": ("/media/image-editing/models/free",
                      "/image/leaderboard/editing", "image editing"),
    "text-to-video": ("/media/text-to-video/models/free",
                      "/video/leaderboard/text-to-video", "text to video"),
    "image-to-video": ("/media/image-to-video/models/free",
                       "/video/leaderboard/image-to-video", "image to video"),
    "text-to-video-audio": ("/media/text-to-video-audio/models/free",
                            "/video/leaderboard/text-to-video?audio-output=true",
                            "text to video with sound"),
    "image-to-video-audio": ("/media/image-to-video-audio/models/free",
                             "/video/leaderboard/image-to-video?audio-output=true",
                             "image to video with sound"),
    "text-to-speech": ("/media/text-to-speech/models/free",
                       "/text-to-speech/leaderboard/provider-voice", "text to speech"),
    "speech-to-speech": ("/media/speech-to-speech/models/free",
                         "/speech-to-speech", "speech to speech"),
    "speech-to-text": ("/media/speech-to-text/models/free",
                       "/speech-to-text/non-streaming", "speech to text"),
    "music-instrumental": ("/media/music/instrumental/models/free",
                           "/music/leaderboard/instrumental", "instrumental music"),
    "music-vocals": ("/media/music/with-vocals/models/free",
                     "/music/leaderboard/vocals", "music with vocals"),
}

# What a media list is ranked by, and whether lower is better. Everything
# else is an arena, ranked by Elo.
MEDIA_SCORE = {
    "speech-to-text": ("aa_wer_index", True),
    "speech-to-speech": ("bba_score", False),
}

INDEXES = (
    ("coding", "artificial_analysis_coding_index"),
    ("agentic", "artificial_analysis_agentic_index"),
)

CAPABILITIES = (
    ("finance", "artificial_analysis_finance_and_accounting_index"),
    ("strategy", "artificial_analysis_strategy_and_ops_index"),
    ("legal", "artificial_analysis_legal_index"),
    ("health", "artificial_analysis_healthcare_and_medical_index"),
    ("engineering", "artificial_analysis_engineering_index"),
    ("economics", "artificial_analysis_economics_index"),
)

# Pro keys only. Shares from 0 to 1, shown as percentages.
BENCHMARKS = (
    ("GPQA Diamond", "gpqa_diamond"),
    ("HLE", "hle"),
    ("SciCode", "scicode"),
    ("Terminal-Bench 2.1", "terminalbench_v2_1"),
    ("Terminal-Bench 4.0", "terminalbench_v4_0"),
    ("τ³-Banking", "tau_banking"),
    ("AA-LCR", "aa_lcr"),
    ("CritPt", "critpt"),
    ("IFBench", "ifbench"),
    ("MMMU-Pro", "mmmu_pro"),
)

# The language list comes 200 to a page; this only stops a list that never
# says it has ended.
MAX_PAGES = 50

# More new models than this in one check is a list that changed under us
# (new IDs, a list put back), not a week of releases: only the newest this
# many are posted, the rest are recorded.
MAX_NEW = 10

# How often the loop looks whether a list is due. Checks themselves follow
# intervalSeconds and mediaIntervalSeconds.
TICK = 300

# A list that could not be fetched (no network yet after a boot, the API down
# for a moment) is tried again this soon rather than a whole interval later.
RETRY = 1800

# event_id of a model that was listed before the bridge first looked: it is
# never posted.
SEEDED = "-"

SCHEMA = """
CREATE TABLE IF NOT EXISTS kv (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

-- Every model ever listed, per list. event_id is NULL while the model waits
-- to be posted, SEEDED when it was there before the bridge, and otherwise the
-- message that shows it.
CREATE TABLE IF NOT EXISTS models (
    source     TEXT NOT NULL,
    model_id   TEXT NOT NULL,
    first_seen INTEGER NOT NULL,
    event_id   TEXT,
    PRIMARY KEY (source, model_id)
);

-- The messages still kept up to date (the last followDays), with the text
-- each one shows now.
CREATE TABLE IF NOT EXISTS posts (
    event_id  TEXT PRIMARY KEY,
    room_id   TEXT NOT NULL,
    source    TEXT NOT NULL,
    group_key TEXT NOT NULL,
    model_ids TEXT NOT NULL,
    posted_at INTEGER NOT NULL,
    body      TEXT NOT NULL
);
"""


# --------------------------------------------------------------------------- state


class State:
    def __init__(self, path):
        self.db = sqlite3.connect(path)
        self.db.executescript(SCHEMA)
        self.db.commit()

    def get(self, key, default=None):
        row = self.db.execute("SELECT value FROM kv WHERE key = ?", (key,)).fetchone()
        return row[0] if row else default

    def set(self, key, value):
        self.db.execute("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)",
                        (key, str(value)))
        self.db.commit()

    def known(self, source):
        return {row[0] for row in self.db.execute(
            "SELECT model_id FROM models WHERE source = ?", (source,))}

    def pending(self, source):
        """{model_id: first seen} of the models not posted yet."""
        return dict(self.db.execute(
            "SELECT model_id, first_seen FROM models WHERE source = ? AND event_id IS NULL",
            (source,)))

    def add_models(self, source, ids, at, event_id=None):
        self.db.executemany(
            "INSERT OR IGNORE INTO models (source, model_id, first_seen, event_id) "
            "VALUES (?, ?, ?, ?)",
            [(source, model_id, at, event_id) for model_id in ids])
        self.db.commit()

    def attach(self, source, ids, event_id):
        self.db.executemany(
            "UPDATE models SET event_id = ? WHERE source = ? AND model_id = ?",
            [(event_id, source, model_id) for model_id in ids])
        self.db.commit()

    def add_post(self, event_id, room_id, source, key, ids, body):
        self.db.execute(
            "INSERT OR REPLACE INTO posts VALUES (?, ?, ?, ?, ?, ?, ?)",
            (event_id, room_id, source, key, json.dumps(ids), int(time.time()), body))
        self.db.commit()

    def posts(self, source):
        rows = self.db.execute(
            "SELECT event_id, room_id, group_key, model_ids, body FROM posts "
            "WHERE source = ? ORDER BY posted_at", (source,))
        return [{"event_id": r[0], "room_id": r[1], "group_key": r[2],
                 "model_ids": json.loads(r[3]), "body": r[4]} for r in rows]

    def update_post(self, event_id, ids=None, body=None):
        if ids is not None:
            self.db.execute("UPDATE posts SET model_ids = ? WHERE event_id = ?",
                            (json.dumps(ids), event_id))
        if body is not None:
            self.db.execute("UPDATE posts SET body = ? WHERE event_id = ?", (body, event_id))
        self.db.commit()

    def forget_posts(self, before):
        self.db.execute("DELETE FROM posts WHERE posted_at < ?", (before,))
        self.db.commit()


# --------------------------------------------------------------------------- Artificial Analysis


class ApiError(Exception):
    def __init__(self, status, text, retry_after=None):
        super().__init__(f"HTTP {status}: {text}")
        self.status = status
        self.retry_after = retry_after


class Api:
    """The few Artificial Analysis calls this needs, and the day's requests left."""

    def __init__(self, session, key):
        self.session = session
        self.key = key
        self.remaining = None

    async def get(self, path, **params):
        url = API + path
        if params:
            url += "?" + urllib.parse.urlencode(params)
        headers = {"x-api-key": self.key, "Accept": "application/json"}
        async with self.session.get(
            url, headers=headers, timeout=aiohttp.ClientTimeout(total=60),
        ) as response:
            self.remaining = response.headers.get("X-RateLimit-Remaining", self.remaining)
            if response.status != 200:
                text = " ".join((await response.text()).split())[:300]
                retry = response.headers.get("Retry-After", "")
                raise ApiError(response.status, text, int(retry) if retry.isdigit() else None)
            return await response.json(content_type=None)

    async def pages(self, path):
        """Every page of a list, and the first page's top level (tier, index version)."""
        first, models = None, []
        for page in range(1, MAX_PAGES + 1):
            body = await self.get(path, page=page)
            first = first or body
            models.extend(body.get("data") or [])
            if not (body.get("pagination") or {}).get("has_more"):
                break
        return first, models


# --------------------------------------------------------------------------- Matrix


class Bot(Matrix):
    """The shared client, and the calls this bridge needs beyond it."""

    async def whoami(self):
        return (await self._request("GET", "account/whoami")).get("user_id")

    async def set_display_name(self, name):
        path = f"profile/{urllib.parse.quote(self.user_id)}/displayname"
        try:
            if (await self._request("GET", path)).get("displayname") == name:
                return
        except RuntimeError:
            pass
        # Every room the bot is in gets a member event for this, so only when
        # the name is really different.
        await self._request("PUT", path, json_body={"displayname": name})

    async def set_topic(self, room_id, topic):
        return await self._request(
            "PUT", f"rooms/{urllib.parse.quote(room_id)}/state/m.room.topic/",
            json_body={"topic": topic})

    async def message(self, room_id, body, formatted, *, quiet=False, mentions=(), edit=None):
        """Only new alerts mention owners. Replacing a message stays quiet."""
        content = {
            "msgtype": "m.notice" if quiet else "m.text",
            "body": body,
            "format": "org.matrix.custom.html",
            "formatted_body": formatted,
            "m.mentions": {"user_ids": mentions} if mentions and not edit else {},
        }
        if edit:
            content = {
                **content,
                # What a client without edits shows: the new text, starred.
                "body": "* " + body,
                "formatted_body": "* " + formatted,
                "m.new_content": content,
                "m.relates_to": {"rel_type": "m.replace", "event_id": edit},
            }
        return await self._request(
            "PUT", f"rooms/{urllib.parse.quote(room_id)}/send/m.room.message/{self.next_txn()}",
            json_body=content)


async def connect(session, cfg, state):
    """Log in once, and keep the token in the state.

    A bridge that logs in at every start adds a device to its account each
    time; this one has a single device for as long as the state lives.
    """
    token, user_id = state.get("access_token"), state.get("user_id")
    if token and user_id:
        bot = Bot(session, cfg["homeserver"], user_id, token)
        try:
            if await bot.whoami() == user_id:
                return bot
        except RuntimeError as error:
            if "M_UNKNOWN_TOKEN" not in str(error):
                raise
    bot = await Bot.login(session, cfg["homeserver"], cfg["login"], cfg["password"])
    state.set("access_token", bot.token)
    state.set("user_id", bot.user_id)
    return bot


# --------------------------------------------------------------------------- numbers


def number(value):
    """A score the way the site shows it: at most one decimal."""
    if value is None:
        return None
    text = f"{value:,.1f}"
    return text[:-2] if text.endswith(".0") else text


def figure(value):
    """Any other number: whole when large, three decimals when below one."""
    if value is None:
        return None
    if abs(value) >= 100:
        return f"{value:,.0f}"
    if abs(value) >= 1:
        return number(value)
    return f"{value:.3f}".rstrip("0").rstrip(".")


def money(value):
    if value >= 100:
        text = f"{value:,.0f}"
    elif value >= 0.1 or value == 0:
        text = f"{value:,.2f}"
    else:
        text = f"{value:.4f}".rstrip("0").rstrip(".")
    return "$" + text


def percent(value):
    """A share from 0 to 1 as a percentage (a value over 1 already is one)."""
    if value is None:
        return None
    value = value * 100 if -1 <= value <= 1 else value
    return (f"{value:.1f}" if abs(value) < 10 else f"{value:.0f}") + "%"


def count(value):
    """Tokens and the like: 61.3M, 131K."""
    for size, unit in ((1e9, "B"), (1e6, "M"), (1e3, "K")):
        if value >= size:
            scaled = value / size
            return (f"{scaled:.0f}" if scaled >= 100 else number(scaled)) + unit
    return f"{value:.0f}"


def billions(value):
    """Parameters, given in billions."""
    return number(value / 1000) + "T" if value >= 1000 else number(value) + "B"


def seconds(value):
    if value < 1:
        return f"{value:.2f} s"
    if value >= 120:
        return f"{value / 60:.1f} min"
    return (f"{value:.1f}" if value < 10 else f"{value:.0f}") + " s"


# The place in a message, "(#5 of 698)": every new model moves it, which on
# its own is no reason to edit a message.
PLACE = re.compile(r" \(#\d+ of \d+(, lower is better)?\)")


def rank_of(value, ordered, lower_is_better=False):
    """(place, out of how many) of a score among a list's sorted scores."""
    if lower_is_better:
        better = bisect.bisect_left(ordered, value)
    else:
        better = len(ordered) - bisect.bisect_right(ordered, value)
    return better + 1, len(ordered)


# --------------------------------------------------------------------------- language models


def intelligence(model):
    return (model.get("evaluations") or {}).get("artificial_analysis_intelligence_index")


def base_name(name):
    """A model's name without its setting: "GPT-6.1 Sol (High)" -> "GPT-6.1 Sol"."""
    return re.sub(r"\s*\([^()]*\)\s*$", "", name).strip() or name


def setting(name):
    match = re.search(r"\(([^()]*)\)\s*$", name)
    return match.group(1).strip() if match else None


def group_key(source, model):
    """Which message a model belongs in: its settings share one."""
    if source != LANGUAGE:
        return model["id"]
    creator = (model.get("model_creator") or {}).get("id") or ""
    return creator + ":" + base_name(model["name"]).lower()


def best(members):
    scored = [m for m in members if intelligence(m) is not None]
    if scored:
        return min(scored, key=lambda m: (-intelligence(m), m["id"]))
    return min(members, key=lambda m: (len(m["name"]), m["id"]))


def output_speed(model):
    speed = (model.get("performance_v3") or {}).get("mean_output_tokens_per_second")
    if speed is None:
        speed = (model.get("performance") or {}).get("median_output_tokens_per_second")
    return speed


def blended_price(model):
    """Dollars per million tokens at Artificial Analysis's 3:1 input/output mix."""
    pricing = model.get("pricing") or {}
    price = pricing.get("price_1m_blended_3_to_1")
    if price is not None:
        return price
    # Free keys only get the two separate prices.
    incoming = pricing.get("price_1m_input_tokens")
    outgoing = pricing.get("price_1m_output_tokens")
    if incoming is not None and outgoing is not None and min(incoming, outgoing) >= 0:
        return (3 * incoming + outgoing) / 4


def price_performance(model):
    score, price = intelligence(model), blended_price(model)
    # Free models compete on price, but have no meaningful score per dollar.
    if score is not None and price is not None and price > 0:
        return score / price


def price_text(pricing):
    parts = []
    if pricing.get("price_1m_input_tokens") is not None:
        parts.append(money(pricing["price_1m_input_tokens"]) + " input")
    if pricing.get("price_1m_output_tokens") is not None:
        parts.append(money(pricing["price_1m_output_tokens"]) + " output")
    if not parts:
        return None
    text = " · ".join(parts) + " per 1M tokens"
    if pricing.get("price_1m_cache_hit_tokens") is not None:
        text += " (cached input " + money(pricing["price_1m_cache_hit_tokens"]) + ")"
    return text


def index_cost_text(model):
    total = (model.get("artificial_analysis_intelligence_index_cost") or {}).get("total_cost")
    if total is None:
        return None
    return money(total) + " to run the whole Intelligence Index"


def tokens_text(model):
    counts = model.get("artificial_analysis_intelligence_index_token_counts") or {}
    if counts.get("output_tokens") is None:
        return None
    text = count(counts["output_tokens"]) + " output tokens to run the index"
    if counts.get("reasoning_tokens"):
        text += " (" + count(counts["reasoning_tokens"]) + " of them reasoning)"
    return text


def speed_text(value):
    if value is None:
        return None
    return (f"{value:.0f}" if value >= 10 else f"{value:.1f}") + " tokens/s"


TOP_N = 10
INTELLIGENCE = "Most intelligent"

# Label, colour, measure, whether lower is better, and how to show the result.
CATEGORIES = {
    "Fastest": ("#2684df", output_speed, False, speed_text),
    "Cheapest": ("#159455", blended_price, True, lambda v: money(v) + " per 1M tokens"),
    "Best price/performance": ("#d17a10", price_performance, False, lambda v: figure(v) + " points/$"),
    INTELLIGENCE: ("#a36be0", intelligence, False, number),
}


class Standing(NamedTuple):
    category: str
    place: int
    model: dict
    value: str


class LanguageRanks:
    """Rank each model once per list, using its best setting for that measure."""

    def __init__(self, models):
        self.groups = {}
        for model in models:
            self.groups.setdefault(group_key(LANGUAGE, model), []).append(model)

        self.places, self.leaders = {}, {}
        for category, (_, measure, lower, display) in CATEGORIES.items():
            for place, (value, key, model) in enumerate(self.ranked(measure, lower), 1):
                if category == INTELLIGENCE:
                    self.places[key] = place
                if place <= TOP_N:
                    entry = Standing(category, place, model, display(value))
                    self.leaders.setdefault(key, []).append(entry)

    def ranked(self, measure, lower):
        # Break ties by model key and setting ID, independent of API page order.
        def order(row):
            value, identifier, _ = row
            return (value if lower else -value, identifier)

        rows = []
        for key, members in self.groups.items():
            choices = []
            for model in members:
                value = measure(model)
                if value is not None and math.isfinite(value) and value >= 0:
                    choices.append((value, model["id"], model))
            if choices:
                value, _, winner = min(choices, key=order)
                rows.append((value, key, winner))
        return sorted(rows, key=order)

    def membership(self, key):
        return [entry.category for entry in self.leaders[key]]


def latency_text(performance):
    first = performance.get("median_time_to_first_token_seconds")
    answer = performance.get("median_time_to_first_answer_token_seconds")
    whole = performance.get("median_end_to_end_response_time_seconds")
    parts = []
    if first is not None:
        parts.append(seconds(first) + " to first token")
    # The same as the first token for a model that does not think first.
    if answer is not None and answer != first:
        parts.append(seconds(answer) + " to first answer token")
    if whole is not None:
        parts.append(seconds(whole) + " for a 500-token answer")
    return " · ".join(parts) or None


def hallucination_text(model):
    """AA-Omniscience: how often it answers wrong where it should say it does not know."""
    evaluations = model.get("evaluations") or {}
    total = (model.get("aa_omniscience_breakdown") or {}).get("total") or {}
    rate = total.get("hallucination_rate")
    if rate is None and evaluations.get("aa_omniscience_non_hallucination_rate") is not None:
        rate = 1 - evaluations["aa_omniscience_non_hallucination_rate"]
    if rate is None:
        return None
    text = percent(rate) + " (lower is better)"
    accuracy = total.get("accuracy", evaluations.get("aa_omniscience_accuracy"))
    if accuracy is not None:
        text += ", accuracy " + percent(accuracy)
    return text


def model_text(model):
    parts = []
    if model.get("reasoning_model") is True:
        parts.append("reasoning")
    parameters = model.get("parameters") or {}
    if parameters.get("total"):
        size = billions(parameters["total"]) + " parameters"
        if parameters.get("active"):
            size += " (" + billions(parameters["active"]) + " active)"
        parts.append(size)
    weights = (model.get("licensing") or {}).get("is_open_weights")
    if weights is True:
        parts.append("open weights")
    elif weights is False:
        parts.append("closed weights")
    return " · ".join(parts) or None


def others_text(members, main):
    def order(model):
        score = intelligence(model)
        return (score is None, -(score or 0), model["name"])

    parts = []
    for model in sorted((m for m in members if m is not main), key=order):
        label = setting(model["name"]) or model["name"]
        score = intelligence(model)
        parts.append(label + " " + (number(score) if score is not None else "(not scored yet)"))
    return " · ".join(parts) or None


def render_language(key, ranks, version):
    """(plain text, HTML) of one message: the best setting, and the others' scores."""
    members = ranks.groups[key]
    main = best(members)
    evaluations = main.get("evaluations") or {}
    performance = main.get("performance") or {}
    lines = []

    def add(label, text, strong=False):
        if text:
            lines.append((label, text, strong))

    score = intelligence(main)
    if score is None or key not in ranks.places:
        add("intelligence", "not scored yet")
    else:
        add("intelligence", f"{number(score)} (#{ranks.places[key]} of {len(ranks.places)})", strong=True)
    for label, index in INDEXES:
        add(label, number(evaluations.get(index)))
    add("cost", price_text(main.get("pricing") or {}))
    add("index cost", index_cost_text(main))
    add("speed", speed_text(output_speed(main)))
    add("latency", latency_text(performance))
    add("tokens", tokens_text(main))
    add("hallucination", hallucination_text(main))
    add("capabilities", " · ".join(
        label + " " + number(evaluations[key])
        for label, key in CAPABILITIES if evaluations.get(key) is not None))
    add("benchmarks", " · ".join(
        label + " " + percent(evaluations[key])
        for label, key in BENCHMARKS if evaluations.get(key) is not None))
    if main.get("context_window_tokens"):
        add("context", count(main["context_window_tokens"]) + " tokens")
    add("model", model_text(main))
    add("released", main.get("release_date"))
    add("other settings", others_text(members, main))

    link = SITE + "/models/" + urllib.parse.quote(main["slug"]) if main.get("slug") else None
    creator = (main.get("model_creator") or {}).get("name")
    note = f"Intelligence Index v{version}" if version else None
    highlights = []
    for entry in ranks.leaders.get(key, []):
        label = f"{entry.category} #{entry.place}"
        if entry.model["id"] != main["id"]:
            variant = setting(entry.model["name"]) or entry.model["name"]
            label += f" ({variant}, {entry.value})"
        elif entry.category not in ("Fastest", INTELLIGENCE):
            label += f" ({entry.value})"
        highlights.append((entry.category, label))
    return compose(main["name"], creator, link, lines, note, highlights)


# --------------------------------------------------------------------------- media models


def media_score(source, model):
    key, _ = MEDIA_SCORE.get(source, ("elo", False))
    return model.get(key)


def render_media(source, model, scores):
    _, page, kind = MEDIA[source]
    _, lower_is_better = MEDIA_SCORE.get(source, ("elo", False))
    lines = [("kind", kind, False)]
    score = media_score(source, model)
    place = ""
    if score is not None:
        position, out_of = rank_of(score, scores, lower_is_better)
        place = f" (#{position} of {out_of}" + (", lower is better)" if lower_is_better else ")")

    # The speech scores are shares from 0 to 1 (a word error rate of 0.017
    # is 1.7%); arena Elo is a plain number.
    if source == "speech-to-text":
        if score is not None:
            lines.append(("word error rate", percent(score) + place, True))
    elif source == "speech-to-speech":
        if score is not None:
            lines.append(("Big Bench Audio", percent(score) + place, True))
        for label, key in (("Full Duplex Bench", "fdb_score"), ("τ-Voice", "tau_voice_score")):
            if model.get(key) is not None:
                lines.append((label, percent(model[key]), False))
    elif score is not None:
        margin = f" ±{figure(model['ci_95'])}" if model.get("ci_95") is not None else ""
        lines.append(("elo", figure(score) + margin + place, True))

    creator = (model.get("model_creator") or {}).get("name")
    return compose(model["name"], creator, SITE + page, lines, None)


# --------------------------------------------------------------------------- messages


def colored(category, text):
    color = CATEGORIES[category][0]
    return f'<font data-mx-color="{color}" color="{color}"><b>{escape(text)}</b></font>'


def render_leaders(entries, initial):
    """One alert for the first lists or for entries without a new model post."""
    title = f"AI models · Top {TOP_N}" if initial else f"New in the top {TOP_N}"
    body, html = [title], [f"<b>{title}</b>"]
    for category in CATEGORIES:
        rows = [entry for entry in entries if entry.category == category]
        if not rows:
            continue
        body.extend(["", category])
        html.extend(["", colored(category, category)])
        for entry in sorted(rows, key=lambda row: row.place):
            name = f"#{entry.place} {entry.model['name']}"
            body.append(f"  {name} · {entry.value}")
            html.append(f"{colored(category, name)} · {escape(entry.value)}")
    if any(entry.category in ("Cheapest", "Best price/performance") for entry in entries):
        note = ("Prices assume three input tokens per output token. "
                "Price/performance measures Intelligence points per dollar at one million tokens.")
        body.extend(["", note])
        html.extend(["", f"<i>{note}</i>"])
    body.append("Data: Artificial Analysis " + SITE + "/")
    html.append(f'<i>Data: <a href="{SITE}/">Artificial Analysis</a></i>')
    return "\n".join(body), "<br/>".join(html)


def compose(title, creator, link, lines, note, highlights=()):
    """The plain text (like the example: a name, then label: value lines) and its HTML."""
    head = title + (" · " + creator if creator else "")
    body = [head]
    if highlights:
        body.append("  " + " · ".join(text for _, text in highlights))
    body.extend(f"  {label}: {text}" for label, text, _ in lines)
    if link:
        body.append("  " + link)
    body.append("Data: Artificial Analysis" + (" · " + note if note else ""))

    name = escape(title)
    if link:
        name = f'<a href="{escape(link)}">{name}</a>'
    html = [f"<b>{name}</b>" + (" · " + escape(creator) if creator else "")]
    if highlights:
        html.append(" · ".join(colored(category, text) for category, text in highlights))
    for label, text, strong in lines:
        value = f"<b>{escape(text)}</b>" if strong else escape(text)
        html.append(f"{escape(label)}: {value}")
    html.append(f'<i>Data: <a href="{SITE}/">Artificial Analysis</a>'
                + (" · " + escape(note) if note else "") + "</i>")
    return "\n".join(body), "<br/>".join(html)


# --------------------------------------------------------------------------- bridge


class Bridge:
    def __init__(self, cfg, state, api, matrix):
        self.cfg = cfg
        self.state = state
        self.api = api
        self.matrix = matrix
        self.version = None
        self.lists = {}
        self.scores = {}
        self.ranks = None
        self.previous = None

    def sources(self):
        return [(LANGUAGE, self.cfg["intervalSeconds"])] + [
            (name, self.cfg["mediaIntervalSeconds"]) for name in self.cfg["media"]]

    async def room(self):
        room_id = self.state.get("room_id")
        if room_id:
            return room_id
        room_id = await self.matrix.create_room(self.cfg["roomName"], self.cfg["owners"])
        self.state.set("room_id", room_id)
        try:
            await self.matrix.set_topic(
                room_id, "New AI models and top 10 alerts for speed, price, price/performance "
                         "and intelligence. Data: " + SITE + "/")
        except Exception as error:
            log.warning("could not set the room topic: %s", error)
        log.info("created %s (%s)", self.cfg["roomName"], room_id)
        return room_id

    # -- fetching ----------------------------------------------------------

    async def fetch_language(self):
        """The language list, the full one when the key is Pro.

        The free list answers with the key's tier, so a Pro key is noticed on
        the first check and read in full from the next one, at no extra
        request; a key that is no longer Pro is refused the full list (403)
        and goes back to the free one.
        """
        full = self.state.get("tier") in ("pro", "commercial")
        try:
            first, models = await self.api.pages(
                "/language/models" if full else "/language/models/free")
        except ApiError as error:
            if not (full and error.status == 403):
                raise
            log.warning("the full list was refused (403), so the key is not Pro: "
                        "going back to the free list")
            self.state.set("tier", "free")
            full = False
            first, models = await self.api.pages("/language/models/free")

        tier = first.get("tier")
        if tier and tier != self.state.get("tier"):
            log.info("the API key is on the %s tier%s", tier,
                     ": the next check reads the full list" if tier != "free" and not full else "")
            self.state.set("tier", tier)
        self.version = first.get("intelligence_index_version")
        return models

    async def fetch(self, source):
        if source == LANGUAGE:
            models = await self.fetch_language()
        else:
            models = (await self.api.get(MEDIA[source][0])).get("data") or []
        # The speech-to-text list has no slugs, and nothing promises the rest
        # always has every field; a model without an ID cannot be followed.
        return [m for m in models if m.get("id") and m.get("name")]

    # -- checking ----------------------------------------------------------

    async def check(self, source):
        interval = dict(self.sources())[source]
        try:
            models = await self.fetch(source)
        except Exception as error:
            passing = isinstance(error, (aiohttp.ClientError, TimeoutError)) or (
                isinstance(error, ApiError) and error.status >= 500)
            wait = min(RETRY, interval) if passing else interval
            self.state.set("checked:" + source, int(time.time()) - interval + wait)
            raise
        self.state.set("checked:" + source, int(time.time()))
        if not models:
            log.warning("%s: the list came back empty", source)
            return
        by_id = {m["id"]: m for m in models}
        self.lists[source] = by_id
        if source == LANGUAGE:
            self.ranks = LanguageRanks(by_id.values())
            self.previous = json.loads(self.state.get("top_ten", "null"))
        else:
            values = [media_score(source, m) for m in models]
            self.scores[source] = sorted(v for v in values if v is not None)

        if not self.state.known(source):
            await self.first_check(source, models)
        else:
            await self.update(source, by_id)
        if source == LANGUAGE:
            await self.report_leaders()
        await self.refresh(source)

        left = f", {self.api.remaining} requests left today" if self.api.remaining else ""
        log.info("%s: %d models listed%s", source, len(models), left)

    def grouped(self, source, models):
        """[(key, members)] in the order they came out: oldest release first."""
        groups = {}
        for model in models:
            groups.setdefault(group_key(source, model), []).append(model)
        return sorted(groups.items(), key=lambda item: (
            max(m.get("release_date") or "" for m in item[1]),
            min(m["name"] for m in item[1])))

    async def first_check(self, source, models):
        """Record everything listed; post the newest few scored language models."""
        self.state.add_models(source, [m["id"] for m in models], int(time.time()), SEEDED)
        log.info("%s: first check, %d models recorded without posting", source, len(models))
        if source != LANGUAGE or not self.cfg["initialModels"]:
            return
        scored = [(key, members) for key, members in self.grouped(source, models)
                  if any(intelligence(m) is not None for m in members)]
        for key, members in scored[-self.cfg["initialModels"]:]:
            await self.post(source, key, [m["id"] for m in members])

    async def update(self, source, by_id):
        now = int(time.time())
        self.state.forget_posts(now - self.cfg["followDays"] * 86400)

        known = self.state.known(source)
        fresh = [model_id for model_id in by_id if model_id not in known]
        if fresh:
            self.state.add_models(source, fresh, now)
            log.info("%s: new: %s", source, ", ".join(by_id[i]["name"] for i in fresh))
            groups = self.grouped(source, [by_id[i] for i in fresh])
            if len(groups) > MAX_NEW:
                dropped = [m["id"] for _, members in groups[:-MAX_NEW] for m in members]
                self.state.attach(source, dropped, SEEDED)
                log.warning("%s: %d new models at once, so the list itself changed: "
                            "posting the newest %d only", source, len(fresh), MAX_NEW)

        pending = self.state.pending(source)
        waiting = [by_id[i] for i in pending if i in by_id]
        posts = {post["group_key"]: post for post in self.state.posts(source)}
        for key, members in self.grouped(source, waiting):
            ids = [m["id"] for m in members]
            post = posts.get(key)
            if post:
                # Another setting of a model posted this week: it goes into
                # that message (refresh edits it) rather than a new one.
                self.state.update_post(post["event_id"], ids=post["model_ids"] + ids)
                self.state.attach(source, ids, post["event_id"])
                continue
            if (source == LANGUAGE and key not in self.ranks.leaders
                    and not any(intelligence(m) is not None for m in members)):
                waited = now - min(pending[i] for i in ids)
                if waited < self.cfg["scoreWaitHours"] * 3600:
                    continue
            await self.post(source, key, ids)

    def render(self, source, ids):
        members = [self.lists[source][i] for i in ids if i in self.lists[source]]
        if not members:
            return None
        if source == LANGUAGE:
            # Include settings that predate the post so its scores match its ranks.
            return render_language(group_key(source, members[0]), self.ranks, self.version)
        return render_media(source, members[0], self.scores[source])

    def new_entries(self, key):
        previous = (self.previous or {}).get(key, [])
        return [entry for entry in self.ranks.leaders.get(key, []) if entry.category not in previous]

    async def report_leaders(self):
        """Summarize once, then alert on entries not covered by a new post.

        This includes older models and measurements that arrived after the
        model was posted. An edit alone would not notify the owners.
        """
        entries = [entry for key in self.ranks.leaders for entry in self.new_entries(key)]
        if entries:
            body, html = render_leaders(entries, initial=self.previous is None)
            await self.matrix.message(await self.room(), body, html, mentions=self.cfg["owners"])
        current = {key: self.ranks.membership(key) for key in self.ranks.leaders}
        self.state.set("top_ten", json.dumps(current))

    async def post(self, source, key, ids):
        body, html = self.render(source, ids)
        room_id = await self.room()
        # The first summary covers all four lists in a single notification.
        notify = source == LANGUAGE and self.previous is not None and bool(self.new_entries(key))
        result = await self.matrix.message(
            room_id, body, html, quiet=source == LANGUAGE and not notify,
            mentions=self.cfg["owners"] if notify else ())
        event_id = result["event_id"]
        if notify:
            # Remember delivered alerts even if a later send in this check fails.
            self.previous[key] = self.ranks.membership(key)
            self.state.set("top_ten", json.dumps(self.previous))
        self.state.add_post(event_id, room_id, source, key, ids, body)
        self.state.attach(source, ids, event_id)
        log.info("%s: posted %s", source, body.splitlines()[0])

    async def refresh(self, source):
        """Edit this week's messages whose numbers have changed since."""
        for post in self.state.posts(source):
            rendered = self.render(source, post["model_ids"])
            if rendered is None or PLACE.sub("", rendered[0]) == PLACE.sub("", post["body"]):
                continue
            body, html = rendered
            await self.matrix.message(post["room_id"], body, html, edit=post["event_id"],
                                      quiet=source == LANGUAGE)
            self.state.update_post(post["event_id"], body=body)
            log.info("%s: updated %s", source, body.splitlines()[0])

    # -- the loop ----------------------------------------------------------

    async def check_due(self, force=False):
        if not force and time.time() < float(self.state.get("blocked_until", 0)):
            return
        for source, interval in self.sources():
            last = float(self.state.get("checked:" + source, 0))
            if not force and time.time() - last < interval:
                continue
            try:
                await self.check(source)
            except ApiError as error:
                if error.status == 429:
                    wait = error.retry_after or 3600
                    self.state.set("blocked_until", int(time.time()) + wait)
                    log.warning("the day's API requests are used up; trying again in %d minutes",
                                wait // 60 + 1)
                    return
                if error.status == 401:
                    log.error("%s: the API key was refused (%s); check "
                              "bridges.artificialAnalysis.apiKey (the host file, from the vault)", source, error)
                else:
                    log.error("%s: %s", source, error)
            except Exception as error:
                if "M_UNKNOWN_TOKEN" in str(error):
                    # The Matrix login is gone: a restart logs in again.
                    raise SystemExit(f"Matrix token refused: {error}")
                # A timeout from aiohttp has no text at all.
                log.error("%s: %s", source, str(error) or error.__class__.__name__)

    async def run(self):
        tick = min([TICK] + [interval for _, interval in self.sources()])
        while True:
            await self.check_due()
            await asyncio.sleep(tick)


# --------------------------------------------------------------------------- main


async def run(cfg, once):
    state = State(cfg["statePath"])
    async with aiohttp.ClientSession(headers={"User-Agent": USER_AGENT}) as session:
        matrix = await connect(session, cfg, state)
        log.info("logged in as %s", matrix.user_id)
        try:
            await matrix.set_display_name(cfg["displayName"])
        except Exception as error:
            log.warning("could not set the display name: %s", error)

        bridge = Bridge(cfg, state, Api(session, cfg["apiKey"]), matrix)
        log.info("lists: %s", ", ".join(source for source, _ in bridge.sources()))
        # Made now rather than at the first post, so the invite is there from
        # the start.
        await bridge.room()
        if once:
            await bridge.check_due(force=True)
            return
        await bridge.run()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True)
    parser.add_argument("--once", action="store_true",
                        help="check every list now, whether due or not, and exit")
    args = parser.parse_args()

    logging.basicConfig(format="%(levelname)s %(message)s", level=logging.INFO,
                        stream=sys.stdout)
    with open(args.config, encoding="utf-8") as handle:
        cfg = json.load(handle)

    try:
        asyncio.run(run(cfg, args.once))
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
''
