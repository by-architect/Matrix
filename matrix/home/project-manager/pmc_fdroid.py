"""Publish one pinned Android build through a GitLab fdroiddata merge request."""

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
from urllib.parse import quote, urlencode

import requests
import yaml


UPSTREAM = 36528  # gitlab.com/fdroid/fdroiddata
PROJECT = "fdroid/fdroiddata"


class SubmissionError(Exception):
    pass


def api(path, payload=None, *, method="POST"):
    args = ["glab", "api", "--hostname", "gitlab.com", path]
    if payload is not None:
        args += ["--method", method, "--input", "-"]
    reply = subprocess.run(args, input=json.dumps(payload) if payload is not None else "",
                           text=True, stdout=subprocess.PIPE, timeout=120)
    if reply.returncode:
        raise SubmissionError(f"GitLab request failed for {path.split('?')[0]}. Check glab access.")
    return json.loads(reply.stdout)


def raw(project, ref, path):
    # Public raw URLs work in project shells that block encoded slashes in
    # repository/files API paths. A network failure is never a missing file.
    url = f"https://gitlab.com/{quote(project)}/-/raw/{quote(ref, safe='')}/{quote(path)}"
    result = requests.get(url, allow_redirects=False, timeout=(10, 45))
    if result.status_code == 404:
        return None
    if result.status_code != 200 or result.headers.get("Content-Type", "").startswith("text/html"):
        raise SubmissionError(f"Cannot read {path} at {project} ({result.status_code}).")
    return result.content.decode("utf-8")


class RecipeLoader(yaml.SafeLoader):
    """F-Droid uses YAML 1.2, where the Gradle flavor 'yes' is a string."""


class RecipeDumper(yaml.SafeDumper):
    def increase_indent(self, flow=False, indentless=False):
        return super().increase_indent(flow, False)


for codec in (RecipeLoader, RecipeDumper):
    codec.yaml_implicit_resolvers = {
        key: [(kind, regex) for kind, regex in rules if kind != "tag:yaml.org,2002:bool"]
        for key, rules in codec.yaml_implicit_resolvers.items()
    }
    codec.add_implicit_resolver("tag:yaml.org,2002:bool", re.compile(r"^(?:true|false)$", re.I), list("tTfF"))


def read_recipe(text):
    data = yaml.load(text, Loader=RecipeLoader)
    if not isinstance(data, dict) or not data.get("Repo") or not data.get("Builds"):
        raise SubmissionError("An F-Droid recipe with Repo and Builds is required.")
    if not isinstance(data["Builds"], list) or not all(
        isinstance(entry, dict) and "versionName" in entry and "versionCode" in entry for entry in data["Builds"]
    ):
        raise SubmissionError("Invalid F-Droid Builds list.")
    return data


def last_build(recipe):
    return max(recipe["Builds"], key=lambda entry: int(entry["versionCode"]))


def build_lines(text):
    """Locate the builds in the source, leaving comments and spacing outside them alone."""
    tree = yaml.compose(text, Loader=RecipeLoader)
    builds = next(value for key, value in tree.value if key.value == "Builds")
    if builds.flow_style or not builds.value:
        raise SubmissionError("Supply a standard F-Droid Builds block.")
    lines = text.splitlines(keepends=True)
    stop = builds.end_mark.line
    while stop and (not lines[stop - 1].strip() or lines[stop - 1].lstrip().startswith("#")):
        stop -= 1
    return lines, builds, stop


def build_template(recipe):
    """An older release may have one recipe per ABI, with x86 listed last."""
    latest = last_build(recipe)
    for entry in recipe["Builds"]:
        if entry["versionName"] != latest["versionName"]:
            continue
        if "arm64-v8a" in entry.get("output", "") or "android-arm64" in str(entry.get("build", "")):
            return entry
    return latest


def binary_policy(recipe):
    """A reproducible build uses the developer's public APK as a reference."""
    entry = build_template(recipe)
    binary = entry.get("binary") or recipe.get("Binaries") or ""
    if not binary:
        return {}
    keys = recipe.get("AllowedAPKSigningKeys", [])
    if isinstance(keys, str):
        keys = [keys]
    signers = [key.replace(":", "").lower() for key in keys]
    if not signers or not all(re.fullmatch("[0-9a-f]{64}", key) for key in signers):
        raise SubmissionError("The F-Droid binary recipe needs AllowedAPKSigningKeys.")
    policy = {"allowedSigners": signers}
    github = re.fullmatch(r"https://github\.com/([\w.-]+/[\w.-]+)/releases/download/v%v/[^/]+\.apk", binary)
    if github:
        policy["githubBinary"] = github[1]
    return policy


