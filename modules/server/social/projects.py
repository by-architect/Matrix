"""Read issue and review conversations, independently of Matrix news filters."""

from datetime import datetime, timezone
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


async def scan(state, service, repositories, fetch):
    failure = None
    async for project in repositories:
        # Overlap the previous poll for second-resolution timestamps and
        # changes during pagination. An inaccessible project keeps its cursor.
        key = f"{service}/{project['id']}"
        now = int(time.time())
        since = max(state.start, int(state.cursor(key) or state.start) - 120)
        try:
            await fetch(project, since)
        except aiohttp.ClientResponseError as error:
            headers = error.headers or {}
            if (error.status in (401, 429) or "Retry-After" in headers
                    or headers.get("X-RateLimit-Remaining") == "0"):
                raise
            failure = error
        else:
            state.save(key, now)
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


async def github(api, state, owners):
    user = await api.get("/user")
    if not user.get("id"):
        raise ValueError("No GitHub identity")
    repos = github_repos(api, user["login"], owners)
    await scan(state, "github", repos, lambda repo, since: github_project(api, state, user["id"], repo, since))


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


async def gitlab(api, state, host):
    me = (await api.get("/user"))["id"]
    if not me:
        raise ValueError("No GitLab identity")
    repos = pages(api, "/projects", membership="true")
    await scan(state, f"gitlab/{host}", repos,
               lambda project, since: gitlab_project(api, state, host, me, project, since))
