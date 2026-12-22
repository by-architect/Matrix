#!/usr/bin/env python3
"""GitHub for the agent: issues and the board they sit on, and the gh command
for everything else.

  github_issues  the issues of one of the user's repositories: the newest,
                 the unread ones (GitHub's notifications), the ones not on
                 the board yet, one whole with its comments; opening,
                 changing (column, progress, status, labels, title), closing,
                 reopening and commenting.
  github_cli     the gh command itself, every option, as the user: pull
                 requests, releases, runs, labels, `gh api` for the rest.

The repository is always named by the user -- owner/name, a link, or just its
name ("Nixup", "dejavu web"), looked for among the repositories of `owners`.
When the user names none, the tool says so and lists their repositories, and
the agent asks: it never picks one itself. (It once answered with an issue on
a repository that does not exist, made up, when it had none to go on.)

"Open an issue in Dejavu: the reader loses its place, put it under Bugs" is
one call. The issue is made, put on the board the repository is linked to
(its GitHub Project), in the column named, and its progress is set: Waiting
unless another is named. The board is found from the repository itself, so
nothing about it is written down here. Column and progress are matched
against the board's own options, loosely ("bugs", "3.1.1" for v3.1.1), and a
wrong one is answered with the list before anything is made. "Status" means
either: the progress option of that name, else the column. Once the issue
exists nothing raises: a board that refused it is said in the answer, so the
model does not open the same issue twice by trying again.

The column is the field the board's view is split by (Status, on a stock
board); progress is the single-select field `progressField`.

Writes go only to repositories of `owners` (empty: wherever the token can
write), so a misread request cannot post on a stranger's project; reads go to
any repository the token can see. gh refuses what would show the token
(auth), run other programs (extensions, aliases), touch secrets or keys, or
delete a repository.

REST for the issue itself (labels go by name there), GraphQL for the board,
which REST cannot reach.
"""

import asyncio
import calendar
import json
import os
import re
import shlex
import shutil
import time

import aiohttp

from agent_common import ChoiceRequired, ToolError, ago, assistant_request, choice, clip, need, number

API = "https://api.github.com"

# The repository, its labels, and every board linked to it: its
# single-select fields, and which of them its board view is split by.
REPOSITORY_QUERY = """
query($owner: String!, $name: String!) {
  repository(owner: $owner, name: $name) {
    id nameWithOwner hasIssuesEnabled
    owner { id login }
    labels(first: 100) { nodes { name } }
    projectsV2(first: 10) { nodes {
      id number title closed url
      fields(first: 50) { nodes {
        ... on ProjectV2SingleSelectField { id name options { id name color description } }
      } }
      views(first: 10) { nodes {
        layout
        verticalGroupByFields(first: 1) { nodes {
          ... on ProjectV2SingleSelectField { name }
        } }
      } }
    } }
  }
}
"""

# What a line about an issue shows: where it sits on each board.
ISSUE_FIELDS = """
number title state url createdAt updatedAt
author { login }
comments { totalCount }
labels(first: 8) { nodes { name } }
projectItems(first: 10) { nodes {
  id project { id }
  fieldValues(first: 30) { nodes {
    ... on ProjectV2ItemFieldSingleSelectValue {
      name field { ... on ProjectV2SingleSelectField { name } }
    }
  } }
} }
"""

SEARCH_QUERY = """
query($q: String!, $first: Int!, $after: String) {
  search(query: $q, type: ISSUE, first: $first, after: $after) {
    issueCount
    pageInfo { hasNextPage endCursor }
    nodes { ... on Issue { id %s } }
  }
}
""" % ISSUE_FIELDS

ISSUE_QUERY = """
query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) { issue(number: $number) { id %s } }
}
""" % ISSUE_FIELDS

FULL_ISSUE_QUERY = """
query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) { issue(number: $number) {
    id body stateReason closedAt
    assignees(first: 10) { nodes { login } }
    milestone { title }
    recent: comments(last: 12) { nodes { author { login } createdAt body } }
    %s
  } }
}
""" % ISSUE_FIELDS

# A board's cards, a page at a time: what "what is in Bugs" reads, since the
# issue search cannot ask by column.
BOARD_ITEMS_QUERY = """
query($board: ID!, $after: String) {
  node(id: $board) { ... on ProjectV2 { items(first: 100, after: $after) {
    pageInfo { hasNextPage endCursor }
    nodes {
      id
      content { ... on Issue {
        id number title state url createdAt updatedAt
        author { login }
        comments { totalCount }
        repository { nameWithOwner }
        labels(first: 8) { nodes { name } }
      } }
      fieldValues(first: 30) { nodes {
        ... on ProjectV2ItemFieldSingleSelectValue {
          name field { ... on ProjectV2SingleSelectField { name } }
        }
      } }
    }
  } } }
}
"""
BOARD_PAGES = 10

ADD_ITEM = """
mutation($project: ID!, $content: ID!) {
  addProjectV2ItemById(input: {projectId: $project, contentId: $content}) { item { id } }
}
"""

CREATE_BOARD = """
mutation($owner: ID!, $repo: ID!, $title: String!) {
  createProjectV2(input: {ownerId: $owner, repositoryId: $repo, title: $title}) {
    projectV2 { id number url fields(first: 20) { nodes { ... on ProjectV2SingleSelectField { id name } } } }
  }
}
"""

CREATE_FIELD = """
mutation($project: ID!, $name: String!, $options: [ProjectV2SingleSelectFieldOptionInput!]!) {
  createProjectV2Field(input: {projectId: $project, dataType: SINGLE_SELECT, name: $name,
                               singleSelectOptions: $options}) {
    projectV2Field { ... on ProjectV2SingleSelectField { id name } }
  }
}
"""

UPDATE_FIELD = """
mutation($field: ID!, $options: [ProjectV2SingleSelectFieldOptionInput!]!) {
  updateProjectV2Field(input: {fieldId: $field, singleSelectOptions: $options}) {
    projectV2Field { ... on ProjectV2SingleSelectField { name options { name } } }
  }
}
"""