def find_request(app, version, username):
    query = urlencode({"scope": "all", "state": "opened", "author_username": username, "per_page": 100})
    possible = []
    for mr in api(f"projects/{UPSTREAM}/merge_requests?{query}"):
        if mr.get("author", {}).get("username", username) != username or mr["state"] != "opened":
            continue
        branch = mr["source_branch"]
        if branch not in (app, f"{app}-{version}", f"{app.split('.')[-1]}-{version}"):
            continue
        if mr["target_branch"] != "master" or not mr.get("source_project_id"):
            continue
        diffs = api(f"projects/{UPSTREAM}/merge_requests/{mr['iid']}/diffs?per_page=100")
        if any(d["new_path"] == f"metadata/{app}.yml" for d in diffs):
            possible.append((mr, diffs))
    if len(possible) > 1:
        raise SubmissionError(f"Multiple open requests match {app} {version}. Check GitLab.")
    return possible[0] if possible else (None, [])


def find_fork(username, mr):
    chosen = os.getenv("PMC_FDROID_FORK_ID")
    if mr:
        if chosen and chosen != str(mr["source_project_id"]):
            raise SubmissionError("The matching F-Droid request belongs to a different fork. Check PMC_FDROID_FORK_ID.")
        project = api(f"projects/{mr['source_project_id']}")
        if project.get("forked_from_project", {}).get("id") != UPSTREAM:
            raise SubmissionError("The open request did not come from an fdroiddata fork.")
        return project
    projects = api("projects?membership=true&search=fdroiddata&per_page=100")
    forks = [p for p in projects if p.get("forked_from_project", {}).get("id") == UPSTREAM]
    if chosen:
        for project in forks:
            if str(project["id"]) == chosen:
                return project
        raise SubmissionError("PMC_FDROID_FORK_ID must select one of your fdroiddata forks.")
    personal = [p for p in forks if p["path_with_namespace"] == f"{username}/fdroiddata"]
    if personal:
        return personal[0]
    if len(forks) > 1:
        raise SubmissionError("Multiple fdroiddata forks. Select one with PMC_FDROID_FORK_ID.")
    return forks[0] if forks else None


def ensure_fork(project_id):
    if project_id:
        return project_id
    project_id = api(f"projects/{UPSTREAM}/fork", {})["id"]
    for _ in range(60):
        project = api(f"projects/{project_id}")
        if project.get("import_status") in ("finished", "none") and project.get("default_branch"):
            return project_id
        if project.get("import_status") == "failed":
            break
        time.sleep(5)
    raise SubmissionError("GitLab has not finished creating the fdroiddata fork. Check its import status.")


def check_branch(fork, branch, expected=None):
    # GitLab's commit endpoint may update an existing branch even if a
    # starting revision is supplied. Never assume a previous run finished.
    query = urlencode({"search": f"^{branch}$", "per_page": 100})
    branches = api(f"projects/{fork}/repository/branches?{query}")
    current = next((b["commit"]["id"] for b in branches if b["name"] == branch), None)
    if not expected and current:
        raise SubmissionError(f"Branch {branch} already exists without a matching request. Check the fork.")
    if expected and current != expected:
        raise SubmissionError(f"The F-Droid branch {branch} changed. Check GitLab before retrying.")


def validate_source(recipe, commit):
    # The recipe must fetch the same project that produced the APK.
    def git(*args):
        return subprocess.check_output(["git", *args], text=True, timeout=60).strip()

    def canonical(url):
        return re.sub(r"^(?:https?://|ssh://git@|git@)", "", url).replace(":", "/").rstrip("/").removesuffix(".git")

    source = canonical(recipe["Repo"])
    if source != canonical(git("remote", "get-url", "origin")):
        raise SubmissionError("The F-Droid source repository differs from origin. Supply the correct project recipe.")
    # Project shells have a signed-in GitHub client even when origin uses
    # SSH and the shell has neither SSH access nor a private key.
    github = re.fullmatch(r"github\.com/([\w.-]+/[\w.-]+)", source)
    if github and shutil.which("gh"):
        result = subprocess.run(["gh", "api", f"repos/{github[1]}/commits/{commit}", "--jq", ".sha"],
                                text=True, stdout=subprocess.PIPE, timeout=60)
        if result.returncode or result.stdout.strip() != commit:
            raise SubmissionError("Push the release commit to GitHub and check gh access before submitting to F-Droid.")
        return
    refs = git("ls-remote", "origin", "HEAD", "refs/heads/*", "refs/tags/*")
    if not any(line.startswith(commit + "\t") for line in refs.splitlines()):
        raise SubmissionError("Push the release commit to an origin branch or tag so F-Droid can build it.")


