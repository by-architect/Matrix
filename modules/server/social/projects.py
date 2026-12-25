"""Read conversations and failed builds, independently of Matrix news filters."""

import asyncio
from datetime import datetime, timezone
from functools import partial
import re
import time

import aiohttp


async def pages(api, path, **params):
    page = 1
    while True:
        rows = await api.get(path, page=page, per_page=100, **params)
        if not isinstance(rows, list):
            raise ValueError("Expected a page of results")
        for row in rows:
            yield row
        if len(rows) < 100:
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


async def check_project(state, service, project, conversations, builds):
    # A long issue history must not delay a failed pipeline or vice versa.
    async def read(source, fetch, start):
        key = f"{source}/{project['id']}"
        now = int(time.time())
        # Overlap for second-resolution timestamps and changes during pagination.
        since = max(start, int(state.cursor(key) or start) - 120)
        try:
            await fetch(project, since)
        except aiohttp.ClientResponseError as error:
            if fetch is builds and error.status in (403, 404) and not limited(error):
                return  # Builds disabled or the token cannot read them.
            raise
        state.save(key, now)

    results = await asyncio.gather(read(service, conversations, state.start),
                                   read(service + "/builds", builds, state.live_start_ms // 1000),
                                   return_exceptions=True)
    for result in results:
        if isinstance(result, Exception):
            raise result


def limited(error):
    headers = error.headers or {}
    return (error.status in (401, 429) or "Retry-After" in headers
            or headers.get("X-RateLimit-Remaining") == "0")


async def scan(state, service, repositories, conversations, builds, checks, checked):
    failure = None
    async for project in repositories:
        check = partial(check_project, state, service, project, conversations, builds)
        if checks is not None:
            name = project["full_name" if service == "github" else "path_with_namespace"]
            checks[name.casefold()] = check
            if name.casefold() in checked:
                continue
        try:
            await check()
        except aiohttp.ClientResponseError as error:
            if limited(error):
                raise
            failure = error
    if failure:
        raise failure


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
            kind = (await api.get("/users/" + owner))["type"]
            path = f"/{'orgs' if kind == 'Organization' else 'users'}/{owner}/repos"
        async for repo in pages(api, path):
            if (repo["owner"]["login"].casefold() in allowed and repo["id"] not in seen
                    and not repo.get("disabled")):
                seen.add(repo["id"])
                yield repo


async def github_threads(api, base, repo, since):
    # Forks often have issues disabled but still accept pull requests.
    if repo.get("has_issues") is False:
        async for item in pages(api, base + "/pulls", state="all", sort="updated", direction="desc"):
            if timestamp(item["updated_at"]) < since:
                break
            yield item, True
    else:
        # This endpoint includes both kinds, even after a close or merge.
        async for item in pages(api, base + "/issues", state="all", since=iso(since)):
            yield item, "pull_request" in item


async def github_project(api, state, me, repo, since):
    name = repo["full_name"]
    base = "/repos/" + name
    async for item, pull in github_threads(api, base, repo, since):
        number = item["number"]
        title = f"GitHub · {name} {'pull request' if pull else 'issue'} #{number} · {item['title']}"
        url = f"https://github.com/{name}/{'pull' if pull else 'issues'}/{number}"
        thread = (f"github/{repo['id']}/{number}", title, url)
        record(state, thread, me, item.get("user"), item["created_at"], since)
        if item.get("comments", pull):
            async for comment in pages(api, f"{base}/issues/{number}/comments", since=iso(since)):
                record(state, thread, me, comment.get("user"), comment["created_at"], since, comment["id"])
        if pull:
            path = f"{base}/pulls/{number}"
            async for comment in pages(api, path + "/comments", since=iso(since)):
                record(state, thread, me, comment.get("user"), comment["created_at"], since, comment["id"])
            async for review in pages(api, path + "/reviews"):
                if review.get("body") and review.get("state") != "PENDING":
                    record(state, thread, me, review.get("user"), review.get("submitted_at"), since, review["id"])


async def github_builds(api, state, repo, since):
    if repo.get("archived"):
        return
    name = repo["full_name"]
    # GitHub lists runs by creation time, but failures happen at completion.
    # Keep looking back through the oldest unfinished run, even after a
    # restart or when newer runs have pushed it off the first page.
    key = f"github/unfinished/{repo['id']}"
    cutoff = min(since, int(state.cursor(key) or since))
    oldest = None
    page = 1
    while True:
        data = await api.get(f"/repos/{name}/actions/runs", page=page, per_page=100)
        runs = data["workflow_runs"]
        for run in runs:
            if run.get("conclusion") is None:
                created = int(timestamp(run["created_at"]))
                oldest = created if oldest is None else min(oldest, created)
            elif (run["conclusion"] in ("failure", "timed_out", "startup_failure")
                  and timestamp(run["updated_at"]) >= since):
                failed_run(state, name, run["id"], run.get("name"))
        if len(runs) < 100 or timestamp(runs[-1]["created_at"]) < cutoff:
            break
        page += 1
    state.save(key, oldest or "")


async def github(api, state, owners, checks=None, checked=()):
    user = await api.get("/user")
    if not user.get("id"):
        raise ValueError("No GitHub identity")
    repos = github_repos(api, user["login"], owners)
    await scan(state, "github", repos, partial(github_project, api, state, user["id"]),
               partial(github_builds, api, state), checks, checked)


async def gitlab_project(api, state, host, me, project, since):
    for kind, marker in (("issues", "#"), ("merge_requests", "!")):
        if project.get(kind + "_enabled") is False or project.get(kind + "_access_level") == "disabled":
            continue
        path = f"/projects/{project['id']}/{kind}"
        async for item in pages(api, path, scope="all", state="all", updated_after=iso(since)):
            number = item["iid"]
            name = project["path_with_namespace"]
            title = f"GitLab · {name} {marker}{number} · {item['title']}"
            url = f"https://{host}/{name}/-/{kind}/{number}"
            thread = (f"gitlab/{host}/{project['id']}/{kind}/{number}", title, url)
            record(state, thread, me, item.get("author"), item["created_at"], since)
            # Notes include replies in discussions and on individual lines.
            async for note in pages(api, f"{path}/{number}/notes", order_by="created_at", sort="desc"):
                if timestamp(note["created_at"]) < since:
                    break
                if not note.get("system"):
                    record(state, thread, me, note.get("author"), note["created_at"], since, note["id"])


async def gitlab_builds(api, state, host, project, since):
    if project.get("builds_access_level") == "disabled" or project.get("jobs_enabled") is False:
        return
    path = f"/projects/{project['id']}/pipelines"
    async for pipeline in pages(api, path, status="failed", updated_after=iso(since)):
        if pipeline.get("status") == "failed" and timestamp(pipeline["updated_at"]) >= since:
            failed_pipeline(state, host, project["path_with_namespace"], pipeline["id"],
                            pipeline.get("ref"), pipeline.get("web_url") or "")


async def gitlab(api, state, host, checks=None, checked=()):
    me = (await api.get("/user"))["id"]
    if not me:
        raise ValueError("No GitLab identity")
    repos = pages(api, "/projects", membership="true")
    await scan(state, f"gitlab/{host}", repos, partial(gitlab_project, api, state, host, me),
               partial(gitlab_builds, api, state, host), checks, checked)
