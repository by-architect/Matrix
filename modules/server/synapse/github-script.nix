# GitHub watcher program — checks GitHub repositories and GitLab projects,
# posts news to Matrix.
#
# How it works:
#   1. Polls each item github.nix switched on (a repository and what to
#      watch in it, or a whole GitLab project), one at a time, spread out.
#   2. GitHub: releases, tags and commits come from its Atom feeds; issues,
#      pull requests, merges, comments, review comments and stars from its
#      API, with github.token when there is one. GitLab: merge requests,
#      their pipelines and comments, issues and branch pipelines from its
#      API, with gitlab.token when there is one.
#   3. Posts in one room, as the repository's own Matrix user: it is an
#      appservice, so it can act as each of those users with one token.
#   4. Remembers what it posted in state-links.db, so nothing posts twice.
#
# Try it:    bridge.py --config <file> --dry-run   (no Matrix, saves nothing)
# Nix note:  the Python sits in a Nix string, where '' must be written '''
#            and ${ must be ''${. Neither appears in it.
{ pkgs }:

pkgs.writeText "bridge.py" ''
#!/usr/bin/env python3
"""Watch GitHub repositories and GitLab projects and post what is new into Matrix.

Every repository (and GitLab project) in services.synapse.bridges.github is its
own Matrix user, and they all post in one room. Each one switches on what is
watched.

GitHub: releases, tags and commits come from its public Atom feeds. Issues,
pull requests, merges, comments, code review comments and stars come from its
REST API. Without a token that allows 60 requests an hour per IP address; with
one (bridges.github.token, from the vault) 5000. Every request counts, even one
answered "not modified", so the bridge reads GitHub's own count and, when it
runs out, waits for the reset time GitHub gives.

GitLab: merge requests (opened, ready, merged, closed), the pipelines of the
open ones, comments on them, issues, and the pipelines of a branch, from its
REST API. A project can be narrowed to the merge requests one person opened,
which is how a busy project like fdroid/fdroiddata stays readable. GitLab's
limit is far above what this asks for, with or without gitlab.token.

With --dry-run it fetches every item once and prints what would be posted,
without logging into Matrix and without changing any saved state.
"""

import argparse
import asyncio
import datetime
import json
import logging
import os
import re
import socket
import sqlite3
import sys
import time
import urllib.parse
import xml.etree.ElementTree as ElementTree
from html import escape
from html.parser import HTMLParser

import aiohttp

from matrix_client import Matrix


class Puppet(Matrix):
    """The same appservice token, acting as one of its users.

    Synapse lets an appservice act as any user in its namespace by adding
    ?user_id= to a request. Transaction ids are shared with the bot: Synapse
    keys them by appservice, not by user, so two users using the same id
    would get each other's message back instead of sending their own.
    """

    def __init__(self, bot, user_id):
        super().__init__(bot.session, bot.homeserver, user_id, bot.token)
        self.next_txn = bot.next_txn

    def _url(self, path, **params):
        return super()._url(path, user_id=self.user_id, **params)

log = logging.getLogger("github")

WEB = "https://github.com"
API = "https://api.github.com"
ATOM = "{http://www.w3.org/2005/Atom}"

# The newest issues and pull requests read in one poll, most recently changed
# first. A new one is missed only if more than this many change between two
# polls; closes, merges and reopens are noticed for every one inside it.
ISSUE_WINDOW = 50

# The newest comments read in one poll, of each listing.
COMMENT_WINDOW = 50

# Recently closed pull requests read in one poll, for merges.
MERGE_WINDOW = 30

# Titles and names looked up for one poll's posts at most. A comment listing
# does not say what the issue is called; a burst of comments must not turn
# into a burst of requests, so past this they post without one.
LOOKUPS_PER_POLL = 10

# Up to this many stars, each new star is posted with who gave it (that needs
# the token: GitHub lists stargazers to logged-in callers only). Above it only
# round numbers are posted ("reached 12,000 stars"), or a popular repository
# would post every few minutes.
STARS_BY_NAME = 1000

# GitLab: merge requests and issues read per poll (most recently changed
# first), open merge requests whose pipelines are checked per poll, and pages
# of a project's comments read at most when a lot was said since last time.
GITLAB_WINDOW = 50
GITLAB_PIPELINE_MRS = 10
GITLAB_EVENT_PAGES = 5

# How much text (release notes, commit message, issue body) goes in a post.
EXCERPT_CHARS = 300
EXCERPT_LINES = 6

# Shortest pause between two polls, so links never go out in a burst.
MIN_GAP = 3

NOUNS = {
    "releases": "release",
    "tags": "tag",
    "commits": "commit",
    "issues": "issue",
    "pulls": "pull request",
}

# What a change is called, by the state an issue or pull request moved to.
CHANGES = {"closed": "closed", "merged": "merged", "open": "reopened"}

# Read from Atom feeds: every entry not seen before is news.
FEED_KINDS = ("releases", "tags", "commits")

# Read from listings ordered by when things last changed, where an item seen
# for the first time may be older than the watch itself.
TIMED_KINDS = ("issues", "pulls", "merges", "comments", "reviews")

# A pipeline's last word, and how a post says it.
PIPELINE_DONE = {"success": "passed", "failed": "failed", "canceled": "canceled"}

# --- One pull request, merge request or issue, followed on its own ----------

# Timeline entries read per request; a long timeline is read on from the
# page the last poll stopped at, at most this many pages a poll.
FOLLOW_PAGE = 100
FOLLOW_PAGES = 10

# GitLab: the newest comments whose emoji reactions are checked each poll
# (one request each; GitLab does not count them inside the comment).
FOLLOW_NOTE_AWARDS = 10

# A push of many commits is one post, listing at most this many of them; a
# burst of reactions on one thing is one post naming this many per emoji.
FOLLOW_COMMITS_SHOWN = 5
FOLLOW_NAMES_SHOWN = 8

# How much of a comment a reaction post quotes.
QUOTE_CHARS = 80

# GitHub's reactions, and how a post shows them.
GITHUB_EMOJI = {
    "+1": "👍", "-1": "👎", "laugh": "😄", "hooray": "🎉",
    "confused": "😕", "heart": "❤️", "rocket": "🚀", "eyes": "👀",
}

# GitLab's emoji go by name; the common ones are shown as the emoji itself,
# the rest as :name:.
GITLAB_EMOJI = {
    "thumbsup": "👍", "thumbsdown": "👎", "smile": "😄", "smiley": "😃",
    "laughing": "😆", "joy": "😂", "tada": "🎉", "confused": "😕",
    "heart": "❤️", "rocket": "🚀", "eyes": "👀", "white_check_mark": "✅",
    "heavy_check_mark": "✔️", "x": "❌", "100": "💯", "fire": "🔥",
    "clap": "👏", "pray": "🙏", "thinking": "🤔", "ok_hand": "👌",
    "star": "⭐", "sparkles": "✨", "slight_smile": "🙂", "muscle": "💪",
    "rofl": "🤣", "sweat_smile": "😅", "partying_face": "🥳", "wave": "👋",
}

# Timeline entries that are not news: who is watching, where it was
# mentioned in passing, GitHub's own bookkeeping.
TIMELINE_QUIET = {
    "subscribed", "unsubscribed", "mentioned", "referenced", "connected",
    "disconnected", "added_to_stack", "comment_deleted", "head_ref_restored",
    "automatic_base_change_succeeded", "automatic_base_change_failed",
    "user_blocked", "transferred", "pinned", "unpinned",
}

# Check conclusions that count as failed.
CHECK_FAILED = {"failure", "timed_out", "cancelled", "action_required",
                "startup_failure", "error"}


# ---------------------------------------------------------------------------
# Saved state
# ---------------------------------------------------------------------------

SCHEMA = """
CREATE TABLE IF NOT EXISTS links (
    link      TEXT PRIMARY KEY,           -- e.g. "nixos/nixpkgs:releases"
    room_id   TEXT,                       -- its Matrix room, once made
    room      TEXT,                       -- the name that room was given
    etag      TEXT,                       -- lets GitHub answer "not modified"
    primed    INTEGER NOT NULL DEFAULT 0, -- 1 once the first fetch was handled
    primed_at INTEGER                     -- when that was (Unix time)
);
-- room_id and room above are from when each link had its own room. Those
-- rooms get one last note saying where the news went, then nothing.
CREATE TABLE IF NOT EXISTS meta (
    key   TEXT PRIMARY KEY,             -- "room_id", "room", "moved:<room id>"
    value TEXT
);
CREATE TABLE IF NOT EXISTS users (
    user_id TEXT PRIMARY KEY,           -- a repository's Matrix user
    name    TEXT,                       -- the display name it was given
    avatar  INTEGER NOT NULL DEFAULT 0, -- 1 once its picture was set
    room_id TEXT                        -- the room it was last joined to
);
CREATE TABLE IF NOT EXISTS seen (
    link  TEXT NOT NULL,
    item  TEXT NOT NULL,                -- feed entry id, issue number, ...
    state TEXT NOT NULL,                -- open, closed, merged, a pipeline's status
    at    INTEGER NOT NULL,
    PRIMARY KEY (link, item)
);
"""


class State:
    """What has been posted for each link, in a small SQLite file."""

    def __init__(self, path, dry_run):
        if dry_run:
            # A copy in memory: start from what the service saved, so the dry
            # run shows what its next poll would do, but never write to it.
            self.db = sqlite3.connect(":memory:")
            if os.path.exists(path):
                try:
                    saved = sqlite3.connect(
                        f"file:{urllib.parse.quote(path)}?mode=ro", uri=True
                    )
                    saved.backup(self.db)
                    saved.close()
                except sqlite3.Error as error:
                    log.warning("cannot read %s (%s); starting empty", path, error)
        else:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            self.db = sqlite3.connect(path)
        self.db.executescript(SCHEMA)
        # A state file from before primed_at was kept: add the column. Its
        # links count from their next poll (see Bridge.since).
        columns = {row[1] for row in self.db.execute("PRAGMA table_info(links)")}
        if "primed_at" not in columns:
            self.db.execute("ALTER TABLE links ADD COLUMN primed_at INTEGER")
        self.db.commit()

    def link(self, key):
        row = self.db.execute(
            "SELECT room_id, room, etag, primed, primed_at FROM links WHERE link = ?", (key,)
        ).fetchone() or (None, None, None, 0, None)
        return {"room_id": row[0], "room": row[1], "etag": row[2],
                "primed": bool(row[3]), "primed_at": row[4]}

    def save_link(self, key, **fields):
        self.db.execute("INSERT OR IGNORE INTO links (link) VALUES (?)", (key,))
        for column, value in fields.items():
            self.db.execute(f"UPDATE links SET {column} = ? WHERE link = ?", (value, key))
        self.db.commit()

    def get(self, key):
        row = self.db.execute("SELECT value FROM meta WHERE key = ?", (key,)).fetchone()
        return row[0] if row else None

    def put(self, key, value):
        self.db.execute("INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", (key, value))
        self.db.commit()

    def user(self, user_id):
        row = self.db.execute(
            "SELECT name, avatar, room_id FROM users WHERE user_id = ?", (user_id,)
        ).fetchone() or (None, 0, None)
        return {"name": row[0], "avatar": bool(row[1]), "room_id": row[2]}

    def save_user(self, user_id, **fields):
        self.db.execute("INSERT OR IGNORE INTO users (user_id) VALUES (?)", (user_id,))
        for column, value in fields.items():
            self.db.execute(f"UPDATE users SET {column} = ? WHERE user_id = ?", (value, user_id))
        self.db.commit()

    def old_rooms(self):
        """Rooms from the one-room-per-link days."""
        return [row[0] for row in self.db.execute(
            "SELECT DISTINCT room_id FROM links WHERE room_id IS NOT NULL"
        )]

    def known(self, key, item_id):
        """An item's saved state ("" for feed entries), or None if unseen."""
        row = self.db.execute(
            "SELECT state FROM seen WHERE link = ? AND item = ?", (key, item_id)
        ).fetchone()
        return None if row is None else row[0]

    def remember(self, key, item):
        self.db.execute(
            "INSERT OR REPLACE INTO seen (link, item, state, at) VALUES (?, ?, ?, ?)",
            (key, item["id"], item.get("state", ""), int(time.time())),
        )
        self.db.commit()


