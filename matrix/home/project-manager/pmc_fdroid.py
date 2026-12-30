"""Publish a pinned Android release through a GitLab fdroiddata merge request."""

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
from zipfile import BadZipFile, ZipFile

import requests
import yaml


UPSTREAM = 36528  # gitlab.com/fdroid/fdroiddata
PROJECT = "fdroid/fdroiddata"
FLUTTER_TARGETS = {"armeabi-v7a": "android-arm", "arm64-v8a": "android-arm64", "x86_64": "android-x64"}
SPLIT_OPERATIONS = [f"10 * %c + {n}" for n in range(1, 4)]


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


def flutter_version(commit, subdir, version, *, minimum=1):
    """checkupdates reads the tagged source, regardless of local Flutter flags."""
    path = str(Path(subdir) / "pubspec.yaml")
    if not re.fullmatch(r"(?:[\w.-]+/)*pubspec\.yaml", path) or ".." in Path(path).parts:
        raise SubmissionError("Invalid Flutter project directory in the F-Droid recipe.")
    result = subprocess.run(["git", "show", f"{commit}:{path}"], text=True, capture_output=True, timeout=30)
    if result.returncode:
        raise SubmissionError(f"F-Droid needs {path} in the pushed release commit.")
    manifest = yaml.safe_load(result.stdout)
    value = str(manifest.get("version", "")) if isinstance(manifest, dict) else ""
    name, _, number = value.partition("+")
    if name != version or not re.fullmatch(r"[1-9][0-9]{0,9}", number) or int(number) < minimum:
        wanted = f"{version}+{minimum} or higher" if minimum > 1 else f"{version}+<code>"
        raise SubmissionError(f"{path} in the release commit says {value or 'no version'}. "
                              f"Set version: {wanted}, commit and push it before publishing to F-Droid.")
    return int(number)


def flutter_root(recipe, entries, app):
    """Only recognize literal checkout paths. Never evaluate a recipe on the host."""
    roots = set()
    for entry in entries:
        for key in ("prebuild", "build"):
            commands = entry.get(key, [])
            steps = commands if isinstance(commands, list) else [commands]
            roots.update(s.removeprefix("export repo=") for s in steps if s.startswith("export repo="))
    if not roots:
        return None
    repo = recipe["Repo"].rstrip("/").split("/")[-1].removesuffix(".git")
    if not re.fullmatch(r"[\w.-]+", repo, re.ASCII) or repo in (".", ".."):
        raise SubmissionError("Invalid repository name for the F-Droid Flutter checkout.")
    runner = f"/home/runner/work/{repo}/{repo}"
    if len(roots) != 1 or not roots <= {runner, f"/tmp/pmc-fdroid-{app}", f"/tmp/{app}"}:
        raise SubmissionError(f"Conflicting or unsupported Flutter checkout paths. Expected {runner}.")
    return roots.pop()


def split_template(entry, app, root):
    """Use the same absolute path locally and in F-Droid's Dart snapshot."""
    entry = dict(entry)
    subdir = Path(entry.get("subdir", "."))
    for key in ("prebuild", "build"):
        commands = entry.get(key, [])
        if not commands:
            continue
        steps = commands if isinstance(commands, list) else [commands]
        if not any(step.startswith("export repo=") for step in steps):
            # F-Droid starts both steps in the app subdirectory.
            up = "/".join([".."] * (len(subdir.parts) + 1))
            steps = [f"export repo={root}", f"cd {up}", f"mv {app} $repo", f"pushd {Path('$repo') / subdir}",
                     *steps, "popd", f"mv $repo {app}"]
        entry[key] = steps
    return entry


