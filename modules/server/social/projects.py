"""Read conversations and failed builds from GitHub and GitLab.

GitHub conversations come from the account's notifications, whatever the
repository. GitLab has no such feed, so its member projects, the account's own
issues and merge requests, and its to-do list are read instead.
"""

from datetime import datetime, timezone
from functools import partial
import re
import time
from urllib.parse import quote

import aiohttp

DAY = 86400
GITHUB_API = re.compile(r"/repos/[^/]+/[^/]+/(issues|pulls|discussions|commits)/(\w+)$")
GITHUB_PAGE = re.compile(r"https://github\.com/([^/]+/[^/]+)/(issues|pull|discussions|commit)/(\w+)$")
GITHUB_KINDS = {  # In the API: (in the page address, in a title)
    "issues": ("issues", "issue"), "pulls": ("pull", "pull request"),
    "discussions": ("discussions", "discussion"), "commits": ("commit", "commit"),
}
# GitHub sends these when somebody wants something from me, even without a new comment.
ASKED = ("assign", "mention", "team_mention", "review_requested")


async def pages(api, path, size=100, **params):
    page = 1
    while True:
        rows = await api.get(path, page=page, per_page=size, **params)
        if not isinstance(rows, list):
            raise ValueError("Expected a page of results")
        for row in rows:
            yield row
        if len(rows) < size:
            return
        page += 1


def timestamp(text):
    return datetime.fromisoformat(text).timestamp()