# ---------------------------------------------------------------------------
# Talking to GitHub and GitLab
# ---------------------------------------------------------------------------


class RateLimited(Exception):
    """A site asked for a pause; `until` is a Unix time."""

    def __init__(self, host, until):
        super().__init__(f"{host} asked for a pause until {clock(until)}")
        self.until = until


class GitHub:
    """GETs to github.com and api.github.com that respect their limits."""

    def __init__(self, session, cfg):
        self.session = session
        self.user_agent = cfg["userAgent"]
        self.timeout = aiohttp.ClientTimeout(total=cfg["fetchTimeout"])
        # Sent to api.github.com only, never to github.com's pages and feeds.
        self.token = cfg.get("githubToken") or ""
        self.paused = {}  # host -> Unix time it said to come back
        self.remaining = None  # API requests left this hour, as GitHub said

    async def get(self, url, etag=None, accept=None):
        """(status, etag, body) for one GET. The body is None on a 304."""
        host = urllib.parse.urlsplit(url).hostname
        if self.paused.get(host, 0) > time.time():
            raise RateLimited(host, self.paused[host])

        api = host == "api.github.com"
        headers = {"User-Agent": self.user_agent}
        if api:
            headers["Accept"] = accept or "application/vnd.github+json"
            headers["X-GitHub-Api-Version"] = "2022-11-28"
            if self.token:
                headers["Authorization"] = f"Bearer {self.token}"
        if etag:
            headers["If-None-Match"] = etag

        # Every answer but a refused token returns or raises inside this block.
        async with self.session.get(url, headers=headers, timeout=self.timeout) as response:
            if api:
                self.note_budget(response.headers)
            if not (response.status == 401 and api and self.token):
                if response.status == 304:
                    return 304, etag, None
                until = pause_asked(response)
                if until:
                    self.paused[host] = until
                    raise RateLimited(host, until)
                if response.status != 200:
                    text = " ".join((await response.text()).split())[:200]
                    raise RuntimeError(f"HTTP {response.status} for {url}: {text}")
                return 200, response.headers.get("ETag"), await response.read()

        # A token GitHub no longer takes (revoked, expired) must not stop the
        # watching: everything here is public. Said once, then without it.
        log.warning("GitHub refused the token (401); carrying on without one")
        self.token = ""
        return await self.get(url, etag, accept)

    def note_budget(self, headers):
        remaining = headers.get("X-RateLimit-Remaining", "")
        reset = headers.get("X-RateLimit-Reset", "")
        if remaining.isdigit():
            self.remaining = int(remaining)
        if remaining == "0" and reset.isdigit():
            # That was the hour's last request. A 304 would cost one too, so
            # ask nothing more until the reset time GitHub gave.
            self.paused["api.github.com"] = int(reset) + 5


def pause_asked(response):
    """When GitHub said to come back, if this answer means "slow down"."""
    if response.status not in (403, 429):
        return None
    retry = response.headers.get("Retry-After", "")
    if retry.isdigit():
        return time.time() + int(retry)
    if response.headers.get("X-RateLimit-Remaining") == "0":
        reset = response.headers.get("X-RateLimit-Reset", "")
        return int(reset) + 5 if reset.isdigit() else time.time() + 3600
    if response.status == 429:
        return time.time() + 60
    # A plain 403 (a blocked repository, say) is an error, not a limit.
    return None


class GitLab:
    """GETs to a GitLab instance's API that respect its limits."""

    def __init__(self, session, cfg):
        self.session = session
        self.user_agent = cfg["userAgent"]
        self.timeout = aiohttp.ClientTimeout(total=cfg["fetchTimeout"])
        gitlab = cfg.get("gitlab") or {}
        # The token belongs to one instance and is sent nowhere else.
        self.token_host = gitlab.get("host") or "gitlab.com"
        self.token = gitlab.get("token") or ""
        self.paused = {}  # host -> Unix time it said to come back

    async def get(self, host, path, **params):
        """The decoded JSON of GET https://<host>/api/v4/<path>?<params>."""
        if self.paused.get(host, 0) > time.time():
            raise RateLimited(host, self.paused[host])

        query = urllib.parse.urlencode(params, doseq=True)
        url = f"https://{host}/api/v4/{path}" + (f"?{query}" if query else "")
        headers = {"User-Agent": self.user_agent, "Accept": "application/json"}
        authed = bool(self.token) and host == self.token_host
        if authed:
            headers["PRIVATE-TOKEN"] = self.token

        # Every answer but a refused token returns or raises inside this block.
        async with self.session.get(url, headers=headers, timeout=self.timeout) as response:
            if not (response.status == 401 and authed):
                until = gitlab_pause(response)
                if until:
                    self.paused[host] = until
                    raise RateLimited(host, until)
                if response.status != 200:
                    text = " ".join((await response.text()).split())[:200]
                    raise RuntimeError(f"HTTP {response.status} for {url}: {text}")
                return await response.json(content_type=None)

        log.warning("%s refused the GitLab token (401); carrying on without one", host)
        self.token = ""
        return await self.get(host, path, **params)

    async def download(self, url):
        """(bytes, content type) of a picture, for a project's avatar."""
        async with self.session.get(
            url, headers={"User-Agent": self.user_agent}, timeout=self.timeout
        ) as response:
            if response.status != 200:
                raise RuntimeError(f"HTTP {response.status} for {url}")
            kind = response.headers.get("Content-Type", "image/png").split(";")[0].strip()
            return await response.read(), kind or "image/png"


def gitlab_pause(response):
    """When GitLab said to come back, if this answer means "slow down"."""
    if response.status != 429:
        return None
    retry = response.headers.get("Retry-After", "")
    if retry.isdigit():
        return time.time() + int(retry)
    reset = response.headers.get("RateLimit-Reset", "")
    if reset.isdigit():
        return int(reset) + 5
    return time.time() + 60


def source_url(link):
    """Where a GitHub link's news is read from."""
    repo = f"{link['owner']}/{link['repo']}"
    kind = link["kind"]
    if kind in ("issues", "pulls"):
        # Most recently changed first, so a close or a merge of an old one is
        # inside the window too. This listing holds issues and pull requests
        # together.
        return (f"{API}/repos/{repo}/issues?state=all&sort=updated"
                f"&direction=desc&per_page={ISSUE_WINDOW}")
    if kind == "comments":
        # Comments on issues and pull requests alike (a pull request's
        # conversation is an issue's), newest first.
        return (f"{API}/repos/{repo}/issues/comments?sort=created"
                f"&direction=desc&per_page={COMMENT_WINDOW}")
    if kind == "reviews":
        # Comments on the code of pull requests, newest first.
        return (f"{API}/repos/{repo}/pulls/comments?sort=created"
                f"&direction=desc&per_page={COMMENT_WINDOW}")
    if kind == "merges":
        return (f"{API}/repos/{repo}/pulls?state=closed&sort=updated"
                f"&direction=desc&per_page={MERGE_WINDOW}")
    if kind == "stars":
        return f"{API}/repos/{repo}"
    if kind == "commits" and link.get("branch"):
        return f"{WEB}/{repo}/commits/{urllib.parse.quote(link['branch'])}.atom"
    return f"{WEB}/{repo}/{kind}.atom"


def epoch(text):
    """An ISO 8601 time from GitHub or GitLab as a Unix time, or None."""
    if not text:
        return None
    try:
        return datetime.datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def clean(text):
    return " ".join((text or "").split())


def tail_number(url):
    """12 out of ".../issues/12"."""
    last = (url or "").rstrip("/").rpartition("/")[2]
    return int(last) if last.isdigit() else 0


def feed_items(raw):
    """(feed title, entries newest first) from an Atom feed."""
    root = ElementTree.fromstring(raw)
    items = []
    for entry in root.findall(ATOM + "entry"):
        link = entry.find(ATOM + "link")
        url = link.get("href", "") if link is not None else ""
        ident = (entry.findtext(ATOM + "id") or url).strip()
        if not ident:
            continue
        items.append({
            "id": ident,
            "title": clean(entry.findtext(ATOM + "title")),
            "url": url,
            "author": (entry.findtext(f"{ATOM}author/{ATOM}name") or "").strip(),
            "date": (entry.findtext(ATOM + "updated") or "").strip(),
            "html": entry.findtext(ATOM + "content") or "",
        })
    return (root.findtext(ATOM + "title") or "").strip(), items


def issue_items(raw, kind):
    """Issues, or pull requests, most recently changed first, from the REST listing."""
    items = []
    for issue in json.loads(raw):
        pull = issue.get("pull_request")
        # The listing mixes both kinds; a link keeps only its own.
        if bool(pull) != (kind == "pulls"):
            continue
        merged = (pull or {}).get("merged_at") or ""
        items.append({
            "id": str(issue["number"]),
            "number": issue["number"],
            "title": clean(issue.get("title")),
            "url": issue.get("html_url") or "",
            "author": (issue.get("user") or {}).get("login") or "",
            "closer": (issue.get("closed_by") or {}).get("login") or "",
            "date": issue.get("created_at") or "",
            "closed": issue.get("closed_at") or "",
            "merged": merged,
            "updated": issue.get("updated_at") or "",
            "text": issue.get("body") or "",
            "state": "merged" if merged else (issue.get("state") or "open"),
            "reason": issue.get("state_reason") or "",
            "draft": bool(issue.get("draft")),
        })
    return items


def pull_items(raw):
    """Closed pull requests, most recently changed first: merged or not."""
    items = []
    for pull in json.loads(raw):
        merged = pull.get("merged_at") or ""
        items.append({
            "id": str(pull["number"]),
            "number": pull["number"],
            "title": clean(pull.get("title")),
            "url": pull.get("html_url") or "",
            "author": (pull.get("user") or {}).get("login") or "",
            "date": pull.get("created_at") or "",
            "closed": pull.get("closed_at") or "",
            "merged": merged,
            "base": (pull.get("base") or {}).get("ref") or "",
            "state": "merged" if merged else "closed",
            "text": "",
        })
    return items


