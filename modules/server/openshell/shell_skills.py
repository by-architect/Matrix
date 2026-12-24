"""Prepare the same writable skill for every shell that attaches it on this host."""

from contextlib import ExitStack
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import sys
import tempfile


def public_files(folder):
    # Common can contain private files alongside the skill. Never follow links.
    def fail(error):
        # An unreadable directory doesn't mean its resources were removed.
        raise error

    for directory, dirs, names, parent in os.fwalk(folder, onerror=fail):
        root = Path(directory)
        if root == folder:
            dirs[:] = sorted(set(dirs) & {"agents", "assets", "references", "scripts"})
            names = ["SKILL.md"] if "SKILL.md" in names else []
        dirs[:] = [d for d in dirs if not d.startswith(".") and d not in ("__pycache__", "secrets")]
        for leaf in names:
            relative = str((root / leaf).relative_to(folder))
            if leaf.startswith(".") or not relative.isprintable():
                continue
            if stat.S_ISREG(os.stat(leaf, dir_fd=parent, follow_symlinks=False).st_mode):
                fd = os.open(leaf, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
                with os.fdopen(fd, "rb") as file:
                    yield relative, file


def fingerprint(file):
    mode = os.fstat(file.fileno()).st_mode
    if not stat.S_ISREG(mode):
        raise ValueError("Expected a regular skill file")
    return [hashlib.file_digest(file, "sha256").hexdigest(), bool(mode & 0o111)]


def update_file(root, relative, previous, source):
    # Only the skill directory is mounted. A shell can replace any entry
    # below it, so open each directory without following links and replace
    # files atomically from the private parent. Never write through a link.
    path = Path(relative)
    with ExitStack() as stack:
        parent = None
        for part in [root, *path.parts[:-1]]:
            if parent is not None and source:
                try:
                    os.mkdir(part, 0o700, dir_fd=parent)
                except FileExistsError:
                    pass
            try:
                parent = os.open(part, os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
            except FileNotFoundError:
                if source is None:
                    return
                raise
            stack.callback(os.close, parent)
        try:
            info = os.stat(path.name, dir_fd=parent, follow_symlinks=False)
        except FileNotFoundError:
            if not source or (previous and relative != "SKILL.md"):
                return
        else:
            if not stat.S_ISREG(info.st_mode):
                raise ValueError(f"Expected a regular skill file at {root / path}")
            fd = os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
            with os.fdopen(fd, "rb") as file:
                if fingerprint(file) != previous:
                    print(f"Keeping shared edits to {root.name}/{relative}", file=sys.stderr)
                    return
        if source is None:
            os.unlink(path.name, dir_fd=parent)
        else:
            with tempfile.NamedTemporaryFile(dir=root.parent, delete=False) as temp:
                source.seek(0)
                shutil.copyfileobj(source, temp)
                if os.fstat(source.fileno()).st_mode & 0o111:
                    os.fchmod(temp.fileno(), 0o700)
            os.replace(temp.name, path.name, dst_dir_fd=parent)


def prepare(source, target):
    """Refresh unchanged files in place. Running shells keep the directory mounted."""
    if not re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", target.name):
        raise ValueError("Invalid skill name")
    if target.resolve() != target or source.resolve() != source:
        raise ValueError(f"Expected real skill directories for {target.name}")
    target.mkdir(parents=True, mode=0o700, exist_ok=True)
    record = target.with_name(f".{target.name}.json")
    with record.with_suffix(".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        previous = json.loads(record.read_text()) if record.exists() else {}
        entry = target / "SKILL.md"
        current = {}
        for relative, file in public_files(source):
            current[relative] = fingerprint(file)
            if previous.get(relative) != current[relative] or (relative == "SKILL.md" and not entry.exists()):
                update_file(target, relative, previous.get(relative), file)
        if "SKILL.md" not in current:
            raise ValueError(f"Missing regular SKILL.md in {source}")
        if entry.is_symlink() or not entry.is_file():
            raise ValueError(f"Missing regular SKILL.md in {target}")
        for relative in previous.keys() - current.keys():
            update_file(target, relative, previous[relative], None)
        if current != previous:
            with tempfile.NamedTemporaryFile("w", dir=target.parent, delete=False) as temp:
                json.dump(current, temp)
            os.replace(temp.name, record)


if __name__ == "__main__":
    for skill in json.loads(Path(sys.argv[1]).read_text()):
        prepare(Path(skill["source"]), Path(skill["target"]))