def plan_flutter(plan, recipe, upstream):
    """Recover the accepted split recipes even when a pending update dropped them."""
    pending_single = plan["request"] and "--split-per-abi" not in str(last_build(recipe).get("build", ""))
    template = upstream if upstream and pending_single else recipe
    latest = last_build(template)
    source = Path(recipe.get("UpdateCheckData", "").partition("|")[0])
    subdir = latest.get("subdir", ".")
    commands = str(latest.get("build", ""))
    if "flutter build apk" in commands and source.name == "pubspec.yaml" and source.parent != Path(subdir):
        raise SubmissionError("F-Droid checks a different pubspec.yaml from the Flutter build directory.")
    if "--split-per-abi" not in commands:
        if "flutter build apk" in commands and plan.get("githubBinary"):
            root = flutter_root(template, [latest], plan["app"])
            if root:
                plan.update(flutterRoot=root, subdir=subdir)
                source = Path(subdir) / "pubspec.yaml"
        if source.name == "pubspec.yaml":
            plan["sourceCode"] = flutter_version(plan["commit"], str(source.parent), plan["version"])
        return
    operations = template.get("VercodeOperation")
    if operations != SPLIT_OPERATIONS or recipe.get("VercodeOperation", operations) != operations:
        raise SubmissionError("Unsupported Flutter VercodeOperation. Check the three split version codes.")
    # Only the split codes include the processor digit. An earlier one-APK
    # submission already used a base code and may have overtaken upstream.
    previous = int(last_build(upstream)["versionCode"]) // 10 if upstream else 0
    if plan["request"]:
        pending = int(last_build(recipe)["versionCode"])
        previous = max(previous, pending if pending_single else pending // 10)
    if previous:
        plan["previousBase"] = previous
    code = flutter_version(plan["commit"], subdir, plan["version"], minimum=previous + 1)
    if code * 10 + 3 > 2100000000:
        raise SubmissionError("The split APK version codes exceed Android's limit.")
    splits = {}
    group = [b for b in template["Builds"] if b["versionName"] == latest["versionName"]]
    root = flutter_root(template, group, plan["app"]) or f"/tmp/pmc-fdroid-{plan['app']}"
    for n, (abi, target) in enumerate(FLUTTER_TARGETS.items(), 1):
        matches = [b for b in group if b.get("output") == f"build/app/outputs/flutter-apk/app-{abi}-release.apk"]
        if len(matches) != 1:
            raise SubmissionError(f"Missing or ambiguous F-Droid recipe for {abi}.")
        entry = matches[0]
        command = f"flutter build apk --release --split-per-abi --target-platform={target}"
        explicit = command + " --no-pub --build-name=$$VERSION$$ --build-number=$(($$VERCODE$$ / 10))"
        commands = entry.get("build", [])
        if isinstance(commands, str):
            commands = [commands]
        builds = [step for step in commands if "flutter build apk" in step]
        if (entry.get("disable") or entry.get("subdir", ".") != subdir
                or int(entry["versionCode"]) != int(latest["versionCode"]) // 10 * 10 + n
                or len(builds) != 1 or not builds[0].endswith((command, explicit))):
            raise SubmissionError(f"Check the Flutter split build and version code for {abi}.")
        splits[abi] = {"platform": target, "code": code * 10 + n, "entry": split_template(entry, plan["app"], root)}
        if builds[0].endswith(explicit):
            splits[abi]["explicitVersion"] = True
    if len(group) != len(splits):
        raise SubmissionError("Unexpected additional F-Droid builds for this release.")
    plan.update(binary_policy(template))
    plan.update(splits=splits, sourceCode=code, subdir=subdir, flutterRoot=root,
                disableJniBuildId="--build-id=none" in str(latest.get("prebuild", "")))


def find_request(app, version, username):
    query = urlencode({"scope": "all", "state": "opened", "author_username": username, "per_page": 100})
    possible = []
    for mr in api(f"projects/{UPSTREAM}/merge_requests?{query}"):
        if mr.get("author", {}).get("username", username) != username or mr["state"] != "opened":
            continue
        branch = mr["source_branch"]
        # A maintainer may update the open request to a newer release while
        # keeping the original branch. prepare() verifies the pinned YAML too.
        slug = app.split(".")[-1]
        retargeted = (mr.get("title") == f"Update {app} to {version}" and
                      re.fullmatch(rf"(?:{re.escape(app)}|{re.escape(slug)})-\d+\.\d+\.\d+", branch))
        if not retargeted and branch not in (app, f"{app}-{version}", f"{slug}-{version}"):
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
        "sha": mr["sha"] if mr else None, "added": [d["new_path"] for d in diffs if d.get("new_file")],
    }
    if not custom:
        plan.update(binary_policy(recipe))
        plan_flutter(plan, recipe, upstream)
    if plan["fork"]:
        check_branch(plan["fork"], plan["branch"], plan["sha"])
    (work / "fdroid.json").write_text(json.dumps(plan), encoding="utf-8")


