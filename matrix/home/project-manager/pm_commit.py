"""Read Commit.md for pm c and commit only the changes assigned to each entry."""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field


DRAFTS = ("Commit.md", "commit.md", "commit-changes.md")
TYPE = r"\[(?:FEATURE|FIX)\]"
UNMERGED = {b"DD", b"AU", b"UD", b"UA", b"DU", b"AA", b"UU"}


def git(*args, data=None, index=None):
    env = os.environ.copy()
    if index is not None:
        env["GIT_INDEX_FILE"] = str(index)
    return subprocess.run(
        ["git", "--literal-pathspecs", "--no-optional-locks", *args],
        input=data, stdout=subprocess.PIPE, check=True, env=env,
    ).stdout


@dataclass
class Entry:
    message: str
    files: dict[str, list[int] | None] = field(default_factory=dict)

    def render(self, done):
        lines = [self.message, "", "Files:"]
        for path, numbers in self.files.items():
            suffix = ""
            if numbers:
                # On retry Git numbers only the changes left after earlier commits.
                remaining = [n - sum(i < n for i in done.get(path, ())) for n in numbers]
                suffix = " @" + ",".join(map(str, remaining))
            lines.append(f"- {path}{suffix}")
        return "\n".join(lines) + "\n"


def parse_draft(text):
    entries = []
    for block in re.split(rf"(?m)^(?=#|{TYPE})", text.strip()):
        block = block.strip().removesuffix("\n---").strip()
        if not block:
            continue
        title = block.splitlines()[0]
        if not re.fullmatch(rf"(?:#[1-9][0-9]*|{TYPE})[ \t]+(?!#[0-9])\S.*", title) or "{id}" in block:
            raise ValueError(f"Use '[FIX] Repair login' or '#42 [FIX] Repair login'. Got {title!r}")
        parts = re.split(r"(?im)^[ \t]*files[ \t]*:[ \t]*$", block, maxsplit=1)
        entry = Entry(parts[0].rstrip())
        files = parts[1] if len(parts) == 2 else ""
        for line in files.splitlines():
            if not line.strip():
                continue
            match = re.fullmatch(r"- (.+?)(?: @([0-9]+(?:,[0-9]+)*))?", line.rstrip())
            if not match:
                raise ValueError(f"{title} has an invalid file line {line!r}")
            path, selection = match.groups()
            if path in entry.files:
                raise ValueError(f"List {path} just once in {title}")
            entry.files[path] = list(map(int, selection.split(","))) if selection else None
        if len(parts) == 2 and not entry.files:
            raise ValueError(f"{title} has an empty file list")
        entries.append(entry)
    if not entries:
        raise ValueError("The commit draft is empty")
    if len(entries) > 1 and any(not entry.files for entry in entries):
        raise ValueError("Each entry in a multi-commit draft needs a Files: list")
    return entries


@dataclass
class Changes:
    mode: str
    original: bytes
    hunks: list[bytes]

    @classmethod
    def read(cls, path):
        # Zero context separates nearby edits even when ordinary git diff groups them.
        patch = git("diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-renames",
                    "--unified=0", "--inter-hunk-context=0", "HEAD", "--", path)
        header, *hunks = re.split(rb"(?m)(?=^@@ -[0-9])", patch)
        mode = re.search(rb"(?m)^index \w+\.\.\w+ (100644|100755)$", header)
        if not hunks or not mode:
            raise ValueError(f"{path} needs a whole-file entry. Only edits to tracked text files can be split.")
        return cls(mode[1].decode(), git("cat-file", "blob", "HEAD:" + path), hunks)

    def content(self, selected):
        # Work from the same original blob for every entry. Applying from the end
        # keeps offsets valid for insertions and deletions committed out of order.
        lines = re.findall(rb"[^\n]*\n|[^\n]+$", self.original)
        for n in sorted(selected, reverse=True):
            hunk = self.hunks[n - 1]
            header, body = hunk.split(b"\n", 1)
            start, count = re.match(rb"@@ -(\d+)(?:,(\d+))? ", header).groups()
            count = int(count or 1)
            pos = int(start) - int(count != 0)
            added = re.findall(rb"(?m)^\+(.*\n)", body)
            if added and body.splitlines()[-1].startswith(b"\\ "):
                added[-1] = added[-1][:-1]  # Git's missing final newline marker.
            lines[pos:pos + count] = added
        return b"".join(lines)


def check_resolution(path, content):
    # Match Git's marker width, including diff3 base markers and CRLF files.
    size = git("check-attr", "-z", "conflict-marker-size", "--", path).split(b"\0")[2]
    width = (int(size) if size.isdigit() else 0) or 7
    marker = rb"^([<=>|])\1{%d}(?:[ \t\r]|$)" % (width - 1)
    if width <= len(content) and re.search(marker, content, re.MULTILINE):
        raise ValueError(f"Remove the remaining merge conflict markers in {path}")