CREATE_VIEW = """
mutation($project: ID!, $name: String!) {
  createProjectV2View(input: {projectId: $project, name: $name, layout: BOARD_LAYOUT}) { projectV2View { id } }
}
"""

DELETE_BOARD = """
mutation($project: ID!) { deleteProjectV2(input: {projectId: $project}) { projectV2 { id } } }
"""

COLORS = ["GRAY", "BLUE", "YELLOW", "GREEN", "ORANGE", "RED", "PINK", "PURPLE"]

SET_FIELD = """
mutation($project: ID!, $item: ID!, $field: ID!, $option: String!) {
  updateProjectV2ItemFieldValue(input: {
    projectId: $project, itemId: $item, fieldId: $field,
    value: {singleSelectOptionId: $option}
  }) { projectV2Item { id } }
}
"""

REPO_LINK = re.compile(r"github\.com[/:]+([\w.-]+)/([\w.-]+)", re.I)
ISSUE_NUMBER = re.compile(r"#?(\d+)")
ISSUE_LINK = re.compile(r"/issues/(\d+)")
OWNER_NAME = re.compile(r"^([\w.-]+)/([\w.-]+)$")

OPS = ["list", "latest", "unread", "off_board", "show", "create", "change", "close", "reopen",
       "comment", "board", "board_create", "columns", "board_delete", "mark_read"]

# gh commands that are never run: what would show or change the token, run
# other programs, or touch secrets and keys.
GH_REFUSED = {
    "auth": "it would show or change the token",
    "config": "gh's own settings stay as they are",
    "extension": "extensions run programs of their own", "extensions": "extensions run programs of their own",
    "ext": "extensions run programs of their own",
    "alias": "an alias can run any command",
    "secret": "secrets are not read or written from here",
    "ssh-key": "the account's keys are not changed from here",
    "gpg-key": "the account's keys are not changed from here",
    "codespace": "codespaces are machines, not something to run from here",
    "cs": "codespaces are machines, not something to run from here",
}
GH_READS = {"list", "view", "status", "diff", "checks", "search", "watch", "download"}


class GitHub:
    """GitHub's two APIs, with refusals phrased for the model."""

    def __init__(self, session, token):
        self.session = session
        self.headers = {
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "matrix-agent-tools",
        }

    async def send(self, method, url, body=None, params=None):
        try:
            async with self.session.request(
                method, url, json=body, params=params, headers=self.headers,
                timeout=aiohttp.ClientTimeout(total=30),
            ) as response:
                status, text = response.status, await response.text()
        except asyncio.TimeoutError:
            raise ToolError("GitHub did not answer within 30 seconds; try again")
        except aiohttp.ClientError as error:
            raise ToolError(f"cannot reach GitHub: {error}")
        try:
            data = json.loads(text) if text.strip() else {}
        except ValueError:
            data = {"message": text.strip()[:200]}
        if status == 401:
            raise ToolError("GitHub refused the token (github.token in the vault): "
                            "it is wrong or has expired")
        if status >= 400:
            data = data if isinstance(data, dict) else {"message": str(data)[:200]}
            details = "; ".join(str(e.get("message") or e.get("code") or e)
                                for e in data.get("errors") or [] if isinstance(e, dict))
            raise ToolError(f"GitHub answered {status}: {data.get('message')}"
                            + (f" ({details})" if details else ""))
        return data

    async def rest(self, method, path, body=None, params=None):
        return await self.send(method, API + path, body, params)

    async def graphql(self, query, **variables):
        data = await self.send("POST", API + "/graphql",
                               {"query": query, "variables": variables})
        if data.get("errors"):
            raise ToolError("GitHub: " + "; ".join(e.get("message", "?") for e in data["errors"]))
        return data.get("data") or {}


def loose(text):
    """An option name as a person says it: "v3.1.1" is 3.1.1, "Bugs" is bug."""
    text = re.sub(r"^v(?=\d)", "", str(text).strip().casefold())
    return re.sub(r"(?<=[a-z])s$", "", text)


def squash(text):
    return re.sub(r"[^a-z0-9]+", "", str(text).casefold())


def since(stamp):
    """GitHub's ISO time as '3d ago'."""
    if not stamp:
        return ""
    try:
        moment = calendar.timegm(time.strptime(stamp[:19], "%Y-%m-%dT%H:%M:%S"))
    except ValueError:
        return ""
    return ago(moment)


def names_in(text):
    return [part.strip() for part in str(text or "").split(",") if part.strip()]


def option_inputs(options, new_names):
    """A single-select field's whole option list for updateProjectV2Field:
    the options kept (by id, so the cards keep their place) and new ones."""
    kept = [{"id": o["id"], "name": o["name"], "color": o.get("color") or "GRAY",
             "description": o.get("description") or ""} for o in options]
    return kept + [{"name": name, "color": COLORS[(len(kept) + i) % len(COLORS)], "description": ""}
                   for i, name in enumerate(new_names)]