def release_build(recipe, plan, template, code, abi=""):
    entry = dict(template, versionName=plan["version"], versionCode=code, commit=plan["commit"])
    if entry.get("disable"):
        raise SubmissionError("The latest F-Droid build is disabled. Update the recipe first.")
    if plan.get("githubBinary") and plan.get("apks"):
        name = plan["apks"][abi]
        if not re.fullmatch(r"[\w.+-]+\.apk", name, re.ASCII) or plan["version"] not in name:
            raise SubmissionError("Use a versioned APK filename for the F-Droid binary link.")
        pattern = name.replace(plan["version"], "%v", 1)
        binary = f"https://github.com/{plan['githubBinary']}/releases/download/v%v/{pattern}"
        if entry.get("binary") or recipe.get("Binaries") != binary:
            entry["binary"] = binary
    if abi:
        return entry
    if entry.get("gradle"):
        entry.update(forceversion=True, forcevercode=True)
    elif "flutter build apk" in str(entry.get("build", "")):
        # F-Droid runs the recipe in a fresh checkout without pmc's flags.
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
            line = re.sub(r"\s+--(?:build-name|build-number|target-platform)(?:=|\s+)\S+", "", line)
            if filter_native not in steps:
                steps.append(filter_native)
            steps.append(line.replace("flutter build apk", "flutter build apk --target-platform=android-arm64 "
                                      "--build-name=$$VERSION$$ --build-number=$$VERCODE$$"))
        entry["build"] = steps
    return entry


def update_recipe(base, plan, code):
    """Keep unrelated metadata and replace the entire pending version on a retry."""
    recipe = read_recipe(base)
    previous = last_build(recipe)
    if plan.get("splits"):
        entries = [release_build(recipe, plan, spec["entry"], spec["code"], abi)
                   for abi, spec in plan["splits"].items()]
    else:
        entries = [release_build(recipe, plan, build_template(recipe), code)]
    # Use YAML source positions to retain comments and all unrelated fields.
    lines, builds, stop = build_lines(base)
    new = yaml.dump(entries, Dumper=RecipeDumper, allow_unicode=True, sort_keys=False, width=1000)
    indent = " " * builds.start_mark.column
    new = "\n".join(indent + line for line in new.rstrip().splitlines()) + "\n"
    start = stop
    if plan["request"] or not plan["exists"]:
        if previous != recipe["Builds"][-1]:
            raise SubmissionError("The last F-Droid entry does not match the requested version.")
        index = len(recipe["Builds"]) - 1
        while plan.get("splits") and index and recipe["Builds"][index - 1]["versionName"] == previous["versionName"]:
            index -= 1
        start = builds.value[index].start_mark.line
    else:
        new = "\n" + new
    lines[start:stop] = [new]
    result = "".join(lines)
    if plan.get("splits") and "VercodeOperation" not in recipe:
        operations = "VercodeOperation:\n" + "".join(f"  - {op}\n" for op in SPLIT_OPERATIONS)
        result = re.sub(r"^(?=UpdateCheckData:|CurrentVersion:)", operations, result, count=1, flags=re.MULTILINE)
        if read_recipe(result).get("VercodeOperation") != SPLIT_OPERATIONS:
            raise SubmissionError("Cannot restore VercodeOperation in the pending F-Droid recipe.")
    for key, value in (("CurrentVersion", plan["version"]), ("CurrentVersionCode", entries[-1]["versionCode"])):
        result, count = re.subn(rf"^{key}:.*$", f"{key}: {value}", result, flags=re.MULTILINE)
        if not count:
            result += f"\n{key}: {value}\n"
    return result