def iso(seconds):
    return datetime.fromtimestamp(seconds, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def record(state, thread, me, author, created, since, comment=0):
    # Logins can change. An organisation, an issue opener or someone with
    # the same display name is not necessarily the signed-in account.
    if not author or not author.get("id") or not created:
        return
    when = timestamp(created)
    if when < since:
        return
    mine = author["id"] == me
    if mine and not comment:
        return  # Opening my own issue creates no obligation to answer it.
    key, title, url = thread
    state.record(key, int(when * 1_000_000), comment, mine, title, url)


def failed_run(state, name, run, workflow=""):
    # A failed build is a task to dismiss once, even if the news bridge
    # and the authenticated API both report it, or several jobs failed.
    title = f"GitHub · {name} · Failed build #{run}"
    if workflow:
        title += f" · {workflow}"
    state.record(f"github/run/{run}", 1, 0, False, title, f"https://github.com/{name}/actions/runs/{run}")


def failed_pipeline(state, host, name, pipeline, ref, url):
    if not url.startswith(f"https://{host}/"):
        url = f"https://{host}/{name}/-/pipelines/{pipeline}"
    title = f"GitLab · {name} · Failed pipeline #{pipeline}"
    if ref:
        title += f" · {ref}"
    state.record(f"gitlab/{host}/pipeline/{pipeline}", 1, 0, False, title, url)


def limited(error):
    headers = error.headers or {}
    return (error.status in (401, 429) or "Retry-After" in headers
            or headers.get("X-RateLimit-Remaining") == "0")


def retry_after(error):
    """Seconds the site asked us to stay away, or 0."""
    headers = getattr(error, "headers", None) or {}
    try:
        if "Retry-After" in headers:
            seconds = int(headers["Retry-After"])
        elif headers.get("X-RateLimit-Remaining") == "0":
            seconds = int(headers["X-RateLimit-Reset"]) - time.time()
        else:
            return 0
    except (KeyError, ValueError):
        return 0
    return min(3600, max(0, seconds))


async def catch_up(state, key, start, fetch):
    """Read what changed since the last complete check."""
    now = int(time.time())
    # Overlap for second-resolution timestamps and changes during pagination.
    await fetch(max(start, int(state.cursor(key) or start) - 120))
    state.save(key, now)


async def each(rows, check):
    # One broken project or conversation must not hold up the others.
    failure = None
    async for row in rows:
        try:
            await check(row)
        except aiohttp.ClientResponseError as error:
            if limited(error):
                raise
            if error.status not in (403, 404, 410, 451):  # Gone, disabled or not ours to read.
                failure = error
    if failure:
        raise failure


async def steps(*jobs):
    # Later steps still run when an earlier one fails.
    failure = None
    for job in jobs:
        try:
            await job()
        except aiohttp.ClientResponseError as error:
            if limited(error):
                raise
            failure = error
    if failure:
        raise failure


async def identity(api):
    user, _ = await api.cached("/user", lambda user: {key: user.get(key) for key in ("id", "login")})
    if not user["id"]:
        raise ValueError("No signed-in account")
    return user


async def open_pages(tasks, pattern):
    for uid, url in await tasks():
        match = pattern.match(url)
        if match:
            yield uid, match


# --- GitHub ----------------------------------------------------------------


async def github_thread(api, state, me, key, name, kind, number, since, force=False):
    """Read one conversation. Unless forced, only if it changed since the last look."""
    base = f"/repos/{name}"
    path = f"{base}/{'issues' if kind == 'pulls' else kind}/{number}"
    item, changed = await api.cached(path, lambda item: {
        "title": item.get("title") or "", "created_at": item.get("created_at"),
        "user": {"id": (item.get("user") or {}).get("id")}})
    if not (changed or force):
        return
    page, word = GITHUB_KINDS[kind]
    label = f"{word} {number[:7]}" if kind == "commits" else f"{word} #{number} · {item['title']}"
    thread = (key, f"GitHub · {name} {label}", f"https://github.com/{name}/{page}/{number}")
    try:
        record(state, thread, me, item["user"], item["created_at"], since)
        sources = [path + "/comments"]
        if kind == "pulls":
            sources.append(f"{base}/pulls/{number}/comments")
        for source in sources:
            async for comment in pages(api, source, since=iso(since)):
                record(state, thread, me, comment.get("user"), comment["created_at"], since, comment["id"])
        if kind == "pulls":
            async for review in pages(api, f"{base}/pulls/{number}/reviews"):
                # My approval answers a review request, even without a message.
                mine = (review.get("user") or {}).get("id") == me
                if (review.get("body") or mine) and review.get("state") != "PENDING":
                    record(state, thread, me, review.get("user"), review.get("submitted_at"), since, review["id"])
    except BaseException:
        api.forget(path)  # Read it again next time.
        raise


async def github(api, state, tasks):
    me = (await identity(api))["id"]
    seen = set()

    async def notification(row, since):
        subject, repo = row["subject"], row["repository"]
        name = repo["full_name"]
        match = GITHUB_API.search(subject.get("url") or "")
        if match:
            kind, number = match.groups()
            key = f"github/{repo['id']}/" + (f"commit/{number}" if kind == "commits" else number)
            # Someone can assign or mention me in an old conversation. Read
            # all of a new one then, to see who wrote last. Otherwise allow
            # a day, because a notification comes after its comment.
            whole = row["reason"] in ASKED and not state.known(key)
            await github_thread(api, state, me, key, name, kind, number,
                                0 if whole else max(state.start, since - DAY), force=True)
            seen.add((name, number))
        elif subject["type"] not in ("CheckSuite", "WorkflowRun", "Release"):
            # Invitations, security alerts and the like have nothing to
            # answer. Failed builds are read from the builds themselves.
            state.record(f"github/notification/{row['id']}", int(timestamp(row["updated_at"])), 0, False,
                         f"GitHub · {name} · {subject['title']}", f"https://github.com/{name}")

    async def notifications(since):
        rows = pages(api, "/notifications", 50, all="true", since=iso(since))
        await each(rows, lambda row: notification(row, since))

    async def still_open(task):
        uid, match = task
        name, page, number = match.groups()
        if (name, number) not in seen:
            kind = next(kind for kind, words in GITHUB_KINDS.items() if words[0] == page)
            await github_thread(api, state, me, uid, name, kind, number, state.start)

    await steps(lambda: catch_up(state, "github/notifications", state.start, notifications),
                # My own answer doesn't always send a notification.
                lambda: each(open_pages(tasks, GITHUB_PAGE), still_open))


async def github_repos(api, login, owners):
    allowed = {owner.casefold() for owner in owners or [login]}
    if not all(re.fullmatch(r"[a-z0-9-]+", owner) for owner in allowed):
        raise ValueError("Invalid GitHub owner")
    # The authenticated listing includes private repositories. Also ask
    # each other owner for public repositories outside our memberships.
    seen = set()
    for owner in [login.casefold(), *sorted(allowed - {login.casefold()})]:
        path = "/user/repos"
        if owner != login.casefold():
            kind, _ = await api.cached("/users/" + owner, lambda user: user["type"])
            path = f"/{'orgs' if kind == 'Organization' else 'users'}/{owner}/repos"
        async for repo in pages(api, path):
            if (repo["owner"]["login"].casefold() in allowed and repo["id"] not in seen
                    and not repo.get("disabled") and not repo.get("archived")):
                seen.add(repo["id"])
                yield repo


def run_fields(data):
    return [{key: run.get(key) for key in ("id", "name", "conclusion", "created_at", "updated_at")}
            for run in data["workflow_runs"]]


async def github_project_builds(api, state, repo, since):
    name = repo["full_name"]
    # GitHub lists runs by creation time, but failures happen at completion.
    # Keep looking back through the oldest unfinished run, even after a
    # restart or when newer runs have pushed it off the first page.
    key = f"github/unfinished/{repo['id']}"
    cutoff = min(since, int(state.cursor(key) or since))
    oldest = None
    page = 1
    while True:
        # An unchanged answer doesn't count against GitHub's hourly limit.
        runs, _ = await api.cached(f"/repos/{name}/actions/runs", run_fields, page=page, per_page=100)
        for run in runs:
            if run["conclusion"] is None:
                created = int(timestamp(run["created_at"]))
                oldest = created if oldest is None else min(oldest, created)
            elif (run["conclusion"] in ("failure", "timed_out", "startup_failure")
                  and timestamp(run["updated_at"]) >= since):
                failed_run(state, name, run["id"], run["name"])
        if len(runs) < 100 or timestamp(runs[-1]["created_at"]) < cutoff:
            break
        page += 1
    state.save(key, oldest or "")


async def github_builds(api, state, owners):
    await each(github_repos(api, (await identity(api))["login"], owners), lambda repo: catch_up(
        state, f"github/builds/{repo['id']}", state.live_start_ms // 1000,
        partial(github_project_builds, api, state, repo)))


# --- GitLab ----------------------------------------------------------------


def gitlab_name(item):
    return re.split("[#!]", item["references"]["full"])[0]


async def gitlab_item(api, state, host, me, kind, item, since, name=None, key=None):
    """Read one issue or merge request."""
    name = name or gitlab_name(item)
    number = item["iid"]
    marker = "#" if kind == "issues" else "!"
    key = key or f"gitlab/{host}/{item['project_id']}/{kind}/{number}"
    thread = (key, f"GitLab · {name} {marker}{number} · {item['title']}",
              f"https://{host}/{name}/-/{kind}/{number}")
    record(state, thread, me, item.get("author"), item["created_at"], since)
    # Notes include replies in discussions and on individual lines.
    async for note in pages(api, f"/projects/{item['project_id']}/{kind}/{number}/notes",
                            order_by="created_at", sort="desc"):
        if timestamp(note["created_at"]) < since:
            break
        if not note.get("system"):
            record(state, thread, me, note.get("author"), note["created_at"], since, note["id"])


async def gitlab_project(api, state, host, me, project, since):
    for kind in ("issues", "merge_requests"):
        if project.get(kind + "_enabled") is False or project.get(kind + "_access_level") == "disabled":
            continue
        await each(pages(api, f"/projects/{project['id']}/{kind}", scope="all", state="all", updated_after=iso(since)),
                   lambda item: gitlab_item(api, state, host, me, kind, dict(item, project_id=project["id"]), since,
                                            name=project["path_with_namespace"]))


async def gitlab_mine(api, state, host, me, since):
    """Conversations in projects where I'm not a member."""
    for kind, scopes in (("issues", ("created_by_me", "assigned_to_me")),
                         ("merge_requests", ("created_by_me", "assigned_to_me", "reviews_for_me"))):
        for scope in scopes:
            await each(pages(api, "/" + kind, scope=scope, state="all", updated_after=iso(since)),
                       lambda item: gitlab_item(api, state, host, me, kind, item, since))

    async def recent():
        async for todo in pages(api, "/todos", state="pending"):
            if timestamp(todo["created_at"]) < since:
                break
            yield todo

    async def mentioned(todo):
        kind = {"Issue": "issues", "WorkItem": "issues", "MergeRequest": "merge_requests"}.get(todo["target_type"])
        if not kind or todo["action_name"] in ("build_failed", "marked"):
            return
        item = todo["target"]
        key = f"gitlab/{host}/{item['project_id']}/{kind}/{item['iid']}"
        # As on GitHub, an old conversation is read whole the first time.
        await gitlab_item(api, state, host, me, kind, item, since if state.known(key) else 0,
                          name=todo["project"]["path_with_namespace"])

    await each(recent(), mentioned)


async def gitlab(api, state, host, tasks):
    me = (await identity(api))["id"]
    source = f"gitlab/{host}"
    async def still_open(task):
        uid, match = task
        name, kind, number = match.groups()
        path = f"/projects/{quote(name, safe='')}/{kind}/{number}"
        item, changed = await api.cached(path, lambda item: {key: item[key] for key in (
            "iid", "project_id", "title", "author", "created_at", "updated_at")})
        if changed:
            try:
                await gitlab_item(api, state, host, me, kind, item, state.start, name=name, key=uid)
            except BaseException:
                api.forget(path)
                raise

    page = re.compile(rf"https://{re.escape(host)}/(.+)/-/(issues|merge_requests)/(\d+)$")
    await steps(
        lambda: each(pages(api, "/projects", membership="true"), lambda project: catch_up(
            state, f"{source}/{project['id']}", state.start,
            partial(gitlab_project, api, state, host, me, project))),
        lambda: catch_up(state, f"{source}/mine", state.start, partial(gitlab_mine, api, state, host, me)),
        lambda: each(open_pages(tasks, page), still_open))


async def gitlab_builds(api, state, host):
    source = f"gitlab/{host}/builds"
    start = state.live_start_ms // 1000

    def failed(pipeline, name, since):
        if pipeline.get("status") == "failed" and timestamp(pipeline["updated_at"]) >= since:
            failed_pipeline(state, host, name, pipeline["id"], pipeline.get("ref"), pipeline.get("web_url") or "")

    async def project_builds(project, since):
        if project.get("builds_access_level") == "disabled" or project.get("jobs_enabled") is False:
            return
        async for pipeline in pages(api, f"/projects/{project['id']}/pipelines",
                                    status="failed", updated_after=iso(since)):
            failed(pipeline, project["path_with_namespace"], since)

    async def merge_request_builds(since):
        # A merge request can also build in the project it was sent to,
        # where I'm not a member.
        async def one(item):
            async for pipeline in pages(api, f"/projects/{item['project_id']}/merge_requests/{item['iid']}/pipelines"):
                failed(pipeline, gitlab_name(item), since)
        await each(pages(api, "/merge_requests", scope="created_by_me", state="opened"), one)

    await steps(
        lambda: each(pages(api, "/projects", membership="true"), lambda project: catch_up(
            state, f"{source}/{project['id']}", start, partial(project_builds, project))),
        lambda: catch_up(state, f"{source}/mine", start, merge_request_builds))