def prepare(work, app, version, commit, builds, *, republish, custom):
    if not re.fullmatch(r"[A-Za-z]\w*(?:\.[A-Za-z]\w*)+", app, re.ASCII):
        raise SubmissionError("A valid applicationId is required for F-Droid.")
    username = api("user")["username"]
    mr, diffs = find_request(app, version, username)
    if republish and not mr:
        raise SubmissionError(f"No open F-Droid merge request for {app} {version} to correct.")
    fork = find_fork(username, mr)
    path = f"metadata/{app}.yml"
    upstream_sha = api(f"projects/{UPSTREAM}/repository/branches/master")["commit"]["id"]
    live = raw(PROJECT, upstream_sha, path)
    upstream = read_recipe(live) if live else None
    prior = last_build(upstream) if upstream else {}
    if upstream and any(str(b["versionName"]) == version for b in upstream["Builds"]) and not republish:
        raise SubmissionError(f"F-Droid already has {version}. Check pmc publish fdroid --status.")
    base = live
    old_code = None
    if mr:
        base = raw(fork["path_with_namespace"], mr["sha"], path)
        if not base:
            raise SubmissionError("The existing merge request has no matching recipe.")
        entry = last_build(read_recipe(base))
        if str(entry["versionName"]) != version:
            raise SubmissionError(f"Request !{mr['iid']} targets a different version. Check GitLab.")
        if not republish:
            raise SubmissionError(f"F-Droid request !{mr['iid']} exists. Use pmc republish fdroid.")
        old_code = int(entry["versionCode"])
        if old_code > int(prior.get("versionCode", 0)):
            prior = entry
    if not base:
        template = builds / f"fdroid-{app}.yml"
        local = Path("fdroid") / f"{app}.yml"
        if not template.is_file() and local.is_file():
            template = local
        if not template.is_file():
            raise SubmissionError(f"First submission needs a recipe at {template} or {local}.")
        base = template.read_text(encoding="utf-8")
    recipe = read_recipe(base)
    if not custom:
        validate_source(recipe, commit)
    if custom and not live:
        raise SubmissionError(f"Cannot find the base recipe for {app} on F-Droid.")
    if live:
        (work / "fdroid-live.yml").write_text(live, encoding="utf-8")
    (work / "fdroid-base.yml").write_text(base, encoding="utf-8")
    plan = {
        "app": app, "version": version, "commit": commit, "custom": custom,
        "previousVersion": prior.get("versionName"), "previousCode": prior.get("versionCode"),
        "oldCode": old_code, "upstream": upstream_sha, "exists": bool(live),
        "fork": fork["id"] if fork else None, "request": mr["iid"] if mr else None,
        "branch": mr["source_branch"] if mr else f"{app}-{version}",
        "sha": mr["sha"] if mr else None, "changes": [d["new_path"] for d in diffs],
    }
    if not custom:
        plan.update(binary_policy(recipe))
    if plan["fork"]:
        check_branch(plan["fork"], plan["branch"], plan["sha"])
    (work / "fdroid.json").write_text(json.dumps(plan), encoding="utf-8")