def comment_items(raw, kind, *, issues_only=False):
    """Comments, newest first: on issues and pull requests, or on their code."""
    items = []
    for comment in json.loads(raw):
        user = comment.get("user") or {}
        # CI and dependency bots comment on every pull request; their own
        # notifications already say it, so they are not news here.
        if user.get("type") == "Bot":
            continue
        url = comment.get("html_url") or ""
        if kind == "reviews":
            number = tail_number(comment.get("pull_request_url"))
            pull = True
        else:
            # GitHub's issue_url uses /issues/ even for pull requests. The
            # public comment link distinguishes the two conversations.
            path = urllib.parse.urlsplit(url).path.rstrip("/")
            number = tail_number(comment.get("issue_url")) or tail_number(path)
            if issues_only and not path.endswith(f"/issues/{number}"):
                continue
            pull = path.endswith(f"/pull/{number}")
        items.append({
            "id": str(comment["id"]),
            "number": number,
            "pull": pull,
            "path": comment.get("path") or "",
            "title": "",
            "url": url,
            "author": user.get("login") or "",
            "date": comment.get("created_at") or "",
            "text": comment.get("body") or "",
        })
    return items


def milestone(count):
    """The round number of stars a count has reached: every thousand up to
    ten thousand, every five thousand up to fifty thousand, then every ten."""
    step = 1000 if count < 10000 else 5000 if count < 50000 else 10000
    return count // step * step


# ---------------------------------------------------------------------------
# Deciding what to post
# ---------------------------------------------------------------------------


def first_sight(kind, item, since):
    """What an item seen for the first time means, or None to note it quietly.

    `since` is when the link started being watched. A feed entry not seen
    before is always new. A listing ordered by change can show an issue that
    is years old because someone just commented on it: only what happened to
    it since the watch began is news.
    """
    if kind in FEED_KINDS:
        return "new"
    if kind == "merges":
        merged = epoch(item.get("merged"))
        return "merged" if merged is not None and merged >= since else None
    created = epoch(item.get("date"))
    if created is None or created >= since:
        return "new"
    if kind in ("issues", "pulls"):
        if item.get("state") == "merged" and (epoch(item.get("merged")) or 0) >= since:
            return "merged"
        if item.get("state") == "closed" and (epoch(item.get("closed")) or 0) >= since:
            return "closed"
    return None


def plan(state, link, items, initial, since):
    """What one fetch means: ([(event, item)] oldest first, [item]).

    The first list is posted, the second only recorded as seen. An event is
    "latest" on the very first fetch of a link and "new" after that; issues
    and pull requests can also be "closed", "merged" or "reopened".
    """
    key = link["key"]
    kind = link["kind"]
    if not state.link(key)["primed"]:
        # First sight: post the newest few, so the room shows it works, and
        # record the rest as already seen.
        ordered = items
        if kind in TIMED_KINDS:
            # Newest by creation, whatever order the listing came in.
            ordered = sorted(items, key=lambda item: item.get("date") or "", reverse=True)
        if kind == "merges":
            ordered = sorted((item for item in items if item["state"] == "merged"),
                             key=lambda item: item.get("merged") or "", reverse=True)
        newest = [item for item in ordered[:initial] if state.known(key, item["id"]) is None]
        chosen = {id(item) for item in newest}
        return ([("latest", item) for item in reversed(newest)],
                [item for item in items if id(item) not in chosen])

    posts, quiet = [], []
    for item in reversed(items):
        known = state.known(key, item["id"])
        if known is None:
            event = first_sight(kind, item, since)
            if event:
                posts.append((event, item))
            else:
                quiet.append(item)
        elif kind in ("issues", "pulls") and item.get("state") and known != item["state"]:
            posts.append((CHANGES[item["state"]], item))
        elif kind == "merges" and item["state"] == "merged" and known != "merged":
            posts.append(("merged", item))
    return posts, quiet


def gitlab_thread_state(thread, kind):
    """A merge request's or issue's state as saved: opened, draft, merged, closed."""
    state = thread.get("state") or ""
    if state == "merged":
        return "merged"
    if state in ("closed", "locked"):
        return "closed"
    if kind == "mr" and (thread.get("draft") or thread.get("work_in_progress")):
        return "draft"
    return "opened"


def gitlab_thread_item(thread, kind):
    """One merge request ("mr") or issue, in the shape describe_gitlab reads."""
    merger = thread.get("merged_by") or thread.get("merge_user") or {}
    return {
        "id": f"{kind}:{thread['iid']}",
        "kind": kind,
        "iid": thread["iid"],
        "state": gitlab_thread_state(thread, kind),
        "title": clean(thread.get("title")),
        "url": thread.get("web_url") or "",
        "author": (thread.get("author") or {}).get("username") or "",
        "merger": merger.get("username") or "",
        "closer": (thread.get("closed_by") or {}).get("username") or "",
        "date": thread.get("created_at") or "",
        "merged": thread.get("merged_at") or "",
        "closed": thread.get("closed_at") or "",
        "text": thread.get("description") or "",
        "when": epoch(thread.get("updated_at")) or 0,
    }


# A merge request or issue moved from one saved state to another.
THREAD_CHANGES = {
    ("draft", "opened"): "ready",
    ("opened", "draft"): "draft",
    ("closed", "opened"): "reopened",
    ("closed", "draft"): "reopened",
}


def plan_threads(state, key, items, primed, since, initial):
    """([(event, item)], [item]) for one listing of merge requests or issues."""
    if not primed:
        newest = sorted(items, key=lambda item: item["date"], reverse=True)[:initial]
        chosen = {id(item) for item in newest}
        return ([("latest", item) for item in reversed(newest)],
                [item for item in items if id(item) not in chosen])

    posts, quiet = [], []
    for item in reversed(items):
        known = state.known(key, item["id"])
        if known == item["state"]:
            continue
        if known is None:
            if (epoch(item["date"]) or 0) >= since:
                event = "opened"
            elif item["state"] == "merged" and (epoch(item["merged"]) or 0) >= since:
                event = "merged"
            elif item["state"] == "closed" and (epoch(item["closed"]) or 0) >= since:
                event = "closed"
            else:
                event = None
        elif item["state"] in ("merged", "closed"):
            event = item["state"]
        else:
            event = THREAD_CHANGES.get((known, item["state"]))
        if event:
            posts.append((event, item))
        else:
            quiet.append(item)
    return posts, quiet


# The first line of a message: who did it in blue, what they did in green
# (red for a failed pipeline, grey for a canceled one). Both attributes:
# data-mx-color is what the Matrix spec names, color is what older clients read.
WHO_COLOR = "#58a6ff"
WHAT_COLOR = "#3fb950"
FAIL_COLOR = "#f85149"
QUIET_COLOR = "#8b949e"


def colored(html, color):
    return f'<font data-mx-color="{color}" color="{color}">{html}</font>'


def render(who, action, subject, body, url, color=WHAT_COLOR):
    """(plain text, HTML) of one post: who -> action, then the thing itself."""
    body = excerpt(body)
    plain = [f"{who} -> {action}" if who else action]
    if subject:
        plain.append(subject)
    if body:
        plain.append(body)
    if url:
        plain.append(url)

    what = colored(escape(action), color)
    if url:
        what = f'<a href="{escape(url)}">{what}</a>'
    html = f"{colored(escape(who), WHO_COLOR)} -&gt; {what}" if who else what
    if subject:
        html += f"<br/><b>{escape(subject)}</b>"
    if body:
        html += "<br/>" + escape(body).replace("\n", "<br/>")
    return "\n".join(plain), html


def issue_action(kind, event, item):
    """What happened to an issue or pull request: "opened issue #12"."""
    what = f"{NOUNS[kind]} #{item['number']}"
    if event == "closed":
        if kind == "pulls":
            return f"closed {what} without merging"
        return f"closed {what}" + (" as not planned" if item["reason"] == "not_planned" else "")
    if event == "merged":
        return f"merged {what}"
    if event == "reopened":
        return f"reopened {what}"
    action = f"opened draft {what}" if item["draft"] else f"opened {what}"
    # Seen for the first time when it is already over: say so.
    if item["state"] != "open":
        action += f" (now {item['state']})"
    return action


def describe(link, event, item, branch=""):
    """One GitHub event as (plain text, HTML) for an m.notice.

    The first line says who did what, the name in blue and the rest in green
    and linked to GitHub:

        by-architect -> committed: 1a2b3c4
        by-architect -> tag: v1.0
        by-architect -> opened issue #12
        octocat -> commented on pull request #7
        octocat -> starred

    The lines under it are the thing itself: the commit message, the tag's or
    release's text, an issue's title and text, a comment. The repository is
    not named: the room member posting it is the repository.
    """
    kind = link["kind"]
    title = item.get("title") or ""
    who = item.get("author", "")
    url = item.get("url") or ""
    subject = ""
    body = ""

    if kind in ("issues", "pulls"):
        action = issue_action(kind, event, item)
        if event in ("closed", "merged"):
            # Credit whoever closed or merged it, not whoever opened it.
            who = item["closer"]
        elif event == "reopened":
            # The listing does not say who reopened it.
            who = ""
        subject = title or "(no title)"
        if event in ("latest", "new"):
            body = item["text"]
    elif kind == "merges":
        who = item.get("merger") or ""
        action = f"merged pull request #{item['number']}"
        if item.get("base"):
            action += f" into {item['base']}"
        subject = title or "(no title)"
        body = f"opened by {item['author']}" if item.get("author") else ""
    elif kind in ("comments", "reviews"):
        noun = "pull request" if item["pull"] else "issue"
        if kind == "reviews":
            action = f"commented on the code of {noun} #{item['number']}"
            body = (f"{item['path']}:\n" if item["path"] else "") + item["text"]
        else:
            action = f"commented on {noun} #{item['number']}"
            body = item["text"]
        subject = item.get("subject") or ""
    elif kind == "stars":
        count = item["count"]
        url = f"{WEB}/{link['owner']}/{link['repo']}/stargazers"
        if event == "starred":
            who = item["login"]
            action = "starred"
            body = f"{count:,} stars now"
            url = item.get("url") or url
        elif event == "milestone":
            who = ""
            action = f"reached {item['milestone']:,} stars"
        elif event == "stars":
            who = ""
            added = item.get("added", 1)
            plural = "s" if added != 1 else ""
            action = f"+{added} star{plural}, {count:,} now"
        else:
            who = ""
            action = f"{count:,} stars"
    elif kind == "commits":
        sha = url.rstrip("/").rpartition("/")[2][:7]
        action = f"committed: {sha}" if sha else "committed"
        # The feed's content is the whole message; its title is only the
        # first line.
        body = html_to_text(item["html"]).strip() or title
    elif kind == "tags":
        action = f"tag: {title}"
        body = html_to_text(item["html"])
    else:
        action = f"released: {title}"
        body = html_to_text(item["html"])

    return render(who, action, subject, body, url)