def check_staged_merge(index=None):
    # A file staged with the markers intact can exactly match AUTO_MERGE.
    # Check the index itself, including paths outside the draft.
    try:
        git("-c", "core.whitespace=-trailing-space,-space-before-tab", "diff",
            "--cached", "--check", "--no-color", "--no-ext-diff", "--no-textconv", index=index)
    except subprocess.CalledProcessError as error:
        if error.returncode != 2 or not error.stdout:
            raise
        details = os.fsdecode(error.stdout).rstrip()
        raise ValueError(f"Check the staged merge for conflict markers.\n{details}") from error


def prepare_merge(first, changed):
    # AUTO_MERGE records the original automatic result, before any manual
    # staging. Never silently include extra staged work in the merge.
    auto = git("rev-parse", "--revs-only", "AUTO_MERGE^{tree}").strip().decode()
    manual = set()
    if auto:
        paths = git("diff", "--cached", "--no-renames", "--diff-filter=u",
                    "--name-only", "-z", auto, "--")
        manual = {os.fsdecode(p) for p in paths.split(b"\0") if p}
        # A resolution staged exactly as HEAD disappears from git status.
        for path in manual & first.files.keys():
            changed.setdefault(path, b"M ")
    conflicts = set()
    for path, status in changed.items():
        if status in UNMERGED:
            if path not in first.files:
                raise ValueError(f"List the resolved merge conflict {path} in the first entry")
            file = Path(path)
            if status not in (b"UU", b"AA") or file.is_symlink() or not file.is_file():
                raise ValueError(f"Resolve and stage the merge conflict in {path} manually")
            content = file.read_bytes()
            if b"\0" in content:
                raise ValueError(f"Resolve and stage the binary merge conflict in {path} manually")
            check_resolution(path, content)
            conflicts.add(path)
            changed[path] = b" M"
        elif status[:1] not in (b" ", b"?"):
            automatic = auto and path not in manual
            if path not in first.files:
                if not automatic:
                    raise ValueError(f"Review staged file {path} and list it in the merge entry or unstage it")
                # Include the staged version even if the working file has
                # other edits. Show it in the preview alongside resolutions.
                first.files[path] = None
                changed[path] = b"M "
            elif first.files[path]:
                raise ValueError(f"Keep the already staged merge result for {path} in one entry")
            elif automatic and status in (b"AM", b"MM"):
                # A whole-file selection explicitly includes edits on top
                # of a file Git added or modified during this merge.
                changed[path] = b" M"
    if auto and conflicts:
        # A merge driver can leave one side untouched with no markers at
        # all. Never silently accept that side as a resolution.
        edited = git("diff", "--no-renames", "--name-only", "-z", auto, "--", *sorted(conflicts))
        untouched = conflicts - {os.fsdecode(p) for p in edited.split(b"\0") if p}
        if untouched:
            raise ValueError(f"Resolve and stage the unchanged conflict in {min(untouched)} manually")
    check_staged_merge()
    return conflicts


def plan(entries):
    git_dir = Path(os.fsdecode(git("rev-parse", "--absolute-git-dir").rstrip(b"\n")))
    if any((git_dir / name).exists() for name in ("CHERRY_PICK_HEAD", "REVERT_HEAD")):
        raise ValueError("Finish the current cherry-pick or revert before committing a draft")
    merging = (git_dir / "MERGE_HEAD").is_file()

    # NUL-delimited paths and disabled rename detection keep paths literal and
    # make both halves of a rename explicit, including a staged deletion.
    status = git("status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all",
                 "--ignore-submodules=dirty")
    changed = {}
    for record in status.split(b"\0"):
        if not record:
            continue
        path = os.fsdecode(record[3:])
        if path in DRAFTS or path.endswith("/"):
            continue
        # A staged deletion with a new working copy has two status records.
        changed[path] = record[:2] if path not in changed else b"DA"
    if not entries[0].files:
        if not changed and not merging:
            raise ValueError("Nothing to commit")
        entries[0].files = dict.fromkeys(changed)

    conflicts = prepare_merge(entries[0], changed) if merging else set()
    changes = {}
    claimed = {}
    for entry in entries:
        for path, numbers in entry.files.items():
            if path not in changed:
                raise ValueError(f"No changed file named {path!r} at the repository root")
            if changed[path] != b"??" and b" " not in changed[path]:
                raise ValueError(f"Resolve conflicting or partly staged changes to {path} first")
            if path in claimed and (not numbers or not claimed[path]):
                raise ValueError(f"Overlapping entries for {path}. Use pm c --hunks and select changes in each entry.")
            claimed.setdefault(path, set())
            if numbers:
                if path not in changes:
                    changes[path] = Changes.read(path)
                for n in numbers:
                    if not 1 <= n <= len(changes[path].hunks):
                        raise ValueError(f"{path} has no change @{n}")
                    if n in claimed[path]:
                        raise ValueError(f"{path} change @{n} is listed more than once")
                    claimed[path].add(n)
    for path in conflicts & changes.keys():
        if len(claimed[path]) != len(changes[path].hunks):
            raise ValueError(f"Assign every edit in the resolved merge conflict {path}")
        check_resolution(path, changes[path].content(entries[0].files[path]))
    staged = {path for path in claimed if changed[path].endswith(b" ")}
    return changes, staged, merging