def update_recipe(base, plan, code):
    """Leave existing builds and comments untouched. Replace only the pending build."""
    recipe = read_recipe(base)
    previous = last_build(recipe)
    entry = dict(build_template(recipe))
    if entry.get("disable"):
        raise SubmissionError("The latest F-Droid build is disabled. Update the recipe first.")
    entry.update(versionName=plan["version"], versionCode=code, commit=plan["commit"])
    if plan.get("githubBinary") and plan.get("apk"):
        name = plan["apk"]
        if not re.fullmatch(r"[\w.+-]+\.apk", name, re.ASCII) or plan["version"] not in name:
            raise SubmissionError("Use a versioned APK filename for the F-Droid binary link.")
        pattern = name.replace(plan["version"], "%v", 1)
        binary = f"https://github.com/{plan['githubBinary']}/releases/download/v%v/{pattern}"
        if entry.get("binary") or recipe.get("Binaries") != binary:
            entry["binary"] = binary
    split_flutter = False
    if entry.get("gradle"):
        entry.update(forceversion=True, forcevercode=True)
    elif "flutter build apk" in str(entry.get("build", "")):
        # F-Droid runs the recipe in a fresh checkout without pmc's flags.
        split_flutter = "--split-per-abi" in str(entry["build"])
        if split_flutter:
            # A single ARM64 build uses the app's unmodified Android code.
            # Keep old split builds and their individual download URLs.
            entry["output"] = re.sub(r"-(?:arm64-v8a|armeabi-v7a|x86_64|x86)-", "-", entry["output"])

        # Targeting one Flutter architecture still includes every ABI in
        # third-party Android libraries. Filter those in F-Droid's clean
        # checkout, just before Flutter runs in the app directory.
        filter_native = (r"""printf '\n%s\n' 'android.defaultConfig.ndk.abiFilters.clear()' """
                         """'android.defaultConfig.ndk.abiFilters.add("arm64-v8a")' >> android/app/build.gradle*""")
        commands = entry["build"]
        steps = []
        for line in commands if isinstance(commands, list) else [commands]:
            if "flutter build apk" not in line:
                steps.append(line)
                continue
            line = re.sub(r"\s+--split-per-abi\b", "", line)
            line = re.sub(r"\s+--(?:build-name|build-number|target-platform)(?:=|\s+)\S+", "", line)
            if filter_native not in steps:
                steps.append(filter_native)
            steps.append(line.replace("flutter build apk", "flutter build apk --target-platform=android-arm64 "
                                      "--build-name=$$VERSION$$ --build-number=$$VERCODE$$"))
        entry["build"] = steps
    # Use YAML source positions to retain comments and all unrelated fields.
    lines, builds, stop = build_lines(base)
    new = yaml.dump([entry], Dumper=RecipeDumper, allow_unicode=True, sort_keys=False, width=1000)
    indent = " " * builds.start_mark.column
    new = "\n".join(indent + line for line in new.rstrip().splitlines()) + "\n"
    start = stop
    if plan["request"] or not plan["exists"]:
        if previous != recipe["Builds"][-1]:
            raise SubmissionError("The last F-Droid entry does not match the requested version.")
        start = builds.value[-1].start_mark.line
    else:
        new = "\n" + new
    lines[start:stop] = [new]
    result = "".join(lines)
    if split_flutter and "VercodeOperation" in recipe:
        result = re.sub(r"^VercodeOperation:.*\n(?:[ \t]+-.*\n)*", "", result, flags=re.MULTILINE)
        if "VercodeOperation" in read_recipe(result):
            raise SubmissionError("Check the old split APK version code settings in the F-Droid recipe.")
    for key, value in (("CurrentVersion", plan["version"]), ("CurrentVersionCode", code)):
        result, count = re.subn(rf"^{key}:.*$", f"{key}: {value}", result, flags=re.MULTILINE)
        if not count:
            result += f"\n{key}: {value}\n"
    return result


def checked_recipe(work, plan, code, *, preview=False):
    if code <= int(plan["previousCode"] or 0):
        raise SubmissionError("The F-Droid build needs a higher version code.")
    if plan["custom"]:
        name = "recipe.in" if preview else "fdroid-ready.yml"
        content = (work / name).read_text(encoding="utf-8")
    else:
        content = update_recipe((work / "fdroid-base.yml").read_text(encoding="utf-8"), plan, code)
    recipe = read_recipe(content)
    entry = last_build(recipe)
    if str(entry["versionName"]) != plan["version"] or int(entry["versionCode"]) != code:
        raise SubmissionError("The F-Droid recipe disagrees with the new APK.")
    if not plan["custom"] and str(entry["commit"]) != plan["commit"]:
        raise SubmissionError("The F-Droid recipe does not point at this commit.")
    if plan["custom"] and not preview and not re.fullmatch("[0-9a-f]{40}", str(entry["commit"])):
        raise SubmissionError("The custom F-Droid recipe needs a pinned build commit.")
    # Check with F-Droid's own parser. Keep the original document's comments
    # and unrelated fields rather than writing its reformatted copy.
    result = subprocess.run(["fdroid", "rewritemeta", "--stdin", "-W", "error"], input=content,
                            stdout=subprocess.PIPE, text=True, timeout=60, cwd=work)
    if result.returncode or not result.stdout:
        raise SubmissionError("F-Droid rejected the metadata. Check the recipe before retrying.")
    parsed = last_build(read_recipe(result.stdout))
    if int(parsed["versionCode"]) != code or str(parsed["versionName"]) != plan["version"]:
        raise SubmissionError("F-Droid did not recognize the new build.")
    if not plan["custom"]:
        # GitLab checks F-Droid's exact YAML formatting, including long
        # shell commands. Use that formatting only for the new build.
        lines, builds, stop = build_lines(content)
        formatted, new_builds, end = build_lines(result.stdout)
        lines[builds.value[-1].start_mark.line:stop] = formatted[new_builds.value[-1].start_mark.line:end]
        content = "".join(lines)
        if last_build(read_recipe(content)) != parsed:
            raise SubmissionError("F-Droid reformatted a different build. Check the order of Builds.")
    return content, entry