def checked_recipe(work, plan, code, *, preview=False):
    if plan.get("sourceCode", code) != code:
        raise SubmissionError(f"F-Droid reads {plan['version']}+{plan['sourceCode']} from pubspec.yaml. "
                              f"Commit and push version: {plan['version']}+{code} before publishing.")
    codes = [spec["code"] for spec in plan.get("splits", {}).values()] or [code]
    if codes[0] <= int(plan["previousCode"] or 0) or code <= plan.get("previousBase", 0):
        raise SubmissionError("The F-Droid build needs a higher version code.")
    if plan["custom"]:
        name = "recipe.in" if preview else "fdroid-ready.yml"
        content = (work / name).read_text(encoding="utf-8")
    else:
        content = update_recipe((work / "fdroid-base.yml").read_text(encoding="utf-8"), plan, code)
    recipe = read_recipe(content)
    entry = last_build(recipe)
    if str(entry["versionName"]) != plan["version"] or int(entry["versionCode"]) != codes[-1]:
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
    parsed = read_recipe(result.stdout)["Builds"][-len(codes):]
    if [int(b["versionCode"]) for b in parsed] != codes or any(str(b["versionName"]) != plan["version"] for b in parsed):
        raise SubmissionError("F-Droid did not recognize all the new builds.")
    if not plan["custom"]:
        # GitLab checks F-Droid's exact YAML formatting, including long
        # shell commands. Use that formatting only for the new build.
        lines, builds, stop = build_lines(content)
        formatted, new_builds, end = build_lines(result.stdout)
        lines[builds.value[-len(codes)].start_mark.line:stop] = formatted[new_builds.value[-len(codes)].start_mark.line:end]
        content = "".join(lines)
        if read_recipe(content)["Builds"][-len(codes):] != parsed or any(str(b["commit"]) != plan["commit"] for b in parsed):
            raise SubmissionError("F-Droid reformatted different builds. Check the order of Builds.")
    return content, entry


def check_flutter_path(plan, path, abi):
    """A different path to the generated registrant changes libapp.so."""
    expected = (Path(plan["flutterRoot"]) / plan["subdir"]).as_uri().encode()
    try:
        with ZipFile(path) as archive:
            snapshot = archive.read(f"lib/{abi}/libapp.so")
    except (BadZipFile, KeyError) as error:
        raise SubmissionError(f"Missing Flutter snapshot in {path.name}.") from error
    marker = b"/.dart_tool/flutter_build/dart_plugin_registrant.dart"
    if snapshot.count(marker) != snapshot.count(expected + marker):
        raise SubmissionError(f"{path.name} was built in a different directory. "
                              f"Expected {expected.decode()}. Rebuild with github fdroid.")


def split_references(plan, files):
    result = {}
    for path in map(Path, files):
        abi = next((key for key in plan["splits"] if path.name.endswith(f"-{key}.apk")), None)
        if not abi or abi in result:
            raise SubmissionError(f"Unexpected or duplicate F-Droid APK: {path.name}.")
        check_flutter_path(plan, path, abi)
        result[abi] = path.name
    if result.keys() != plan["splits"].keys():
        raise SubmissionError("F-Droid requires a signed APK for each processor.")
    return result


def check(work, code, apk=None):
    plan = json.loads((work / "fdroid.json").read_text(encoding="utf-8"))
    if apk:
        files = [apk] if isinstance(apk, str) else apk
        if plan.get("splits"):
            plan["apks"] = split_references(plan, files)
        elif len(files) == 1:
            path = Path(files[0])
            if plan.get("flutterRoot"):
                check_flutter_path(plan, path, "arm64-v8a")
            plan["apks"] = {"": path.name}
        else:
            raise SubmissionError("Expected a single reference APK for this recipe.")
    checked_recipe(work, plan, code, preview=True)
    if apk:
        (work / "fdroid.json").write_text(json.dumps(plan), encoding="utf-8")


def submit(work, code):
    plan = json.loads((work / "fdroid.json").read_text(encoding="utf-8"))
    app, version, branch = plan["app"], plan["version"], plan["branch"]
    if plan.get("githubBinary") and not plan.get("apks"):
        raise SubmissionError("Missing verified GitHub filenames for this F-Droid build.")
    content, entry = checked_recipe(work, plan, code)
    path = f"metadata/{app}.yml"
    actions = [{"action": "update" if plan["exists"] or plan["request"] else "create",
                "file_path": path, "content": content}]
    # Fastlane changelogs belong to the app. Undo only files added for the
    # old code by an earlier submission, never an existing upstream file.
    if plan["request"] and not plan["custom"]:
        for old in plan["added"]:
            if re.fullmatch(rf"metadata/{re.escape(app)}/[\w-]+/changelogs/{plan['oldCode']}\.txt", old):
                actions.append({"action": "delete", "file_path": old})
    fork = ensure_fork(plan["fork"])
    check_branch(fork, branch, plan["sha"])
    message = f"Update {app} to {version}" if plan["exists"] else f"New App: {app}"
    description = f"{app} {version} ({entry['versionCode']})\n\nSource commit: {entry['commit']}"
    update = {"branch": branch, "commit_message": f"{message} ({entry['versionCode']})", "actions": actions}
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
            send.add_argument("--apk", action="append")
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

