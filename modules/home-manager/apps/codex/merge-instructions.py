"""Update the shared pm workflow in Claude and Codex's global instructions."""
import os
from pathlib import Path
import re
import stat
import sys
import tempfile


START = "<!-- pm workflow -->"
END = "<!-- end pm workflow -->"
LEGACY = re.compile(r"^# Git commit & README draft workflow\r?\n.*?(?=^# |\Z)", re.M | re.S)


def merge(text, workflow):
    block = f"{START}\n{workflow.strip()}\n{END}"
    if START in text or END in text:
        if text.count(START) != 1 or text.count(END) != 1 or text.index(START) >= text.index(END):
            raise ValueError("Check the pm workflow markers in the instructions")
        return text[:text.index(START)] + block + text[text.index(END) + len(END):]

    old = LEGACY.search(text)
    if old and "## commit-changes.md file" in old[0]:
        return text[:old.start()] + block + "\n\n" + text[old.end():]
    return block + ("\n\n" + text if text else "\n")


def update(path, workflow):
    # A separately managed link belongs to the user. The normal Codex link
    # already gets the change via CLAUDE.md.
    if path.is_symlink():
        return
    previous = path.read_bytes() if path.exists() else b""
    current = merge(previous.decode(), workflow).encode()
    if current == previous:
        return
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as out:
        if path.exists():
            os.fchmod(out.fileno(), stat.S_IMODE(path.stat().st_mode))
        out.write(current)
    os.replace(out.name, path)


def install(source, claude, codex):
    workflow = source.read_text()
    update(claude, workflow)
    if not codex.exists() and not codex.is_symlink():
        codex.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        codex.symlink_to(claude)
    else:
        update(codex, workflow)


if __name__ == "__main__":
    install(*map(Path, sys.argv[1:]))