def check(work, code, apk=None):
    plan = json.loads((work / "fdroid.json").read_text(encoding="utf-8"))
    if apk:
        plan["apk"] = apk
    checked_recipe(work, plan, code, preview=True)
    if apk:
        (work / "fdroid.json").write_text(json.dumps(plan), encoding="utf-8")


def submit(work, code):
    plan = json.loads((work / "fdroid.json").read_text(encoding="utf-8"))
    app, version, branch = plan["app"], plan["version"], plan["branch"]
    if plan.get("githubBinary") and not plan.get("apk"):
        raise SubmissionError("Missing the verified GitHub filename for this F-Droid build.")
    content, entry = checked_recipe(work, plan, code)
    path = f"metadata/{app}.yml"
    actions = [{"action": "update" if plan["exists"] or plan["request"] else "create",
                "file_path": path, "content": content}]
    if not plan["custom"]:
        prefix = f"metadata/{app}/"
        for note in sorted((work / "notes").glob("*.txt")):
            location = f"{prefix}{note.stem}/changelogs/{code}.txt"
            actions.append({"action": "create", "file_path": location,
                            "content": note.read_text(encoding="utf-8")})
        for old in plan["changes"]:
            if old.startswith(prefix) and old.endswith(f"/changelogs/{plan['oldCode']}.txt"):
                actions.append({"action": "delete", "file_path": old})
    fork = ensure_fork(plan["fork"])
    check_branch(fork, branch, plan["sha"])
    message = f"Update {app} to {version}" if plan["exists"] else f"New App: {app}"
    description = f"{app} {version} ({code})\n\nSource commit: {entry['commit']}"
    update = {"branch": branch, "commit_message": f"{message} ({code})", "actions": actions}
    if plan["request"]:
        mr = api(f"projects/{UPSTREAM}/merge_requests/{plan['request']}")
        if (mr["state"] != "opened" or mr["sha"] != plan["sha"] or mr["source_branch"] != branch
                or mr["source_project_id"] != fork):
            raise SubmissionError("The F-Droid request changed while building. Check GitLab before retrying.")
    else:
        update.update(start_project=UPSTREAM, start_sha=plan["upstream"])
    pushed = api(f"projects/{fork}/repository/commits", update)
    if not plan["request"]:
        mr = api(f"projects/{fork}/merge_requests", {
            "source_branch": branch, "target_project_id": UPSTREAM, "target_branch": "master",
            "title": message, "description": description,
            "allow_collaboration": True, "remove_source_branch": True,
        })
    else:
        # Only replace an automatically generated description. Preserve any
        # text added by a reviewer or the release author.
        previous = last_build(read_recipe((work / "fdroid-base.yml").read_text(encoding="utf-8")))
        old = f"{app} {version} ({plan['oldCode']})\n\nSource commit: {previous['commit']}"
        if mr.get("description") == old:
            api(f"projects/{UPSTREAM}/merge_requests/{mr['iid']}", {"description": description}, method="PUT")
    print(f"F-Droid request !{mr['iid']} {mr['web_url']} (commit {pushed['id'][:10]})", file=sys.stderr)
    return {"iid": mr["iid"], "sha": pushed["id"]}


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    prep = commands.add_parser("prepare")
    prep.add_argument("work", type=Path)
    prep.add_argument("app")
    prep.add_argument("version")
    prep.add_argument("commit")
    prep.add_argument("builds", type=Path)
    prep.add_argument("--custom", action="store_true")
    prep.add_argument("--republish", action="store_true")
    for name in ("check", "submit"):
        send = commands.add_parser(name)
        send.add_argument("work", type=Path)
        send.add_argument("code", type=int)
        if name == "check":
            send.add_argument("--apk")
    args = vars(parser.parse_args())
    action = args.pop("command")
    if action == "submit":
        print(json.dumps(submit(**args)))
    else:
        {"prepare": prepare, "check": check}[action](**args)


if __name__ == "__main__":
    try:
        main()
    except SubmissionError as error:
        sys.exit(str(error))
    except (OSError, requests.RequestException, subprocess.SubprocessError,
            KeyError, TypeError, ValueError, yaml.YAMLError) as error:
        sys.exit(f"F-Droid request or recipe failed ({type(error).__name__}). Check GitLab access and metadata.")