def describe_gitlab(link, event, item):
    """One GitLab event as (plain text, HTML), the same shape as GitHub's:

        by-architect -> opened merge request !51200
        pipeline failed: merge request !51200
        linsui -> commented on merge request !51200
    """
    kind = item["kind"]
    who = ""
    subject = ""
    body = ""
    color = WHAT_COLOR
    url = item.get("url") or ""

    if kind in ("mr", "issue"):
        what = (f"merge request !{item['iid']}" if kind == "mr"
                else f"issue #{item['iid']}")
        who = item["author"]
        if event == "merged":
            who = item["merger"]
            action = f"merged {what}"
        elif event == "closed":
            who = item["closer"]
            action = f"closed {what}"
        elif event == "reopened":
            # The listing does not say who reopened it.
            who = ""
            action = f"reopened {what}"
        elif event == "ready":
            action = f"marked {what} ready"
        elif event == "draft":
            action = f"marked {what} as draft"
        else:
            action = f"opened draft {what}" if item["state"] == "draft" else f"opened {what}"
            # Seen for the first time when it is already over: say so.
            if item["state"] in ("merged", "closed"):
                action += f" (now {item['state']})"
            body = item["text"]
        subject = item["title"] or "(no title)"
    elif kind == "pipeline":
        word = PIPELINE_DONE.get(item["state"], item["state"])
        if item.get("mr"):
            action = f"pipeline {word}: merge request !{item['mr']}"
            subject = item.get("title") or ""
        else:
            action = f"pipeline {word} on {item['ref']}"
            subject = item.get("sha") or ""
        if item.get("jobs"):
            body = "failed: " + ", ".join(item["jobs"])
        if item["state"] == "failed":
            color = FAIL_COLOR
        elif item["state"] == "canceled":
            color = QUIET_COLOR
    else:
        who = item["author"]
        what = (f"merge request !{item['iid']}" if item["on"] == "mr"
                else f"issue #{item['iid']}")
        action = f"commented on {what}"
        subject = item.get("title") or ""
        body = item["text"]

    return render(who, action, subject, body, url, color)


# --- Following one pull request, merge request or issue ----------------------


def follow_noun(link):
    """What a followed thread is called in a post: "pull request #192"."""
    if link["site"] == "gitlab":
        return (f"merge request !{link['number']}" if link["thread"] == "mr"
                else f"issue #{link['number']}")
    return (f"pull request #{link['number']}" if link["thread"] == "pull"
            else f"issue #{link['number']}")


def github_timeline_item(entry):
    """One entry of a GitHub timeline, in the shape describe_follow reads,
    or None for what is not news."""
    event = entry.get("event") or ""
    if event in TIMELINE_QUIET:
        return None
    if event == "committed":
        sha = entry.get("sha") or ""
        if not sha:
            return None
        message = (entry.get("message") or "").strip().splitlines()
        return {
            "id": f"commit:{sha}",
            "kind": "commit",
            "state": "",
            "sha": sha[:7],
            "who": (entry.get("author") or {}).get("name") or "",
            "text": message[0] if message else "",
            "url": entry.get("html_url") or "",
            "when": epoch((entry.get("committer") or {}).get("date")) or 0,
        }
    ident = entry.get("id")
    if ident is None or not event:
        return None
    actor = entry.get("actor") or entry.get("user") or {}
    item = {
        "id": f"event:{ident}",
        "kind": "event",
        "event": event,
        "state": "",
        "who": actor.get("login") or "",
        "detail": "",
        "text": "",
        "url": entry.get("html_url") or "",
        "when": epoch(entry.get("created_at") or entry.get("submitted_at")) or 0,
    }
    if event == "commented":
        count = (entry.get("reactions") or {}).get("total_count") or 0
        item.update(id=f"comment:{ident}", kind="comment", text=entry.get("body") or "",
                    count=count, state=str(count))
    elif event == "reviewed":
        item.update(id=f"review:{ident}", kind="review", text=entry.get("body") or "",
                    review=(entry.get("state") or "").lower())
    elif event == "renamed":
        rename = entry.get("rename") or {}
        before, after = rename.get("from") or "", rename.get("to") or ""
        item["detail"] = f"{before} -> {after}"
    elif event in ("labeled", "unlabeled"):
        item["detail"] = (entry.get("label") or {}).get("name") or ""
    elif event in ("review_requested", "review_request_removed"):
        reviewer = entry.get("requested_reviewer") or {}
        team = entry.get("requested_team") or {}
        item["detail"] = reviewer.get("login") or team.get("name") or ""
    elif event in ("assigned", "unassigned"):
        item["detail"] = (entry.get("assignee") or {}).get("login") or ""
    elif event in ("milestoned", "demilestoned"):
        item["detail"] = (entry.get("milestone") or {}).get("title") or ""
    elif event == "cross-referenced":
        source = (entry.get("source") or {}).get("issue") or {}
        repo = ((source.get("repository") or {}).get("full_name")) or ""
        item["detail"] = f"{repo}#{source.get('number') or '?'}".lstrip("#")
        item["text"] = clean(source.get("title"))
        item["url"] = source.get("html_url") or ""
    return item


def github_code_item(comment):
    """One comment on a pull request's code."""
    count = (comment.get("reactions") or {}).get("total_count") or 0
    return {
        "id": f"code:{comment['id']}",
        "kind": "code",
        "state": str(count),
        "count": count,
        "who": (comment.get("user") or {}).get("login") or "",
        "path": comment.get("path") or "",
        "text": comment.get("body") or "",
        "url": comment.get("html_url") or "",
        "when": epoch(comment.get("created_at")) or 0,
    }


def gitlab_note_item(note, link):
    """One comment, or one of GitLab's own notes ("approved this merge
    request", "added 1 commit"), on a followed thread."""
    place = "merge_requests" if link["thread"] == "mr" else "issues"
    item = {
        "id": f"note:{note['id']}",
        "kind": "system" if note.get("system") else "comment",
        "state": "",
        "note": note["id"],
        "who": (note.get("author") or {}).get("username") or "",
        "text": note.get("body") or "",
        "path": "",
        "url": f"https://{link['host']}/{link['path']}/-/{place}/{link['number']}#note_{note['id']}",
        "when": epoch(note.get("created_at")) or 0,
    }
    if note.get("type") == "DiffNote":
        item["kind"] = "code"
        position = note.get("position") or {}
        item["path"] = position.get("new_path") or position.get("old_path") or ""
    return item