def register(registry, config, context):
    clients = {}
    repositories = {}   # "owner/name" -> (fetched at, what REPOSITORY_QUERY found)
    mine = {"at": 0.0, "repos": [], "login": None}
    owners = [owner for owner in config.get("owners") or [] if owner]
    progress_field = config.get("progressField") or "Progress"
    default_progress = config.get("progress")
    default_column = config.get("column")
    gh_binary = config.get("gh") or shutil.which("gh") or "gh"

    def github():
        # Made on first use: the HTTP session exists only once the server runs.
        if "client" not in clients:
            clients["client"] = GitHub(context.session, config["token"])
        return clients["client"]

    # ---------------------------------------------------------- repository

    async def login():
        if not mine["login"]:
            mine["login"] = (await github().rest("GET", "/user")).get("login")
        return mine["login"]

    async def my_repos():
        """The repositories of `owners` (or of the token's own account),
        most recently pushed first, kept ten minutes."""
        if mine["repos"] and time.monotonic() - mine["at"] < 600:
            return mine["repos"]
        me = await login()
        found = []
        for owner in owners or [me]:
            if owner.casefold() == (me or "").casefold():
                path, params = "/user/repos", {"affiliation": "owner", "sort": "pushed"}
            else:
                path, params = f"/orgs/{owner}/repos", {"type": "all", "sort": "pushed"}
            for page in range(1, 6):
                try:
                    batch = await github().rest("GET", path, params={**params, "per_page": "100", "page": str(page)})
                except ToolError:
                    if path.startswith("/orgs/"):
                        path = f"/users/{owner}/repos"
                        batch = await github().rest("GET", path, params={"sort": "pushed", "per_page": "100",
                                                                         "page": str(page)})
                    else:
                        raise
                found += [repo for repo in batch if isinstance(repo, dict)]
                if len(batch) < 100:
                    break
        found.sort(key=lambda repo: repo.get("pushed_at") or "", reverse=True)
        mine["repos"], mine["at"] = found, time.monotonic()
        return found

    async def repo_names(count=25):
        return ", ".join(repo["name"] for repo in (await my_repos())[:count])

    async def repo_of(arguments, required=True):
        text = str(arguments.get("repo") or "").strip()
        if not text:
            if not required:
                return None
            raise ChoiceRequired("No repository was named. Ask the user which repository they mean -- "
                            "do not choose one yourself. Their repositories, most recently worked on "
                            f"first: {await repo_names()}")
        link = REPO_LINK.search(text)
        if link:
            owner, name = link.group(1), link.group(2)
        elif "/" in text:
            owner, name = (part.strip() for part in text.split("/", 1))
        else:
            repos = await my_repos()
            for rule in (lambda r: r["name"].casefold() == text.casefold(),
                         lambda r: squash(r["name"]) == squash(text),
                         lambda r: squash(r["name"]).startswith(squash(text)),
                         lambda r: squash(text) in squash(r["name"])):
                found = [repo for repo in repos if rule(repo)]
                if len(found) == 1:
                    owner, name = found[0]["full_name"].split("/", 1)
                    break
                if len(found) > 1:
                    raise ChoiceRequired(f"several of the user's repositories match {text!r}: "
                                    + ", ".join(repo["full_name"] for repo in found[:10])
                                    + ". Ask the user which one.")
            else:
                raise ChoiceRequired(f"none of the user's repositories is called {text!r}. Ask the user. "
                                f"theirs are: {await repo_names()}")
        name = name.removesuffix(".git")
        if not owner or not name or "/" in name:
            raise ToolError(f"cannot read {text!r} as a repository; use owner/name")
        return owner, name

    def may_write(owner):
        if owners and owner.casefold() not in [o.casefold() for o in owners]:
            raise ToolError(f"issues are opened and changed only on repositories of "
                            f"{', '.join(owners)}, and {owner} is not one "
                            "(services.agentTools.github.owners)")

    def board_of(project):
        fields = {field["name"].casefold(): field for field in project["fields"]["nodes"]
                  if field and field.get("options") is not None}
        split = None
        for view in project["views"]["nodes"]:
            names = [node.get("name") for node in view["verticalGroupByFields"]["nodes"]
                     if node and node.get("name")]
            if view["layout"] == "BOARD_LAYOUT" and names:
                split = names[0]
                break
        column = fields.get((split or "Status").casefold())
        progress = fields.get(progress_field.casefold())
        return {"id": project["id"], "number": project["number"], "title": project["title"],
                "closed": project["closed"], "url": project["url"], "column": column,
                "progress": progress if progress is not column else None}

    async def repository(owner, name, fresh=False):
        key = f"{owner}/{name}".casefold()
        cached = repositories.get(key)
        if cached and not fresh and time.monotonic() - cached[0] < 300:
            return cached[1]
        found = (await github().graphql(REPOSITORY_QUERY, owner=owner, name=name)).get("repository")
        if not found:
            raise ToolError(f"there is no repository {owner}/{name} that this token can see")
        info = {
            "id": found["id"],
            "owner_id": found["owner"]["id"],
            "name": found["nameWithOwner"],
            "issues": found["hasIssuesEnabled"],
            "labels": [label["name"] for label in found["labels"]["nodes"]],
            "boards": [board_of(project) for project in found["projectsV2"]["nodes"] if project],
        }
        repositories[key] = (time.monotonic(), info)
        return info

    async def checked(owner, name, check):
        """`check(info)`, and once more with a fresh look when it fails: a
        column added on GitHub a minute ago is not in the cached copy."""
        info = await repository(owner, name)
        try:
            return info, check(info)
        except ChoiceRequired:
            raise
        except ToolError:
            info = await repository(owner, name, fresh=True)
            return info, check(info)

    def board_for(info, wanted=None, *, optional=False):
        """The board this repository's issues go on, or None."""
        boards = info["boards"]
        if wanted:
            text = str(wanted).strip().lstrip("#").casefold()
            for board in boards:
                if board["title"].casefold() == text or str(board["number"]) == text:
                    return board
            partial = [board for board in boards if text in board["title"].casefold()]
            if len(partial) == 1:
                return partial[0]
            raise ToolError(f"{info['name']} has no board called {wanted!r}; its boards: "
                            + (", ".join(board["title"] for board in boards) or "none"))
        candidates = [board for board in boards if not board["closed"]] or boards
        if assistant_request.get() and len(candidates) > 1:
            if optional:
                return None
            raise ChoiceRequired("Which GitHub board? " + ", ".join(
                f"{board['title']} (#{board['number']})" for board in candidates))
        return candidates[0] if candidates else None

    # --------------------------------------------------------------- board

    def pick(field, wanted, noun, plural, board):
        options = field["options"]
        text = str(wanted).strip().casefold()
        for found in ([o for o in options if o["name"].casefold() == text],
                      [o for o in options if loose(o["name"]) == loose(text)],
                      [o for o in options if text in o["name"].casefold()]):
            if len(found) == 1:
                return found[0]
        raise ToolError(f"the board {board['title']} has no {noun} {wanted!r}; its {plural}: "
                        + ", ".join(o["name"] for o in options))

    def column_value(board, column, named=True):
        """[(field, option)] for a column, checked before anything changes.
        A column from the settings that the board lacks is left out."""
        if not column:
            return []
        if not board["column"]:
            if named:
                raise ToolError(f"the board {board['title']} is not split into columns")
            return []
        try:
            return [(board["column"], pick(board["column"], column, "column", "columns", board))]
        except ToolError:
            if named:
                raise
            return []

    def progress_value(board, progress, named=True):
        if not progress:
            return []
        if not board["progress"]:
            if named:
                raise ToolError(f"the board {board['title']} has no {progress_field} field")
            return []
        try:
            return [(board["progress"], pick(board["progress"], progress, "progress",
                                             "progress values", board))]
        except ToolError:
            if named:
                raise
            return []

    def status_value(board, status):
        """"Status" as people say it: a progress value of that name, else a column."""
        if not status:
            return []
        for field in (board["progress"], board["column"]):
            if field:
                try:
                    return [(field, pick(field, status, "status", "statuses", board))]
                except ToolError:
                    continue
        said = [f"{field['name']}: " + ", ".join(o["name"] for o in field["options"])
                for field in (board["progress"], board["column"]) if field]
        raise ToolError(f"the board {board['title']} has no status {status!r}; " + "; ".join(said))

    def wanted_values(board, arguments):
        return (column_value(board, arguments.get("column"))
                + progress_value(board, arguments.get("progress"))
                + status_value(board, arguments.get("status")))

    def on_board(issue, board):
        """The issue's item on this board, and its values there by field name."""
        for item in (issue.get("projectItems") or {}).get("nodes") or []:
            if item and board and item["project"]["id"] == board["id"]:
                values = {}
                for value in item["fieldValues"]["nodes"]:
                    if value and value.get("name") and value.get("field"):
                        values[value["field"]["name"].casefold()] = value["name"]
                return item["id"], values
        return None, {}

    async def board_issues(board, repo_name):
        """Every issue of this repository on the board, shaped like a search
        hit (its item on the board in projectItems)."""
        issues, after = [], None
        for _ in range(BOARD_PAGES):
            found = await github().graphql(BOARD_ITEMS_QUERY, board=board["id"], after=after)
            items = ((found.get("node") or {}).get("items")) or {}
            for item in items.get("nodes") or []:
                issue = (item or {}).get("content") or {}
                if issue.get("number") is None or \
                        issue["repository"]["nameWithOwner"].casefold() != repo_name.casefold():
                    continue
                issue["projectItems"] = {"nodes": [{"id": item["id"], "project": {"id": board["id"]},
                                                    "fieldValues": item["fieldValues"]}]}
                issues.append(issue)
            page = items.get("pageInfo") or {}
            if not page.get("hasNextPage"):
                break
            after = page.get("endCursor")
        issues.sort(key=lambda issue: -issue["number"])
        return issues

    async def search_issues(query, pages=1):
        issues, after, total = [], None, 0
        for _ in range(pages):
            found = (await github().graphql(SEARCH_QUERY, q=query, first=100, after=after))["search"]
            total = found.get("issueCount", 0)
            issues += [node for node in found["nodes"] if node]
            if not found["pageInfo"]["hasNextPage"]:
                break
            after = found["pageInfo"]["endCursor"]
        return issues, total

    async def place(board, content_id, values, item_id=None):
        """Put an issue on the board (once) and set its column and progress."""
        if item_id is None:
            added = await github().graphql(ADD_ITEM, project=board["id"], content=content_id)
            item_id = added["addProjectV2ItemById"]["item"]["id"]
        for field, option in values:
            await github().graphql(SET_FIELD, project=board["id"], item=item_id,
                                   field=field["id"], option=option["id"])
        shown = ", ".join(f"{field['name']} {option['name']}" for field, option in values)
        return f"on the board {board['title']}" + (f" ({shown})" if shown else "")

    # -------------------------------------------------------------- issues

    def issue_line(issue, board, me=None):
        item, values = on_board(issue, board)
        where = []
        if board and item:
            for field in (board["column"], board["progress"]):
                if field:
                    where.append(values.get(field["name"].casefold()) or f"no {field['name']}")
        elif board:
            where.append("not on the board")
        labels = [label["name"] for label in (issue.get("labels") or {}).get("nodes") or []]
        text = f"#{issue['number']} {issue['title']}"
        if where:
            text += f"  [{' · '.join(where)}]"
        if labels:
            text += f"  ({', '.join(labels)})"
        if issue.get("state") == "CLOSED":
            text += "  closed"
        bits = []
        if issue.get("createdAt"):
            bits.append(f"opened {since(issue['createdAt'])}")
        author = (issue.get("author") or {}).get("login")
        if author and author != me:
            bits.append(f"by {author}")
        comments = (issue.get("comments") or {}).get("totalCount")
        if comments:
            bits.append(f"{comments} comment{'s' if comments != 1 else ''}")
        return text + (f"  — {', '.join(bits)}" if bits else "")

    def labels_of(info, wanted):
        """The labels named that the repository has, and those it has not."""
        if not wanted:
            return [], []
        names = wanted if isinstance(wanted, list) else str(wanted).split(",")
        known = {label.casefold(): label for label in info["labels"]}
        labels, unknown = [], []
        for name in (str(n).strip() for n in names):
            if name:
                (labels if name.casefold() in known else unknown).append(known.get(name.casefold(), name))
        return labels, unknown

    async def find_issue(owner, name, info, reference):
        """The one issue `reference` means: a number, a link, or title words."""
        text = str(reference).strip()
        number_found = ISSUE_NUMBER.fullmatch(text) or ISSUE_LINK.search(text)
        if number_found:
            found = await github().graphql(ISSUE_QUERY, owner=owner, name=name,
                                           number=int(number_found.group(1)))
            issue = (found.get("repository") or {}).get("issue")
            if not issue:
                raise ToolError(f"{info['name']} has no issue #{number_found.group(1)}")
            return issue
        matches, _ = await search_issues(f"repo:{owner}/{name} is:issue in:title {text}")
        exact = [issue for issue in matches if issue["title"].casefold() == text.casefold()]
        if len(exact) == 1 or len(matches) == 1:
            return (exact or matches)[0]
        if not matches:
            raise ToolError(f"no issue on {info['name']} is titled like {text!r}")
        board = board_for(info, optional=True)
        raise ChoiceRequired("Several issues match. Ask for one issue number.\n"
                        + "\n".join(issue_line(issue, board) for issue in matches[:10]))

    # ---------------------------------------------------------------- tool
    progress_hint = f" (default {default_progress})" if default_progress else ""

    @registry.tool(
        "github_issues",
        "Issues of the user's GitHub repositories, and the board (GitHub Project, e.g. a "
        "roadmap) they sit on. repo is the repository the user named (a name like Nixup is "
        "enough); when they named none, ask them which -- never pick one yourself. "
        "op=latest: the newest issues. op=list: issues (state open/closed/all, text words, "
        "label, column, progress, sort created/updated/comments). op=unread: unread GitHub "
        "notifications about issues and pull requests (repo optional). op=off_board: open "
        "issues that are not on the board (roadmap) yet. op=show: one issue whole, with its "
        "comments. op=create: open an issue (title; body, labels optional), put on the "
        "repository's board in column (e.g. Bugs, Features or a version) with progress"
        f"{progress_hint}. op=change: issue (#number or title words), then column, progress, "
        "status (a progress value or a column), title, body or labels. op=close / op=reopen: "
        "issue (reason completed or not_planned). op=comment: issue and body. op=board: the "
        "board's columns, progress values and the labels. A board's columns are the options "
        "of its Status field, and progress is a second field next to it -- never make them "
        "as new fields yourself. op=board_create: a new board (roadmap) linked to the repo "
        "(title optional; columns and progress_values comma-separated, defaults Todo, In "
        "Progress, Done and Waiting, Working on, Done). op=columns: change the columns of the "
        "repo's board (add, remove, rename 'Old -> New', comma-separated; field=progress for "
        "the progress values). op=board_delete: delete a board (board= its title or number), "
        "only when the user asks. op=mark_read: mark the unread notifications read (thread "
        "ids from op=unread, or all of the repo). Change GitHub only when the user asked; "
        "say what the tool answered, with its link -- if it answered an error, say so.",
        {
            "op": {"type": "string", "enum": OPS},
            "repo": {"type": "string", "description": "The repository the user named: name, owner/name or link"},
            "issue": {"type": "string", "description": "For show/change/close/reopen/comment: #number or title words"},
            "title": {"type": "string"},
            "body": {"type": "string", "description": "The issue's text, or the comment"},
            "labels": {"type": "string", "description": "Comma-separated; for change, the whole new set; for list, one label"},
            "column": {"type": "string", "description": "Board column, e.g. Bugs"},
            "progress": {"type": "string", "description": "e.g. Waiting, Working on, Done"},
            "status": {"type": "string", "description": "A progress value or a column, as the user says it"},
            "board": {"type": "string", "description": "Only when the repository has several boards"},
            "state": {"type": "string", "enum": ["open", "closed", "all"]},
            "text": {"type": "string", "description": "For list: words to search for"},
            "sort": {"type": "string", "enum": ["created", "updated", "comments"]},
            "reason": {"type": "string", "enum": ["completed", "not_planned"]},
            "threads": {"type": "string", "description": "For mark_read: thread ids from op=unread, comma-separated"},
            "columns": {"type": "string", "description": "For board_create: the columns, comma-separated"},
            "progress_values": {"type": "string", "description": "For board_create: the progress values, comma-separated"},
            "field": {"type": "string", "enum": ["column", "progress"], "description": "For columns (default column)"},
            "add": {"type": "string", "description": "For columns: names to add, comma-separated"},
            "remove": {"type": "string", "description": "For columns: names to remove, comma-separated"},
            "rename": {"type": "string", "description": "For columns: 'Old -> New', comma-separated"},
            "limit": {"type": "integer", "description": "How many issues (default 20)"},
        }, ["op"], timeout=90, read_only=False)
    async def github_issues(arguments):
        op = choice(arguments, "op", OPS, "list")
        limit = number(arguments, "limit", 20, 1, 100)

        if op in ("unread", "mark_read"):
            target = await repo_of(arguments, required=False)
            path = f"/repos/{target[0]}/{target[1]}/notifications" if target else "/notifications"
            if op == "mark_read":
                threads = [t.strip() for t in str(arguments.get("threads") or "").split(",") if t.strip()]
                if threads:
                    for thread in threads:
                        await github().rest("PATCH", f"/notifications/threads/{thread}")
                    return f"Marked {len(threads)} notification{'s' if len(threads) != 1 else ''} read."
                await github().rest("PUT", path, {"read": True})
                return "Marked every notification" + (f" of {target[0]}/{target[1]}" if target else "") + " read."
            found = await github().rest("GET", path, params={"all": "false", "per_page": "50"})
            rows = []
            for thread in found if isinstance(found, list) else []:
                subject = thread.get("subject") or {}
                number_match = re.search(r"/(\d+)$", subject.get("url") or "")
                where = (thread.get("repository") or {}).get("full_name", "")
                rows.append(f"{where}{'#' + number_match.group(1) if number_match else ''} {subject.get('title')}"
                            f"  ({subject.get('type', '').lower()}, {thread.get('reason')}, "
                            f"{since(thread.get('updated_at'))})  thread={thread.get('id')}")
            head = f"{len(rows)} unread notification{'s' if len(rows) != 1 else ''}"
            return head + (f" on {target[0]}/{target[1]}" if target else "") + ":\n" + (
                "\n".join(rows[:limit]) or "none")

        owner, name = await repo_of(arguments)
        me = await login()

        if op == "board":
            info = await repository(owner, name, fresh=True)
            lines = [] if info["boards"] else [f"{info['name']} is linked to no board."]
            for board in info["boards"]:
                lines.append(f"{board['title']} (#{board['number']}"
                             f"{', closed' if board['closed'] else ''}): {board['url']}")
                for field in (board["column"], board["progress"]):
                    if field:
                        noun = "columns" if field is board["column"] else "progress"
                        lines.append(f"  {noun} ({field['name']}): "
                                     + ", ".join(o["name"] for o in field["options"]))
            lines.append("labels: " + (", ".join(info["labels"]) or "none"))
            if default_progress:
                lines.append(f"A new issue starts as {default_progress}.")
            return "\n".join(lines)

        if op == "show":
            reference = need(arguments, "issue", "a #number, or words of its title")
            info = await repository(owner, name)
            issue = await find_issue(owner, name, info, reference)
            full = (await github().graphql(FULL_ISSUE_QUERY, owner=owner, name=name,
                                           number=issue["number"]))["repository"]["issue"]
            board = board_for(info, arguments.get("board"), optional=True)
            lines = [issue_line(full, board, me), full["url"]]
            if full.get("assignees", {}).get("nodes"):
                lines.append("assigned to " + ", ".join(a["login"] for a in full["assignees"]["nodes"]))
            if full.get("milestone"):
                lines.append(f"milestone {full['milestone']['title']}")
            lines += ["", clip(full.get("body") or "(no description)", 5000)]
            comments = (full.get("recent") or {}).get("nodes") or []
            if comments:
                total = (full.get("comments") or {}).get("totalCount", len(comments))
                lines.append(f"\n{total} comments, the last {len(comments)}:")
                for comment in comments:
                    lines.append(f"- {(comment.get('author') or {}).get('login', '?')}, "
                                 f"{since(comment.get('createdAt'))}: {clip(comment.get('body') or '', 1200)}")
            return clip("\n".join(lines), 14000)

        if op in ("list", "latest", "off_board"):
            state = choice(arguments, "state", ["open", "closed", "all"],
                           "all" if op == "latest" else "open")
            sort = choice(arguments, "sort", ["created", "updated", "comments"], "created")

            def filters(info):
                filtered = any(arguments.get(k) for k in ("column", "progress", "status"))
                board = board_for(info, arguments.get("board"), optional=not filtered and op != "off_board")
                wanted = []
                if filtered:
                    if not board:
                        raise ToolError(f"{info['name']} is linked to no board")
                    wanted = wanted_values(board, arguments)
                return board, wanted

            info, (board, wanted) = await checked(owner, name, filters)
            words = str(arguments.get("text") or "").strip()
            label = str(arguments.get("labels") or "").split(",")[0].strip()
            if wanted:
                # By column or progress: the board's own cards, all of them.
                issues = await board_issues(board, info["name"])
                if state != "all":
                    issues = [issue for issue in issues if issue["state"] == state.upper()]
                if words:
                    issues = [issue for issue in issues
                              if all(w in issue["title"].casefold() for w in words.casefold().split())]
                if label:
                    issues = [issue for issue in issues if label.casefold() in
                              (l["name"].casefold() for l in issue["labels"]["nodes"])]
                for field, option in wanted:
                    issues = [issue for issue in issues
                              if on_board(issue, board)[1].get(field["name"].casefold()) == option["name"]]
                total = len(issues)
            else:
                query = f"repo:{owner}/{name} is:issue" + ("" if state == "all" else f" is:{state}")
                if label:
                    query += f' label:"{label}"'
                query += f" {words} sort:{sort}-desc"
                issues, total = await search_issues(query, pages=3 if op == "off_board" else 1)
                if op == "off_board":
                    if not board:
                        raise ToolError(f"{info['name']} is linked to no board")
                    issues = [issue for issue in issues if on_board(issue, board)[0] is None]
                    total = len(issues)
            noun = "issue" if total == 1 else "issues"
            head = f"{total} {'' if state == 'all' else state + ' '}{noun} on {info['name']}"
            if op == "off_board":
                head += f" not on the board {board['title']}"
            if wanted:
                head += " in " + " · ".join(option["name"] for _, option in wanted)
            head += f", {'newest' if sort == 'created' else 'latest changed' if sort == 'updated' else 'most discussed'} first"
            rows = [issue_line(issue, board, me) for issue in issues[:limit]]
            more = (f"\n… and {total - len(rows)} more; narrow it with text, label, column or progress, "
                    "or ask for a higher limit" if total > len(rows) else "")
            return head + ":\n" + ("\n".join(rows) or "No issues.") + more

        # Everything below writes.
        may_write(owner)

        if op == "board_create":
            info = await repository(owner, name, fresh=True)
            title = str(arguments.get("title") or f"{name} Roadmap").strip()
            columns = names_in(arguments.get("columns")) or ["Todo", "In Progress", "Done"]
            progress = names_in(arguments.get("progress_values")) or ["Waiting", "Working on", "Done"]
            made = (await github().graphql(CREATE_BOARD, owner=info["owner_id"], repo=info["id"],
                                           title=title))["createProjectV2"]["projectV2"]
            lines = [f"Made the board {title} (#{made['number']}), linked to {info['name']}: {made['url']}"]
            # From here on the board exists: trouble is told, not raised.
            status = next((f for f in made["fields"]["nodes"] if f and f.get("name") == "Status"), None)
            try:
                if status:
                    await github().graphql(UPDATE_FIELD, field=status["id"], options=option_inputs([], columns))
                    lines.append("Columns (Status): " + ", ".join(columns))
                await github().graphql(CREATE_FIELD, project=made["id"], name=progress_field,
                                       options=option_inputs([], progress))
                lines.append(f"{progress_field}: " + ", ".join(progress))
                await github().graphql(CREATE_VIEW, project=made["id"], name="Board")
                lines.append("Its view Board shows the columns side by side.")
            except ToolError as error:
                lines.append(f"Setting it up stopped: {error}")
            repositories.pop(f"{owner}/{name}".casefold(), None)
            return "\n".join(lines)

        if op in ("columns", "board_delete"):
            info = await repository(owner, name, fresh=True)
            board = board_for(info, arguments.get("board"))
            if not board:
                raise ToolError(f"{info['name']} is linked to no board; op=board_create makes one")
            repositories.pop(f"{owner}/{name}".casefold(), None)
            if op == "board_delete":
                if not arguments.get("board"):
                    raise ToolError("name the board to delete (board= its title or number), as the user said it")
                await github().graphql(DELETE_BOARD, project=board["id"])
                return f"Deleted the board {board['title']} (#{board['number']})."
            which = choice(arguments, "field", ["column", "progress"], "column")
            field = board["column"] if which == "column" else board["progress"]
            adding = names_in(arguments.get("add"))
            if field is None:
                if which == "column" or not adding:
                    raise ToolError(f"the board {board['title']} has no {progress_field if which == 'progress' else 'column'} field")
                await github().graphql(CREATE_FIELD, project=board["id"], name=progress_field,
                                       options=option_inputs([], adding))
                return f"Gave the board {board['title']} a {progress_field} field: {', '.join(adding)}."
            options = [dict(option) for option in field["options"]]
            for pair in names_in(arguments.get("rename")):
                old, _, new = pair.replace("->", "→").partition("→")
                found = pick(field, old.strip(), which, which + "s", board)
                for option in options:
                    if option["id"] == found["id"]:
                        option["name"] = new.strip()
            for gone in names_in(arguments.get("remove")):
                found = pick(field, gone, which, which + "s", board)
                options = [option for option in options if option["id"] != found["id"]]
            have = {option["name"].casefold() for option in options}
            new_names = [n for n in adding if n.casefold() not in have]
            if not (arguments.get("rename") or arguments.get("remove") or new_names):
                raise ToolError("say what to change: add, remove or rename")
            await github().graphql(UPDATE_FIELD, field=field["id"], options=option_inputs(options, new_names))
            names = [option["name"] for option in options] + new_names
            return f"The board {board['title']} now has {field['name']}: {', '.join(names)}. {board['url']}"

        if op == "create":
            title = need(arguments, "title")
            named_progress = arguments.get("progress")

            def target(info):
                if not info["issues"]:
                    raise ToolError(f"{info['name']} has issues switched off")
                board = board_for(info, arguments.get("board"))
                if not board:
                    if arguments.get("column") or named_progress or arguments.get("status"):
                        raise ToolError(f"{info['name']} is linked to no board, so there is no "
                                        "column or progress to set; leave them out")
                    return None, []
                # Checked now, before the issue exists: a wrong column must
                # not leave an issue behind that a retry would open again.
                values = (column_value(board, arguments.get("column") or default_column,
                                       named=bool(arguments.get("column")))
                          + progress_value(board, named_progress or (None if arguments.get("status") else default_progress),
                                           named=bool(named_progress))
                          + status_value(board, arguments.get("status")))
                return board, values

            info, (board, values) = await checked(owner, name, target)
            labels, unknown = labels_of(info, arguments.get("labels"))
            body = {"title": title}
            if arguments.get("body"):
                body["body"] = str(arguments["body"])
            if labels:
                body["labels"] = labels
            issue = await github().rest("POST", f"/repos/{owner}/{name}/issues", body)

            # The issue exists now: from here on, trouble is told, not raised.
            lines = [f"Opened #{issue['number']} {issue['title']} on {info['name']}: "
                     f"{issue['html_url']}"]
            if board:
                try:
                    lines.append("It is " + await place(board, issue["node_id"], values) + ".")
                except ToolError as error:
                    lines.append(f"It could not be put on the board {board['title']}: {error}")
            else:
                lines.append("The repository is linked to no board, so it is on none.")
            if unknown:
                lines.append(f"It has no label {', '.join(unknown)} (labels: "
                             f"{', '.join(info['labels']) or 'none'}).")
            return "\n".join(lines)

        reference = need(arguments, "issue", "a #number, or words of its title")
        moves = arguments.get("column") or arguments.get("progress") or arguments.get("status")

        def target(info):
            board = board_for(info, arguments.get("board"), optional=not moves)
            if not moves:
                return board, []
            if not board:
                raise ToolError(f"{info['name']} is linked to no board")
            return board, wanted_values(board, arguments)

        info, (board, values) = await checked(owner, name, target)
        issue = await find_issue(owner, name, info, reference)
        path = f"/repos/{owner}/{name}/issues/{issue['number']}"
        said = f"#{issue['number']} {issue['title']}"
        lines = []

        if op == "change":
            patch = {}
            if arguments.get("title"):
                patch["title"] = str(arguments["title"])
            if arguments.get("body") is not None:
                patch["body"] = str(arguments["body"])
            unknown = []
            if arguments.get("labels") is not None:
                patch["labels"], unknown = labels_of(info, arguments["labels"])
            if not patch and not values:
                raise ToolError("say what to change: column, progress, status, title, body or labels")
            if patch:
                await github().rest("PATCH", path, patch)
                lines.append(f"Changed the {', '.join(patch)} of {said}.")
                said = f"#{issue['number']} {patch.get('title', issue['title'])}"
            if unknown:
                lines.append(f"It has no label {', '.join(unknown)} (labels: "
                             f"{', '.join(info['labels']) or 'none'}).")
        elif op in ("close", "reopen"):
            if op == "close":
                reason = choice(arguments, "reason", ["completed", "not_planned"], "completed")
                await github().rest("PATCH", path, {"state": "closed", "state_reason": reason})
                lines.append(f"Closed {said}" + (" as not planned." if reason == "not_planned" else "."))
            else:
                await github().rest("PATCH", path, {"state": "open", "state_reason": "reopened"})
                lines.append(f"Reopened {said}.")
        else:  # comment
            text = need(arguments, "body", "the comment's text")
            posted = await github().rest("POST", path + "/comments", {"body": str(text)})
            lines.append(f"Commented on {said}: {posted.get('html_url')}")

        if values:
            item, _ = on_board(issue, board)
            try:
                lines.append(f"{said} is now " + await place(board, issue["id"], values, item) + ".")
            except ToolError as error:
                if not lines:
                    raise
                lines.append(f"It could not be moved on the board {board['title']}: {error}")
        lines.append(issue.get("url") or "")
        return "\n".join(line for line in lines if line)

    # ----------------------------------------------------------------- gh
    work = os.path.join(context.state_dir, "gh-work")

    def checked_args(args):
        """The arguments, or the reason gh is not run with them."""
        if not args:
            raise ToolError("args is required: what comes after gh, e.g. [\"pr\", \"list\", \"-R\", \"owner/name\"]")
        command = args[0].lower()
        if command in GH_REFUSED:
            raise ToolError(f"gh {command} is not run from here: {GH_REFUSED[command]}")
        if command == "repo" and len(args) > 1 and args[1].lower() == "delete":
            raise ToolError("a repository is not deleted from here; the user can do it on GitHub")
        method = "GET"
        fields = False
        for index, arg in enumerate(args):
            if arg in ("-X", "--method") and index + 1 < len(args):
                method = args[index + 1].upper()
            elif arg.startswith("--method="):
                method = arg.split("=", 1)[1].upper()
            elif arg in ("-f", "-F", "--field", "--raw-field", "--input") or arg.startswith(("--field=", "--raw-field=")):
                fields = True
        if command == "api":
            path = next((a for a in args[1:] if not a.startswith("-") and ("/" in a or a == "graphql")), "")
            if method == "DELETE" and re.fullmatch(r"/?repos/[^/]+/[^/]+/?", path):
                raise ToolError("a repository is not deleted from here; the user can do it on GitHub")
            writes = method != "GET" or (fields and "-X" not in args and "--method" not in args
                                         and not any(a.startswith("--method=") for a in args))
            if path == "graphql" and any("mutation" in a for a in args):
                writes = True
            repos = re.findall(r"^/?repos/([^/]+)/", path)
        else:
            writes = command != "search" and (len(args) < 2 or args[1].lower() not in GH_READS)
            repos = []
            for index, arg in enumerate(args):
                if arg in ("-R", "--repo") and index + 1 < len(args):
                    repos.append(args[index + 1])
                elif arg.startswith("--repo="):
                    repos.append(arg.split("=", 1)[1])
                elif OWNER_NAME.match(arg) and command in ("repo", "issue", "pr", "release", "label",
                                                           "workflow", "run", "variable", "ruleset", "project"):
                    repos.append(arg)
            # Only what names an owner: a bare name is gh's to refuse.
            repos = [REPO_LINK.search(r).group(1) if REPO_LINK.search(r) else r.split("/", 1)[0]
                     for r in repos if "/" in r]
        if writes:
            for owner in repos:
                may_write(owner)
        return writes

    @registry.tool(
        "github_cli",
        "The GitHub command line (gh), with every option, as the user: pull requests, releases, "
        "workflow runs, labels, milestones, repository settings, search, and `gh api` for any "
        "other REST or GraphQL call. args = what comes after gh, as a list, e.g. [\"pr\", "
        "\"list\", \"-R\", \"example/project\", \"--state\", \"all\"]. Always pass -R "
        "owner/name (there is no current folder). For issues prefer github_issues. Change only "
        "the user's own repositories, and only when asked. Not run: auth, config, extensions, "
        "aliases, secrets, keys, codespaces, deleting a repository.",
        {
            "args": {"type": "array", "items": {"type": "string"},
                     "description": "The arguments after gh, one per item"},
            "command": {"type": "string", "description": "Instead of args: the same as one line"},
        }, [], timeout=110, read_only=False, destructive=True)
    async def github_cli(arguments):
        args = arguments.get("args")
        if isinstance(args, str):
            args = shlex.split(args)
        if not args and arguments.get("command"):
            args = shlex.split(str(arguments["command"]))
        args = [str(arg) for arg in (args or [])]
        if args and args[0] == "gh":
            args = args[1:]
        checked_args(args)
        os.makedirs(work, exist_ok=True)
        environment = {
            "PATH": os.environ.get("PATH", ""), "HOME": context.state_dir,
            "GH_CONFIG_DIR": os.path.join(context.state_dir, "gh"), "GH_TOKEN": config["token"],
            "GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1", "GH_SPINNER_DISABLED": "1",
            "NO_COLOR": "1", "GH_PAGER": "cat", "PAGER": "cat", "TERM": "dumb", "LANG": "C.UTF-8",
        }
        # A proxy or a certificate bundle the server is given, gh needs too.
        for name in ("HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "NO_PROXY", "no_proxy",
                     "SSL_CERT_FILE", "NIX_SSL_CERT_FILE"):
            if os.environ.get(name):
                environment[name] = os.environ[name]
        try:
            process = await asyncio.create_subprocess_exec(
                gh_binary, *args, cwd=work, env=environment, stdin=asyncio.subprocess.DEVNULL,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)
        except FileNotFoundError:
            raise ToolError("gh is not installed on the tool server")
        try:
            out, _ = await asyncio.wait_for(process.communicate(), 100)
        except asyncio.TimeoutError:
            process.kill()
            await process.wait()
            raise ToolError(f"gh {' '.join(args[:3])} did not finish within 100 seconds")
        text = out.decode(errors="replace").strip()
        # The token is never shown back, whatever a command printed.
        text = text.replace(config["token"], "<token>")
        if process.returncode != 0:
            # Said as a failure, so the agent cannot take it for a success.
            raise ToolError(f"gh failed (exit {process.returncode}); nothing it was asked to change "
                            f"can be taken as done:\n{clip(text, 4000) or '(no output)'}")
        if args[:2] == ["api", "graphql"] and '"errors"' in text:
            raise ToolError("GitHub answered with errors; nothing it was asked to change can be taken "
                            f"as done:\n{clip(text, 4000)}")
        return f"$ gh {shlex.join(args)}\n" + (clip(text, 9000) or "(no output)")