def commit_entries(draft, text, entries, changes, staged, merging, verbose):
    # A private index keeps other staged work out of every commit. The working
    # files are never rewritten, including files split between multiple entries.
    done = {}
    with tempfile.TemporaryDirectory(prefix="pm-commit-") as folder:
        index = Path(folder) / "index"
        if merging:
            # Start from Git's actual merge index, including automatic
            # changes and deletions. A failed commit leaves it untouched.
            source = os.fsdecode(git("rev-parse", "--git-path", "index").rstrip(b"\n"))
            shutil.copyfile(source, index)
        elif git("rev-parse", "--revs-only", "HEAD").strip():
            git("read-tree", "HEAD", index=index)
        else:
            git("read-tree", "--empty", index=index)
        for i, entry in enumerate(entries):
            if draft.read_text() != text:
                raise ValueError(f"{draft} changed while committing. Review the remaining entries.")
            whole = []
            for path, numbers in entry.files.items():
                if merging and i == 0 and path in staged:
                    continue
                if not numbers:
                    whole.append(path)
                    continue
                done.setdefault(path, set()).update(numbers)
                change = changes[path]
                blob = git("hash-object", "-w", "--stdin", data=change.content(done[path])).strip().decode()
                git("update-index", "--add", "--cacheinfo", change.mode, blob, path, index=index)
            if whole:
                git("add", "-A", "--", *whole, index=index)
            if merging and i == 0:
                check_staged_merge(index)
            title = entry.message.splitlines()[0]
            print(f"[{i + 1}/{len(entries)}] {title}", flush=True)
            output = git("commit", "--cleanup=whitespace", "-F", "-", index=index,
                         data=(entry.message + "\n").encode())
            if verbose:
                sys.stdout.buffer.write(output)
            # For already staged files the normal index holds the full edit.
            # Leave any unselected changes there staged, even after a split.
            update = [path for path in entry.files if path not in staged]
            if update:
                git("reset", "--quiet", "HEAD", "--", *update)
            if draft.read_text() != text:
                raise ValueError(f"{title} was committed but {draft} changed. Review it before retrying.")
            text = "\n".join(e.render(done) for e in entries[i + 1:])
            if text:
                with tempfile.NamedTemporaryFile("w", dir=draft.parent, delete=False) as temp:
                    temp.write(text)
                os.replace(temp.name, draft)
            else:
                draft.unlink()


def main():
    parser = argparse.ArgumentParser(prog="pm c", allow_abbrev=False)
    parser.add_argument("--verbose", action="store_true")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--hunks", nargs="+", metavar="FILE")
    mode.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    os.chdir(os.fsdecode(git("rev-parse", "--show-toplevel").rstrip(b"\n")))
    if args.hunks:
        for path in args.hunks:
            for n, hunk in enumerate(Changes.read(path).hunks, 1):
                sys.stdout.buffer.write(os.fsencode(f"{path} @{n}\n") + hunk)
        return

    drafts = [Path(name) for name in DRAFTS if Path(name).is_file()]
    if not drafts:
        raise ValueError("Create Commit.md in the repository root. See pm c -h for the format.")
    draft = drafts[0]
    if len(drafts) > 1 and drafts[1].name == "commit.md" and not draft.samefile(drafts[1]):
        raise ValueError("Found both Commit.md and commit.md. Keep one draft.")
    if draft.is_symlink() or git("ls-files", "--", draft.name):
        raise ValueError(f"{draft} must be an untracked, regular draft file")
    text = draft.read_text()
    entries = parse_draft(text)
    changes, staged, merging = plan(entries)
    if merging:
        print("The first entry completes the merge and includes the files Git already staged.", flush=True)
    if args.dry_run:
        print("\n".join(entry.render({}) for entry in entries), end="")
    else:
        commit_entries(draft, text, entries, changes, staged, merging, args.verbose)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError) as error:
        sys.exit(f"pm c: {error}")
    except subprocess.CalledProcessError as error:
        sys.stderr.buffer.write(error.stdout or b"")
        sys.exit(f"pm c: git {error.cmd[3]} failed")