def system_note(text, noun):
    """(action, details) of one of GitLab's own notes: its first line, with
    "this merge request" made the thread's name, and the rest (a list of
    commits, say) as plain lines, without the "Compare" link."""
    lines = [line for line in html_to_text(text).splitlines() if line.strip()]
    if not lines:
        return noun, ""
    first = re.sub(r"[*`]", "", lines[0]).strip()
    if "this merge request" in first or "this issue" in first:
        first = first.replace("this merge request", noun).replace("this issue", noun)
    else:
        first += f" ({noun})"
    rest = [re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", line).strip() for line in lines[1:]]
    rest = [line for line in rest if line and not line.startswith("Compare with")]
    return first, "\n".join(rest)


def describe_follow(link, event, item):
    """One event on a followed thread as (plain text, HTML):

        following pull request #192
        linsui -> commented on merge request !50239
        octocat -> reacted 👍 to merge request !50239
        checks failed: pull request #192
    """
    noun = follow_noun(link)
    kind = item["kind"]
    who = item.get("who") or ""
    subject = item.get("title") or ""
    body = ""
    color = WHAT_COLOR
    url = item.get("url") or link["url"]

    if kind == "pipeline":
        return describe_gitlab(link, event, item)
    if kind == "summary":
        who = ""
        action = f"following {noun}"
        body = item["text"]
    elif kind == "comment":
        action = f"commented on {noun}"
        body = item["text"]
    elif kind == "code":
        action = f"commented on the code of {noun}"
        body = (f"{item['path']}:\n" if item["path"] else "") + item["text"]
    elif kind == "review":
        review = item.get("review")
        if review == "approved":
            action = f"approved {noun}"
        elif review == "changes_requested":
            action = f"asked for changes on {noun}"
            color = FAIL_COLOR
        elif review == "dismissed":
            action = f"review dismissed on {noun}"
            color = QUIET_COLOR
        else:
            action = f"reviewed {noun}"
        body = item["text"]
    elif kind == "reaction":
        action = f"reacted {item['emoji']} to {item['on'] or noun}"
        body = item.get("quote") or ""
    elif kind == "reactions":
        action = f"{len(item['reactions'])} new reactions to {item['on'] or noun}"
        names = {}
        for reaction in item["reactions"]:
            names.setdefault(reaction["emoji"], []).append(reaction["who"])
        lines = [item["quote"]] if item.get("quote") else []
        for emoji, who_gave in names.items():
            shown = ", ".join(who_gave[:FOLLOW_NAMES_SHOWN])
            if len(who_gave) > FOLLOW_NAMES_SHOWN:
                shown += f" and {len(who_gave) - FOLLOW_NAMES_SHOWN} more"
            lines.append(f"{emoji} {shown}")
        body = "\n".join(lines)
    elif kind == "commits":
        commits = item["commits"]
        action = f"pushed {plural(len(commits), 'commit')} to {noun}"
        shown = [f"{commit['sha']} {commit['text']}" for commit in commits[-FOLLOW_COMMITS_SHOWN:]]
        if len(commits) > FOLLOW_COMMITS_SHOWN:
            shown.insert(0, f"(and {len(commits) - FOLLOW_COMMITS_SHOWN} before these)")
        body = "\n".join(shown)
    elif kind == "checks":
        who = ""
        action = f"checks {item['state']}: {noun}"
        if item.get("failed"):
            body = "failed: " + ", ".join(item["failed"])
        if item["state"] == "failed":
            color = FAIL_COLOR
    elif kind == "system":
        action, body = system_note(item["text"], noun)
        if action.startswith("closed"):
            color = QUIET_COLOR
    else:
        action, body = timeline_action(item, noun)
        if item["event"] in ("closed", "head_ref_deleted"):
            color = QUIET_COLOR

    return render(who, action, subject, body, url, color)


def timeline_action(item, noun):
    """(action, details) of one GitHub timeline event on a followed thread."""
    event = item["event"]
    detail = item.get("detail") or ""
    actions = {
        "merged": f"merged {noun}",
        "closed": f"closed {noun}",
        "reopened": f"reopened {noun}",
        "ready_for_review": f"marked {noun} ready for review",
        "convert_to_draft": f"marked {noun} as draft",
        "renamed": f"renamed {noun}",
        "labeled": f"added the label {detail} to {noun}",
        "unlabeled": f"removed the label {detail} from {noun}",
        "review_requested": f"asked {detail} to review {noun}",
        "review_request_removed": f"no longer asks {detail} to review {noun}",
        "assigned": f"assigned {detail} to {noun}",
        "unassigned": f"unassigned {detail} from {noun}",
        "milestoned": f"added {noun} to the milestone {detail}",
        "demilestoned": f"removed {noun} from the milestone {detail}",
        "head_ref_force_pushed": f"force-pushed the branch of {noun}",
        "head_ref_deleted": f"deleted the branch of {noun}",
        "base_ref_changed": f"changed the target branch of {noun}",
        "cross-referenced": f"mentioned {noun} in {detail}",
        "locked": f"locked {noun}",
        "unlocked": f"unlocked {noun}",
        "auto_merge_enabled": f"turned on auto-merge for {noun}",
        "auto_merge_disabled": f"turned off auto-merge for {noun}",
        "deployed": f"deployed {noun}",
    }
    action = actions.get(event) or f"{event.replace('_', ' ')}: {noun}"
    if event == "renamed":
        return action, detail
    return action, item.get("text") or ""


def gather_reactions(found, also):
    """New reactions on one thing as one post: a single reaction as it is,
    several as one post listing who gave which emoji."""
    if len(found) == 1:
        event, item = found[0]
        item["also"] = also
        return event, item
    items = [item for _event, item in found]
    newest = items[-1]
    return "reactions", dict(newest, id=f"reactions:{newest['id']}", kind="reactions",
                             who="", reactions=items, also=items + also)


def plural(count, noun):
    """"1 comment", "3 comments"."""
    return f"{count} {noun}" + ("s" if count != 1 else "")


def first_line(text):
    """The start of a comment, to say which one a reaction is on."""
    lines = excerpt(text).splitlines()
    line = lines[0] if lines else ""
    if len(line) > QUOTE_CHARS:
        line = line[:QUOTE_CHARS].rsplit(" ", 1)[0].rstrip() + " …"
    return line


def reaction_summary(counts, emoji):
    """"👍 3  🎉 1" out of {"+1": 3, "hooray": 1}, or ""."""
    return "  ".join(f"{emoji.get(name, ':' + name + ':')} {count}"
                     for name, count in counts.items() if count)


def check_summary(runs, statuses):
    """(word, [failed names], how many) for a commit's checks and statuses:
    "running" while any is going, then "failed" or "passed"; word is "" when
    the commit has none."""
    pending, failed = False, []
    for run in runs:
        if run.get("status") != "completed":
            pending = True
        elif (run.get("conclusion") or "") in CHECK_FAILED:
            failed.append(run.get("name") or "?")
    for status in statuses:
        state = status.get("state") or ""
        if state == "pending":
            pending = True
        elif state in CHECK_FAILED:
            failed.append(status.get("context") or "?")
    total = len(runs) + len(statuses)
    if not total:
        return "", [], 0
    if pending:
        return "running", failed, total
    return ("failed" if failed else "passed"), failed, total


class TextOnly(HTMLParser):
    """The readable text of an HTML fragment, one line per block."""

    BLOCKS = {"br", "p", "div", "tr", "pre", "blockquote", "table", "ul", "ol",
              "h1", "h2", "h3", "h4", "h5", "h6"}
    SKIP = {"script", "style"}

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.parts = []
        self.skipping = 0

    def handle_starttag(self, tag, attrs):
        if tag in self.SKIP:
            self.skipping += 1
        elif tag == "li":
            self.parts.append("\n- ")
        elif tag in self.BLOCKS:
            self.parts.append("\n")

    def handle_endtag(self, tag):
        if tag in self.SKIP:
            self.skipping = max(0, self.skipping - 1)
        elif tag in self.BLOCKS or tag == "li":
            self.parts.append("\n")

    def handle_data(self, data):
        if not self.skipping:
            self.parts.append(data)


def html_to_text(fragment):
    parser = TextOnly()
    try:
        parser.feed(fragment)
        parser.close()
    except Exception:
        return ""
    return "".join(parser.parts)


def excerpt(text):
    """The first few lines of a longer text, cut on a word."""
    # Issue templates are full of <!-- instructions -->, which are not content.
    text = re.sub(r"<!--.*?-->", " ", text or "", flags=re.S)
    lines = [" ".join(line.split()) for line in text.splitlines()]
    lines = [line for line in lines if line and line != "-"]
    short = "\n".join(lines[:EXCERPT_LINES])
    if len(short) > EXCERPT_CHARS:
        short = short[:EXCERPT_CHARS].rsplit(" ", 1)[0].rstrip() + " …"
    elif len(lines) > EXCERPT_LINES:
        short += " …"
    return short


def clock(unix_time):
    """A Unix time as local HH:MM, for messages."""
    return datetime.datetime.fromtimestamp(unix_time).strftime("%H:%M")


# ---------------------------------------------------------------------------
# The bridge
# ---------------------------------------------------------------------------


def notify_social(**event):
    """A local hint only. A stopped task service must never delay the news room."""
    path = os.getenv("SOCIAL_SOCKET")
    if not path:
        return
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as sock:
            sock.setblocking(False)
            sock.sendto(json.dumps(event).encode(), path)
    except OSError as error:
        log.warning("Could not notify Social (%s)", type(error).__name__)


class Bridge:
    def __init__(self, cfg, state, github, gitlab=None, matrix=None):
        self.cfg = cfg
        self.state = state
        self.github = github
        self.gitlab = gitlab
        self.matrix = matrix
        self.users = {user["localpart"]: user for user in cfg["users"]}
        self.ready = {}  # localpart -> Puppet, once it is in the room
        self.titles = {}  # (repository, number) -> an issue's title
        self.projects = {}  # GitLab link key -> the project, as GitLab describes it
        self.followed_issues = {
            (repo_key(link), link["number"]) for link in cfg["links"]
            if link.get("site") == "github" and link.get("thread") == "issue"
        }

    def since(self, saved):
        """When a link started being watched, as a Unix time.

        A link primed before this was recorded counts from just before now,
        so whatever happened in the last two rounds still posts.
        """
        if saved["primed_at"]:
            return saved["primed_at"]
        if saved["primed"]:
            return int(time.time() - 2 * self.cfg["intervalSeconds"])
        return int(time.time())

    async def gather(self, link):
        """What one poll of a link found, or None if nothing changed:
        {posts: [(event, item)], quiet: [item], etag, branch, since}."""
        if link.get("kind") == "follow":
            return await self.gather_follow(link)
        if link.get("site") == "gitlab":
            return await self.gather_gitlab(link)
        if link["kind"] == "stars":
            return await self.gather_stars(link)

        saved = self.state.link(link["key"])
        since = self.since(saved)
        status, etag, body = await self.github.get(source_url(link), saved["etag"])
        if status == 304:
            return None

        kind = link["kind"]
        branch = ""
        followed = []
        if kind in ("issues", "pulls"):
            items = issue_items(body, kind)
        elif kind == "merges":
            items = pull_items(body)
        elif kind in ("comments", "reviews"):
            items = comment_items(body, kind, issues_only=link.get("issuesOnly", False))
            if kind == "comments" and self.followed_issues:
                # A followed issue posts its own timeline. Record those
                # replies quietly so dropping the follow cannot replay them.
                repo = repo_key(link)
                comments, items = items, []
                for item in comments:
                    if (repo, item["number"]) not in self.followed_issues:
                        items.append(item)
                    elif self.state.known(link["key"], item["id"]) is None:
                        followed.append(item)
        else:
            title, items = feed_items(body)
            branch = link.get("branch") or ""
            if kind == "commits" and not branch and ":" in title:
                # "Recent Commits to repo:main" names the default branch.
                branch = title.rpartition(":")[2]

        # A comment does not say what its issue is called; whatever a listing
        # of issues just said saves asking.
        if kind in ("issues", "pulls", "merges"):
            for item in items:
                self.titles[(repo_key(link), item["number"])] = item["title"]

        posts, quiet = plan(self.state, link, items, self.cfg["initialItems"], since)
        await self.enrich(link, posts)
        return {"posts": posts, "quiet": quiet + followed, "etag": etag, "branch": branch, "since": since}

    async def enrich(self, link, posts):
        """Fill in what a listing leaves out, for the items about to be posted:
        the title of a commented issue, who merged a pull request.

        Best effort and capped (LOOKUPS_PER_POLL): a title or a name is a
        nicety, and a post goes out without one rather than not at all.
        """
        lookups = 0
        for event, item in posts:
            if link["kind"] in ("comments", "reviews") and not item.get("subject"):
                cached = self.titles.get((repo_key(link), item["number"]))
                if cached is None:
                    if lookups >= LOOKUPS_PER_POLL:
                        continue
                    lookups += 1
                    cached = await self.issue_title(link, item["number"])
                item["subject"] = cached
            elif link["kind"] == "merges" and event in ("merged", "latest") and not item.get("merger"):
                if lookups >= LOOKUPS_PER_POLL:
                    continue
                lookups += 1
                item["merger"] = await self.merged_by(link, item["number"])

    async def issue_title(self, link, number):
        key = (repo_key(link), number)
        try:
            _status, _etag, body = await self.github.get(
                f"{API}/repos/{link['owner']}/{link['repo']}/issues/{number}"
            )
            title = clean(json.loads(body).get("title"))
        except Exception as error:
            log.info("%s: no title for #%s: %s", link["label"], number, error)
            return ""
        self.titles[key] = title
        return title

    async def merged_by(self, link, number):
        try:
            _status, _etag, body = await self.github.get(
                f"{API}/repos/{link['owner']}/{link['repo']}/pulls/{number}"
            )
            return (json.loads(body).get("merged_by") or {}).get("login") or ""
        except Exception as error:
            log.info("%s: no merger for #%s: %s", link["label"], number, error)
            return ""

    async def gather_stars(self, link):
        """Stars: the count from the repository itself, and who gave the new
        ones while the repository is small enough for that to be news."""
        key = link["key"]
        saved = self.state.link(key)
        since = self.since(saved)
        status, etag, body = await self.github.get(source_url(link), saved["etag"])
        if status == 304:
            return None

        count = int(json.loads(body).get("stargazers_count") or 0)
        known = self.state.known(key, "count") or ""
        previous = int(known) if known.isdigit() else None
        counter = {"id": "count", "state": str(count), "count": count}
        posts, quiet = [], []

        if not saved["primed"] or previous is None:
            # First look: only remember the count. A star count is news only
            # when it moves, so nothing is posted until it does.
            quiet.append(counter)
        elif count <= previous:
            # Unstarred, or unchanged: not news, but the count moves.
            if count != previous:
                quiet.append(counter)
        elif count <= STARS_BY_NAME:
            named = await self.new_stargazers(link, count, count - previous, since)
            if named:
                posts.extend(("starred", gazer) for gazer in named)
                quiet.append(counter)
            else:
                posts.append(("stars", dict(counter, added=count - previous)))
        elif milestone(count) > milestone(previous):
            posts.append(("milestone", dict(counter, milestone=milestone(count))))
        else:
            quiet.append(counter)

        return {"posts": posts, "quiet": quiet, "etag": etag, "branch": "", "since": since}

    async def new_stargazers(self, link, count, added, since):
        """Who gave the newest `added` stars, oldest first, or [] when that
        cannot be known (GitHub lists stargazers to logged-in callers only)."""
        if not self.github.token:
            return []
        repo = f"{link['owner']}/{link['repo']}"
        last = max(1, -(-count // 100))
        # The newest are at the end of the last page; reach back one page
        # when more arrived than the last page holds.
        pages = [last - 1, last] if last > 1 and count - (last - 1) * 100 < added else [last]
        gazers = []
        try:
            for page in pages:
                _status, _etag, body = await self.github.get(
                    f"{API}/repos/{repo}/stargazers?per_page=100&page={page}",
                    accept="application/vnd.github.star+json",
                )
                gazers.extend(json.loads(body))
        except Exception as error:
            log.info("%s: could not list stargazers: %s", link["label"], error)
            return []

        named = []
        for entry in gazers[-added:]:
            login = (entry.get("user") or {}).get("login") or ""
            if not login or self.state.known(link["key"], f"star:{login}") is not None:
                continue
            when = epoch(entry.get("starred_at"))
            if when is not None and when < since:
                continue
            named.append({"id": f"star:{login}", "state": "", "login": login,
                          "count": count, "url": f"{WEB}/{login}"})
        return named

    # --- GitLab ------------------------------------------------------------

    async def gather_gitlab(self, link):
        """One GitLab project: its merge requests, their pipelines and
        comments, its issues and a branch's pipelines, as the link says.

        The merge request listing is read whenever any of the first three is
        on, since the other two only look at the merge requests it holds.
        With `author` set that is the merge requests one person opened, which
        is what makes a busy project readable.
        """
        key = link["key"]
        saved = self.state.link(key)
        primed = saved["primed"]
        since = self.since(saved)
        host = link["host"]
        project = quote_path(link["path"])
        by_author = {"author_username": link["author"]} if link.get("author") else {}
        initial = self.cfg["initialItems"]
        posts, quiet = [], []

        mrs = []
        if link["mergeRequests"] or link["pipelines"] or link["comments"]:
            mrs = await self.gitlab.get(
                host, f"projects/{project}/merge_requests", state="all",
                order_by="updated_at", sort="desc", per_page=GITLAB_WINDOW, **by_author,
            )
        issues = []
        if link["issues"]:
            issues = await self.gitlab.get(
                host, f"projects/{project}/issues", state="all",
                order_by="updated_at", sort="desc", per_page=GITLAB_WINDOW, **by_author,
            )

        if link["mergeRequests"]:
            found, silent = plan_threads(
                self.state, key, [gitlab_thread_item(mr, "mr") for mr in mrs],
                primed, since, initial)
            posts += found
            quiet += silent
        if link["issues"]:
            found, silent = plan_threads(
                self.state, key, [gitlab_thread_item(issue, "issue") for issue in issues],
                primed, since, 0 if link["mergeRequests"] else initial)
            posts += found
            quiet += silent

        if link["pipelines"]:
            open_mrs = [mr for mr in mrs if mr.get("state") == "opened"][:GITLAB_PIPELINE_MRS]
            for mr in open_mrs:
                pipelines = await self.gitlab.get(
                    host, f"projects/{project}/merge_requests/{mr['iid']}/pipelines", per_page=5,
                )
                found, silent = self.plan_pipelines(
                    key, pipelines, primed, since, "pipeline",
                    mr=mr["iid"], title=clean(mr.get("title")))
                posts += found
                quiet += silent

        if link["branchPipelines"]:
            branch = link["branchPipelines"]
            if not isinstance(branch, str):
                branch = (await self.project_info(link)).get("default_branch") or "main"
            pipelines = await self.gitlab.get(
                host, f"projects/{project}/pipelines", ref=branch, per_page=20,
            )
            found, silent = self.plan_pipelines(key, pipelines, primed, since, "branch-pipeline")
            posts += found
            quiet += silent

        if link["comments"]:
            found, silent = await self.gitlab_comments(link, mrs, issues, primed, since)
            posts += found
            quiet += silent

        # Failed pipelines say which jobs failed: one more request each, and
        # only for those, so a passing pipeline costs nothing extra.
        for event, item in posts:
            if item["kind"] == "pipeline" and item["state"] == "failed":
                item["jobs"] = await self.failed_jobs(host, item)

        # One timeline, whatever part of the project each post came from.
        posts.sort(key=lambda post: post[1].get("when") or 0)
        return {"posts": posts, "quiet": quiet, "etag": None, "branch": "", "since": since}

    def plan_pipelines(self, key, pipelines, primed, since, prefix, mr=None, title=""):
        """Pipelines that reached their last word since they were last seen:
        passed, failed or canceled. Running and pending are only noted."""
        posts, quiet = [], []
        for pipeline in reversed(pipelines):
            status = pipeline.get("status") or ""
            item = {
                "id": f"{prefix}:{pipeline['id']}",
                "kind": "pipeline",
                "state": status,
                "pid": pipeline["id"],
                "project": pipeline.get("project_id"),
                "url": pipeline.get("web_url") or "",
                "ref": pipeline.get("ref") or "",
                "sha": (pipeline.get("sha") or "")[:8],
                "mr": mr,
                "title": title,
                "when": epoch(pipeline.get("updated_at") or pipeline.get("created_at")) or 0,
            }
            known = self.state.known(key, item["id"])
            if known == status:
                continue
            if (primed and status in PIPELINE_DONE
                    and (known is not None or item["when"] >= since)):
                posts.append(("pipeline", item))
            else:
                quiet.append(item)
        return posts, quiet

    async def failed_jobs(self, host, item):
        try:
            jobs = await self.gitlab.get(
                host, f"projects/{item['project']}/pipelines/{item['pid']}/jobs",
                **{"scope[]": "failed", "per_page": 20},
            )
        except Exception as error:
            log.info("no failed jobs for pipeline %s: %s", item["pid"], error)
            return []
        return [job.get("name") or "?" for job in jobs]

    async def gitlab_comments(self, link, mrs, issues, primed, since):
        """Comments on the watched merge requests (and issues, when those are
        watched), from the project's events.

        Events rather than each merge request's notes: one request covers
        every thread, and unlike the notes it needs no token for a public
        project. System notes ("added 1 commit") are not comments.
        """
        key = link["key"]
        host = link["host"]
        project = quote_path(link["path"])
        narrowed = bool(link.get("author"))
        threads = {("MergeRequest", mr["iid"]): mr for mr in mrs}
        threads.update({("Issue", issue["iid"]): issue for issue in issues})
        wanted = {"MergeRequest"} | ({"Issue"} if link["issues"] else set())
        last = float(self.state.get(f"polled:{key}") or 0)
        posts, quiet = [], []

        for page in range(1, GITLAB_EVENT_PAGES + 1):
            events = await self.gitlab.get(
                host, f"projects/{project}/events", action="commented",
                per_page=100, page=page,
            )
            for event in events:
                note = event.get("note") or {}
                noteable = note.get("noteable_type")
                iid = note.get("noteable_iid")
                if not note or note.get("system") or noteable not in wanted:
                    continue
                thread = threads.get((noteable, iid))
                if narrowed and thread is None:
                    continue
                on = "mr" if noteable == "MergeRequest" else "issue"
                place = "merge_requests" if on == "mr" else "issues"
                item = {
                    "id": f"note:{note['id']}",
                    "kind": "note",
                    "state": "",
                    "on": on,
                    "iid": iid,
                    "title": clean((thread or {}).get("title") or event.get("target_title")),
                    "url": f"https://{host}/{link['path']}/-/{place}/{iid}#note_{note['id']}",
                    "author": event.get("author_username")
                    or (note.get("author") or {}).get("username") or "",
                    "text": note.get("body") or "",
                    "when": epoch(note.get("created_at") or event.get("created_at")) or 0,
                }
                if self.state.known(key, item["id"]) is not None:
                    continue
                if primed and item["when"] >= since:
                    posts.append(("comment", item))
                else:
                    quiet.append(item)
            # Another page only while this one was full and still reached
            # back no further than the last poll.
            oldest = min((epoch(event.get("created_at")) or 0 for event in events), default=0)
            if not primed or len(events) < 100 or oldest <= last:
                break

        self.state.put(f"polled:{key}", str(int(time.time())))
        return posts, quiet

    async def project_info(self, link):
        """The project as GitLab describes it: default branch, avatar."""
        info = self.projects.get(link["key"])
        if info is None:
            info = await self.gitlab.get(
                link["host"], f"projects/{quote_path(link['path'])}"
            )
            self.projects[link["key"]] = info
        return info

    # --- following one thread ----------------------------------------------

    async def gather_follow(self, link):
        """One followed pull request, merge request or issue: what happened
        on it since the last poll, as one timeline.

        The first poll posts one line of where it stands (open, checks,
        comments, reactions) and records the rest as seen.
        """
        saved = self.state.link(link["key"])
        since = self.since(saved)
        meta = {}
        if link["site"] == "gitlab":
            posts, quiet, summary = await self.follow_gitlab(link, saved["primed"], since)
        else:
            posts, quiet, summary = await self.follow_github(link, saved["primed"], since, meta)
        if not saved["primed"]:
            posts = [("latest", summary)] if self.cfg["initialItems"] > 0 else []
        posts.sort(key=lambda post: post[1].get("when") or 0)
        return {"posts": posts, "quiet": quiet, "etag": None, "branch": "",
                "since": since, "meta": meta}

    def sort_out(self, key, items, primed, since):
        """(posts, quiet) of items read in one poll: one not seen before is
        posted once the thread is primed, if it is not older than that."""
        posts, quiet = [], []
        for item in items:
            if self.state.known(key, item["id"]) is not None:
                continue
            if primed and (item.get("when") or 0) >= since:
                posts.append((item["kind"], item))
            else:
                quiet.append(item)
        return posts, quiet

    async def github_json(self, url):
        _status, _etag, body = await self.github.get(url)
        return json.loads(body)

    async def follow_github(self, link, primed, since, meta):
        """A GitHub pull request or issue: its timeline (comments, reviews,
        merges, labels...), the comments on its code, its checks, and the
        emoji reactions on it and on its comments.

        Five requests a poll for an open pull request (the thread, its pull
        request side, the timeline, the checks and the statuses), fewer for
        a closed one or an issue, plus one for each thing whose reactions
        went up.
        """
        key = link["key"]
        base = f"{API}/repos/{link['owner']}/{link['repo']}"
        number = link["number"]
        issue = await self.github_json(f"{base}/issues/{number}")
        pull = None
        if issue.get("pull_request"):
            pull = await self.github_json(f"{base}/pulls/{number}")
        title = clean(issue.get("title"))
        posts, quiet = [], []

        # The timeline, from the page the last poll ended on. On a thread
        # with more than a hundred events, reactions are then only noticed
        # on the comments of the pages still read.
        first = int(self.state.get(f"timeline-page:{key}") or 1)
        page, entries = first, []
        while True:
            batch = await self.github_json(
                f"{base}/issues/{number}/timeline?per_page={FOLLOW_PAGE}&page={page}")
            entries += batch
            if len(batch) < FOLLOW_PAGE or page >= first + FOLLOW_PAGES - 1:
                break
            page += 1
        meta[f"timeline-page:{key}"] = str(page)
        items = [item for item in map(github_timeline_item, entries) if item]

        # Comments on the code, which the timeline leaves out.
        if pull and pull.get("review_comments"):
            last = -(-pull["review_comments"] // FOLLOW_PAGE)
            for code_page in range(int(self.state.get(f"code-page:{key}") or 1), last + 1):
                items += [github_code_item(comment) for comment in await self.github_json(
                    f"{base}/pulls/{number}/comments?per_page={FOLLOW_PAGE}&page={code_page}")]
            meta[f"code-page:{key}"] = str(last)

        for item in items:
            item["title"] = title

        # Commits arrive in pushes: everything new in one poll is one post.
        commits = [item for item in items if item["kind"] == "commit"]
        new_commits = [item for item in commits if self.state.known(key, item["id"]) is None]
        if new_commits and primed:
            last_commit = new_commits[-1]
            posts.append(("commits", {
                "id": f"push:{last_commit['id']}", "kind": "commits", "state": "",
                "who": last_commit["who"], "title": title, "commits": new_commits,
                "url": f"{link['url']}/commits" if pull else link["url"],
                "when": max(commit["when"] for commit in new_commits),
                "also": new_commits,
            }))
        else:
            quiet += new_commits
        others = [item for item in items if item["kind"] != "commit"]
        # A review that only holds comments on the code says nothing itself.
        others = [item for item in others
                  if not (item["kind"] == "review" and item["review"] == "commented"
                          and not item["text"].strip())]
        found, silent = self.sort_out(key, others, primed, since)
        # A comment posted now is saved with no reactions, so the ones it
        # already has are posted next time.
        for _event, item in found:
            if item["kind"] in ("comment", "code"):
                item["state"] = "0"
        posts += found
        quiet += silent

        # Reactions: on the thread itself, and on each comment whose count
        # went up since the last poll.
        reactions = issue.get("reactions") or {}
        targets = [({"id": "thread", "kind": "thread", "state": str(reactions.get("total_count") or 0),
                     "count": reactions.get("total_count") or 0},
                    f"{base}/issues/{number}/reactions", None, "")]
        for item in others:
            if item["kind"] == "comment":
                url = f"{base}/issues/comments/{item['id'].partition(':')[2]}/reactions"
            elif item["kind"] == "code":
                url = f"{base}/pulls/comments/{item['id'].partition(':')[2]}/reactions"
            else:
                continue
            targets.append((item, url, f"{item['who']}'s comment on {follow_noun(link)}",
                            item["text"]))
        lookups = 0
        for target, url, on, quote in targets:
            known = self.state.known(key, target["id"])
            if known is None:
                if target["kind"] == "thread":
                    quiet.append(target)
                continue
            if not known.isdigit() or target["count"] == int(known):
                continue
            if target["count"] < int(known) or not primed:
                quiet.append(target)
                continue
            if lookups >= LOOKUPS_PER_POLL:
                continue
            lookups += 1
            given = []
            # Oldest first: the newest are on the last page, or reach back
            # into the one before it.
            last = max(1, -(-target["count"] // FOLLOW_PAGE))
            listed = []
            for page in range(max(1, last - 1), last + 1):
                listed += await self.github_json(f"{url}?per_page={FOLLOW_PAGE}&page={page}")
            for reaction in listed:
                given.append({
                    "id": f"reaction:{reaction['id']}",
                    "kind": "reaction",
                    "state": "",
                    "who": (reaction.get("user") or {}).get("login") or "",
                    "emoji": GITHUB_EMOJI.get(reaction.get("content"), reaction.get("content") or "?"),
                    "on": on,
                    "quote": first_line(quote),
                    "title": title,
                    "url": target.get("url") or link["url"],
                    "when": epoch(reaction.get("created_at")) or 0,
                })
            found, silent = self.sort_out(key, given, primed, since)
            quiet += silent
            if found:
                # The new count is saved with the post, so a failure tries
                # them again.
                posts.append(gather_reactions(found, [target]))
            else:
                quiet.append(target)

        # Checks, while the pull request is open.
        state = "merged" if (pull or {}).get("merged") else issue.get("state") or "open"
        if state == "open" and (pull or {}).get("draft"):
            state = "draft"
        checks = ""
        if pull and pull.get("state") == "open":
            sha = (pull.get("head") or {}).get("sha") or ""
            runs = (await self.github_json(
                f"{base}/commits/{sha}/check-runs?per_page=100")).get("check_runs") or []
            statuses = (await self.github_json(
                f"{base}/commits/{sha}/status")).get("statuses") or []
            word, failed, total = check_summary(runs, statuses)
            checks = word
            item = {"id": f"checks:{sha}", "kind": "checks", "state": word, "failed": failed,
                    "title": title, "url": f"{link['url']}/checks", "when": time.time()}
            item["runs"] = sorted({
                match[1] for run in runs if run.get("conclusion") in CHECK_FAILED - {"cancelled"}
                if (match := re.search(r"/actions/runs/(\d+)", run.get("details_url") or ""))
            })
            known = self.state.known(key, item["id"])
            if word and known != word:
                if primed and word in ("passed", "failed"):
                    posts.append(("checks", item))
                else:
                    quiet.append(item)

        comments = issue.get("comments") or 0
        parts = [state, f"opened by {(issue.get('user') or {}).get('login') or '?'}",
                 plural(comments, "comment")]
        if checks:
            parts.append(f"checks {checks}")
        counts = {name: reactions.get(name) or 0 for name in GITHUB_EMOJI}
        if reaction_summary(counts, GITHUB_EMOJI):
            parts.append(reaction_summary(counts, GITHUB_EMOJI))
        summary = {"id": "summary", "kind": "summary", "state": state, "title": title,
                   "text": ", ".join(parts), "url": link["url"], "when": time.time()}
        return posts, quiet, summary

    async def follow_gitlab(self, link, primed, since):
        """A GitLab merge request or issue: its comments and GitLab's own
        notes (approvals, commits, state changes), its pipelines, and the
        emoji reactions on it and on its newest comments.

        Comments need gitlab.token (GitLab hides them from callers without
        one, even on a public project); without it only the state, the
        pipelines and the reactions on the thread itself are followed.
        """
        key = link["key"]
        host = link["host"]
        project = quote_path(link["path"])
        iid = link["number"]
        place = "merge_requests" if link["thread"] == "mr" else "issues"
        noun = follow_noun(link)
        thread = await self.gitlab.get(host, f"projects/{project}/{place}/{iid}")
        title = clean(thread.get("title"))
        state = gitlab_thread_state(thread, link["thread"])
        posts, quiet = [], []

        try:
            notes = await self.gitlab.get(
                host, f"projects/{project}/{place}/{iid}/notes",
                sort="desc", order_by="created_at", per_page=100)
        except RuntimeError as error:
            if "HTTP 401" not in str(error) and "HTTP 403" not in str(error):
                raise
            log.info("%s: comments need gitlab.token: %s", link["label"], error)
            notes = None

        items = []
        if notes is not None:
            items = [gitlab_note_item(note, link) for note in reversed(notes)]
            for item in items:
                item["title"] = title
            found, silent = self.sort_out(key, items, primed, since)
            posts += found
            quiet += silent
        else:
            # Without the notes, a change of state is read off the thread.
            known = self.state.known(key, "state")
            event = ({"merged": "merged", "closed": "closed", "draft": "convert_to_draft"}.get(state)
                     or ("ready_for_review" if known == "draft" else "reopened"))
            change = {"id": "state", "kind": "event", "event": event, "state": state,
                      "who": "", "detail": "", "text": "", "title": title,
                      "url": link["url"], "when": time.time()}
            if primed and known is not None and known != state:
                posts.append(("event", change))
            elif known != state:
                quiet.append(change)

        # Reactions on the thread, and on its newest comments.
        sources = [(f"projects/{project}/{place}/{iid}/award_emoji", noun, "", link["url"])]
        comments = [item for item in items if item["kind"] in ("comment", "code")]
        for item in comments[-FOLLOW_NOTE_AWARDS:]:
            sources.append((f"projects/{project}/{place}/{iid}/notes/{item['note']}/award_emoji",
                            f"{item['who']}'s comment on {noun}", item["text"], item["url"]))
        for path, on, quote, url in sources:
            awards = []
            for award in await self.gitlab.get(host, path, per_page=100):
                name = award.get("name") or "?"
                awards.append({
                    "id": f"award:{award['id']}",
                    "kind": "reaction",
                    "state": "",
                    "who": (award.get("user") or {}).get("username") or "",
                    "emoji": GITLAB_EMOJI.get(name, f":{name}:"),
                    "on": on,
                    "quote": first_line(quote),
                    "title": title,
                    "url": url,
                    "when": epoch(award.get("created_at")) or 0,
                })
            found, silent = self.sort_out(key, awards, primed, since)
            if found:
                posts.append(gather_reactions(found, []))
            quiet += silent

        # Pipelines, while the merge request is open.
        pipeline = ""
        if link["thread"] == "mr" and thread.get("state") == "opened":
            pipelines = await self.gitlab.get(
                host, f"projects/{project}/merge_requests/{iid}/pipelines", per_page=5)
            found, silent = self.plan_pipelines(
                key, pipelines, primed, since, "pipeline", mr=iid, title=title)
            for _event, item in found:
                if item["state"] == "failed":
                    item["jobs"] = await self.failed_jobs(host, item)
            posts += found
            quiet += silent
            if pipelines:
                pipeline = PIPELINE_DONE.get(pipelines[0].get("status"), pipelines[0].get("status") or "")

        count = thread.get("user_notes_count") or 0
        parts = [state, f"opened by {(thread.get('author') or {}).get('username') or '?'}",
                 plural(count, "comment")]
        if pipeline:
            parts.append(f"pipeline {pipeline}")
        votes = {"thumbsup": thread.get("upvotes") or 0, "thumbsdown": thread.get("downvotes") or 0}
        if reaction_summary(votes, GITLAB_EMOJI):
            parts.append(reaction_summary(votes, GITLAB_EMOJI))
        summary = {"id": "summary", "kind": "summary", "state": state, "title": title,
                   "text": ", ".join(parts), "url": link["url"], "when": time.time()}
        return posts, quiet, summary

    # --- posting -----------------------------------------------------------

    def describe(self, link, event, item, branch=""):
        if link.get("kind") == "follow":
            return describe_follow(link, event, item)
        if link.get("site") == "gitlab":
            return describe_gitlab(link, event, item)
        return describe(link, event, item, branch)

    async def poll(self, link):
        """Fetch one link and post what is new. Returns how many posted."""
        found = await self.gather(link)
        # Use the result before attempting to post to Matrix. In particular
        # a followed merge request can build in a project we don't belong to.
        site = link["site"]
        project = link["path"] if site == "gitlab" else repo_key(link)
        host = link.get("host", "github.com")
        if found:
            for event, item in found["posts"]:
                if event == "pipeline" and item["state"] == "failed":
                    notify_social(site=site, host=host, project=project, pipeline=item["pid"],
                                  url=item["url"], ref=item["ref"])
                if event == "checks" and item["state"] == "failed":
                    for run in item["runs"]:
                        notify_social(site=site, host=host, project=project, run=run)
        notify_social(site=site, host=host, project=project)
        if found is None:
            return 0
        key = link["key"]
        posts = found["posts"]

        for item in found["quiet"]:
            self.state.remember(key, item)
        if posts:
            room_id = await self.room()
            puppet = await self.puppet(link["user"], room_id)
        for event, item in posts:
            plain, html = self.describe(link, event, item, found["branch"])
            await puppet.send_html(room_id, plain, html, msgtype="m.notice")
            # One at a time, so a failure part-way leaves the rest for the
            # next poll instead of losing them. "also" is what a post stands
            # for besides itself: the commits of a push, a comment's new
            # reaction count.
            self.state.remember(key, item)
            for other in item.get("also") or []:
                self.state.remember(key, other)

        # Saved last: if anything above failed, the old etag makes the next
        # poll read this answer again instead of hearing "not modified".
        for name, value in (found.get("meta") or {}).items():
            self.state.put(name, value)
        self.state.save_link(key, etag=found["etag"], primed=1, primed_at=found["since"])
        return len(posts)

    def user_id(self, localpart):
        return f"@{localpart}:{self.cfg['serverName']}"

    async def room(self):
        """The one room, made the first time it is needed.

        Made rather than joined: a bot cannot invite itself into a room that
        someone else made, but a room it makes it is already in. The owners
        are invited as admins, so the room does not belong to a robot.
        """
        room_id = self.state.get("room_id")
        if room_id:
            return room_id
        room_id = await self.matrix.create_room(self.cfg["room"], self.cfg["owners"])
        self.state.put("room_id", room_id)
        self.state.put("room", self.cfg["room"])
        log.info("created %r (%s)", self.cfg["room"], room_id)
        return room_id

    async def picture(self, user):
        """(bytes, content type, file name) of a user's picture, or None if
        it has none: the owner's for GitHub, the project's (or its group's)
        for GitLab."""
        if user.get("site") == "gitlab":
            info = await self.gitlab.get(
                user["host"], f"projects/{quote_path(user['path'])}"
            )
            url = info.get("avatar_url") or (info.get("namespace") or {}).get("avatar_url")
            if not url:
                return None
            if url.startswith("/"):
                url = f"https://{user['host']}{url}"
            data, kind = await self.gitlab.download(url)
            return data, kind, os.path.basename(urllib.parse.urlsplit(url).path) or "avatar"
        _status, _etag, data = await self.github.get(
            f"{WEB}/{urllib.parse.quote(user['owner'])}.png?size=128"
        )
        return data, "image/png", f"{user['owner']}.png"

    async def puppet(self, localpart, room_id):
        """A repository's user, registered, named and in the room."""
        if localpart in self.ready:
            return self.ready[localpart]
        user = self.users[localpart]
        user_id = self.user_id(localpart)
        puppet = Puppet(self.matrix, user_id)
        saved = self.state.user(user_id)

        if saved["name"] is None:
            try:
                await self.matrix._request("POST", "register", json_body={
                    "type": "m.login.application_service",
                    "username": localpart,
                    "inhibit_login": True,
                })
                log.info("registered %s", user_id)
            except RuntimeError as error:
                if "M_USER_IN_USE" not in str(error):
                    raise

        if saved["name"] != user["name"]:
            await puppet._request(
                "PUT", f"profile/{urllib.parse.quote(user_id)}/displayname",
                json_body={"displayname": user["name"]},
            )
            self.state.save_user(user_id, name=user["name"])

        if self.cfg["avatars"] and not saved["avatar"]:
            # Only a nicety: a picture that will not load is tried again on
            # the next start, and never stops a post.
            try:
                picture = await self.picture(user)
                if picture:
                    data, kind, name = picture
                    mxc = await self.matrix.upload(data, kind, name)
                    await puppet._request(
                        "PUT", f"profile/{urllib.parse.quote(user_id)}/avatar_url",
                        json_body={"avatar_url": mxc},
                    )
                # No picture at all is an answer too: not asked again.
                self.state.save_user(user_id, avatar=1)
            except Exception as error:
                log.warning("no picture for %s: %s", user_id, error)

        if saved["room_id"] != room_id:
            # The room is private: the bot invites, then the user accepts.
            try:
                await self.matrix._request(
                    "POST", f"rooms/{urllib.parse.quote(room_id)}/invite",
                    json_body={"user_id": user_id},
                )
            except RuntimeError as error:
                # Already in it (a lost state file, say) is fine.
                log.info("invite %s: %s", user_id, error)
            await puppet.join(room_id)
            self.state.save_user(user_id, room_id=room_id)

        self.ready[localpart] = puppet
        return puppet

    async def setup(self):
        """Make the room, rename it, and say goodbye in the old rooms."""
        room_id = await self.room()
        if self.state.get("room") != self.cfg["room"]:
            try:
                # The shared Matrix client has no call for this, and other
                # bridges use it too, so its request helper is used directly.
                await self.matrix._request(
                    "PUT",
                    f"rooms/{urllib.parse.quote(room_id)}/state/m.room.name/",
                    json_body={"name": self.cfg["room"]},
                )
                self.state.put("room", self.cfg["room"])
                log.info("renamed %s to %r", room_id, self.cfg["room"])
            except Exception as error:
                log.warning("could not rename %s: %s", room_id, error)

        for old in self.state.old_rooms():
            if old == room_id or self.state.get(f"moved:{old}"):
                continue
            try:
                await self.matrix.send_text(
                    old,
                    f"GitHub news now goes to the room \"{self.cfg['room']}\", one user per "
                    "repository. Nothing new will be posted here; this room can be left.",
                )
            except Exception as error:
                log.warning("could not leave a note in %s: %s", old, error)
            self.state.put(f"moved:{old}", "1")

    async def run_forever(self):
        links = self.cfg["links"]
        interval = self.cfg["intervalSeconds"]
        spacing = interval / len(links)
        start = time.monotonic()
        # Spread evenly over one interval: each site gets one request (or one
        # GitLab project's few) every `spacing` seconds instead of all at once.
        due = {link["key"]: start + index * spacing for index, link in enumerate(links)}
        remaining = set(due)

        while True:
            link = min(links, key=lambda each: due[each["key"]])
            await asyncio.sleep(max(MIN_GAP, due[link["key"]] - time.monotonic()))
            # After a long stall, rejoin the cadence rather than catching up
            # with a burst.
            due[link["key"]] = max(due[link["key"]] + interval, time.monotonic() + spacing)
            try:
                posted = await self.poll(link)
                if posted:
                    log.info("%s: posted %d", link["label"], posted)
            except RateLimited as error:
                # Try again when the site said to, not a whole interval later.
                log.warning("%s: %s", link["url"], error)
                due[link["key"]] = time.monotonic() + max(MIN_GAP, error.until - time.time())
            except Exception as error:
                # One broken link must not stop the others; it is tried again
                # on its next turn.
                log.error("%s: %s", link["url"], error)
            # Rate limits can reorder the links. Tell Social to cover the
            # unlisted projects only after every link has had a turn.
            remaining.discard(link["key"])
            if not remaining:
                notify_social(site="all")
                remaining = set(due)

    async def preview(self, link):
        """Print what poll() would post for one link, changing nothing."""
        saved = self.state.link(link["key"])
        name = self.users[link["user"]]["name"]
        reads = (link["url"] if link.get("site") == "gitlab" or link.get("kind") == "follow"
                 else source_url(link))
        print(f"\n{link['label']}\n  as:    {name} ({self.user_id(link['user'])})"
              f"\n  reads: {reads}")
        found = await self.gather(link)
        if found is None:
            print("  not modified since the service last looked: nothing to post")
            return
        posts, quiet = found["posts"], found["quiet"]
        if saved["primed"]:
            print(f"  {len(posts)} to post, {len(quiet)} to note quietly")
        else:
            print(f"  first run: would post {len(posts)} and mark {len(quiet)} as seen")
        for event, item in posts:
            plain, _html = self.describe(link, event, item, found["branch"])
            print("  ---")
            print("\n".join("  | " + line for line in plain.splitlines()))


def repo_key(link):
    return f"{link['owner']}/{link['repo']}".lower()


def quote_path(path):
    """A GitLab project path as its API wants it: group%2Fproject."""
    return urllib.parse.quote(path, safe="")


async def wait_for_homeserver(session, homeserver):
    """Until Synapse answers: it may still be starting after a rebuild."""
    url = f"{homeserver.rstrip('/')}/_matrix/client/versions"
    for attempt in range(60):
        try:
            async with session.get(url, timeout=aiohttp.ClientTimeout(total=10)) as response:
                if response.status == 200:
                    return
        except (aiohttp.ClientError, asyncio.TimeoutError):
            pass
        if attempt == 0:
            log.info("waiting for Synapse at %s", homeserver)
        await asyncio.sleep(5)
    raise SystemExit(f"Synapse at {homeserver} did not answer for 5 minutes")


async def run(cfg):
    if not cfg["links"]:
        raise SystemExit("nothing to watch: add repositories to services.synapse.bridges.github.repos")
    state = State(cfg["statePath"], dry_run=False)
    async with aiohttp.ClientSession(cookie_jar=aiohttp.DummyCookieJar()) as session:
        await wait_for_homeserver(session, cfg["homeserver"])
        # An appservice needs no login: its token is in the registration
        # Synapse loaded, and without ?user_id= it acts as the bot.
        bot = Matrix(session, cfg["homeserver"],
                     f"@{cfg['sender']}:{cfg['serverName']}", cfg["asToken"])
        github = GitHub(session, cfg)
        bridge = Bridge(cfg, state, github, GitLab(session, cfg), bot)
        await bridge.setup()
        log.info("posting as %d user(s), watching %d item(s), GitHub %s",
                 len(cfg["users"]), len(cfg["links"]),
                 "with a token" if github.token else "without a token")
        await bridge.run_forever()


async def dry_run(cfg):
    state = State(cfg["statePath"], dry_run=True)
    failed = 0
    async with aiohttp.ClientSession(cookie_jar=aiohttp.DummyCookieJar()) as session:
        github = GitHub(session, cfg)
        bridge = Bridge(cfg, state, github, GitLab(session, cfg))
        for index, link in enumerate(cfg["links"]):
            if index:
                await asyncio.sleep(1)  # gently, even for a one-off
            try:
                await bridge.preview(link)
            except Exception as error:
                failed += 1
                print(f"  FAILED: {error}")
        if github.remaining is not None:
            print(f"\nGitHub API requests left this hour: {github.remaining}")
    print(f"\n{len(cfg['links']) - failed} of {len(cfg['links'])} item(s) fetched")
    return 1 if failed else 0


def main():
    parser = argparse.ArgumentParser(
        description="Post news from GitHub repositories and GitLab projects into Matrix."
    )
    parser.add_argument("--config", required=True, help="the JSON file github.nix writes")
    parser.add_argument(
        "--dry-run", action="store_true",
        help="fetch every item once and print what would be posted; "
             "no Matrix login and no saved changes",
    )
    args = parser.parse_args()

    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    with open(args.config, encoding="utf-8") as handle:
        cfg = json.load(handle)

    try:
        if args.dry_run:
            return asyncio.run(dry_run(cfg))
        asyncio.run(run(cfg))
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
''
