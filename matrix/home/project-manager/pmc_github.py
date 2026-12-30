"""Replace GitHub release assets after verifying the new uploads."""

import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys


class ReleaseError(Exception):
    pass


def gh(*args):
    return subprocess.check_output(["gh", *args], text=True, timeout=1800).strip()


def replace(work, repo, commit, previous_apk, files):
    """Keep the release and its notes. Only rename assets after all checks pass."""
    release = json.loads((work / "existing.json").read_text(encoding="utf-8"))
    base = f"repos/{repo}"
    tag = release["tag_name"]
    expected = (work / "tag-before").read_text().strip()
    release_url = f"{base}/releases/{int(release['id'])}"
    original = {item["name"]: item["id"] for item in release["assets"]}
    if not expected or previous_apk not in original:
        raise ReleaseError("Missing original GitHub tag or APK.")

    def current_tag():
        return gh("api", f"{base}/git/ref/tags/{tag}", "--jq", ".object.sha")

    def rename(asset, name):
        gh("api", "--method", "PATCH", f"{base}/releases/assets/{asset}", "-f", f"name={name}", "--silent")

    def remove(asset):
        gh("api", "--method", "DELETE", f"{base}/releases/assets/{asset}", "--silent")

    def snapshot():
        data = json.loads(gh("api", release_url))
        if data["tag_name"] != tag or data.get("draft") or data.get("immutable") or current_tag() != expected:
            raise ReleaseError("The GitHub release or tag changed. Check it before retrying.")
        assets = {item["name"]: item for item in data["assets"]}
        if any(assets.get(name, {}).get("id") != key for name, key in original.items()):
            raise ReleaseError("The existing GitHub files changed while building.")
        return assets

    # gh release upload --clobber deletes the original file first. Use
    # unique temporary names so even a failed upload leaves it available.
    prefix = "pmc-" + secrets.token_hex(8)
    pending = {}
    for index, path in enumerate(files):
        if path.name in pending or "#" in path.name:
            raise ReleaseError(f"Invalid or repeated release filename {path.name}.")
        staged = work / f"{prefix}-{index}.pending"
        os.symlink(path.resolve(), staged)
        pending[path.name] = staged
    if not any(name.lower().endswith(".apk") for name in pending):
        raise ReleaseError("Missing replacement GitHub APKs.")
    snapshot()
    uploaded = {}
    backups = {}
    moving_tag = False
    try:
        gh("release", "upload", tag, *(str(file) for file in pending.values()), "-R", repo)
        assets = snapshot()
        for name, file in pending.items():
            remote = assets.get(file.name)
            if not remote:
                raise ReleaseError(f"GitHub did not confirm the upload of {name}.")
            uploaded[name] = remote["id"]
            with file.open("rb") as data:
                digest = "sha256:" + hashlib.file_digest(data, "sha256").hexdigest()
            if remote.get("state") != "uploaded" or remote.get("digest") != digest:
                raise ReleaseError(f"GitHub's checksum for {name} differs from the new build.")
        for index, (name, asset) in enumerate(uploaded.items()):
            if name in original:
                backup = f"{prefix}-{index}.previous"
                # A connection can fail after GitHub has accepted a rename.
                backups[name] = original[name]
                rename(original[name], backup)
            rename(asset, name)
        files_now = {a["name"]: a["id"] for a in json.loads(gh("api", release_url))["assets"]}
        if any(files_now.get(name) != asset for name, asset in uploaded.items()):
            raise ReleaseError("GitHub could not confirm the new filenames.")
        if current_tag() != expected:
            raise ReleaseError("The GitHub tag changed during the upload.")
        if expected != commit:
            moving_tag = True
            gh("api", "--method", "PATCH", f"{base}/git/refs/tags/{tag}",
               "-f", f"sha={commit}", "-F", "force=true", "--silent")
            if current_tag() != commit:
                raise ReleaseError(f"GitHub could not confirm the new commit for {tag}.")
    except BaseException:
        # A lost response may mean the tag was already moved. Leave both
        # sets in place if we cannot tell which commit is now published.
        if moving_tag and current_tag() != expected:
            raise ReleaseError(f"Check the GitHub tag and the {prefix} backups before retrying.") from None
        try:
            current = json.loads(gh("api", release_url))
            staged = {file.name for file in pending.values()}
            names = {item["id"]: item["name"] for item in current["assets"]}
            for item in current["assets"]:
                if item["name"] in staged or item["id"] in uploaded.values():
                    remove(item["id"])
            for name, asset in backups.items():
                if names.get(asset, "").startswith(prefix + "-"):
                    rename(asset, name)
        except (KeyError, ValueError, OSError, subprocess.SubprocessError):
            print(f"Check {tag} and the {prefix} files on GitHub before retrying.", file=sys.stderr)
        raise

    # Only retire files of the APK family that was verified before building.
    # Leave unrelated downloads, the release title and its text untouched.
    stem = re.sub(r"(-(arm64-v8a|armeabi-v7a|x86_64|x86|universal))?\.apk$", "", previous_apk)
    family = {stem + suffix + ".apk" for suffix in ("", "-arm64-v8a", "-armeabi-v7a", "-x86", "-x86_64", "-universal")}
    obsolete = set(backups.values()) | {key for name, key in original.items() if name in family and name not in pending}
    for asset in sorted(obsolete):
        try:
            remove(asset)
        except subprocess.SubprocessError as error:
            raise ReleaseError(f"Published {tag}, but could not remove old GitHub asset {asset}.") from error


if __name__ == "__main__":
    try:
        folder, repo_name, sha, old_apk, *paths = sys.argv[1:]
        replace(Path(folder), repo_name, sha, old_apk, list(map(Path, paths)))
    except ReleaseError as error:
        sys.exit(str(error))
    except (KeyError, ValueError, OSError, subprocess.SubprocessError) as error:
        sys.exit(f"GitHub replacement failed ({type(error).__name__}). Check the tag and the release files.")
