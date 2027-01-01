"""Build Navidrome's private view of MPD playlists, preserving the SSD copies."""

import os
from pathlib import Path
import sys
import tempfile


def relative_entries(data):
    # Keep the BOM, comments, line endings, duplicates and user-defined order.
    bom = b"\xef\xbb\xbf" if data.startswith(b"\xef\xbb\xbf") else b""
    return bom + b"".join(
        b"../" + line if line.startswith(b"Artists/") else line
        for line in data[len(bom):].splitlines(keepends=True)
    )


def refresh(source, target):
    if not source.is_dir():
        return
    seen = set()
    for path in source.iterdir():
        if (path.name.startswith(".") or path.is_symlink() or not path.is_file()
                or path.suffix.lower() not in (".m3u", ".m3u8", ".nsp")):
            continue
        seen.add(path.name)
        dest = target / path.name
        data = path.read_bytes()
        if path.suffix.lower() != ".nsp":
            data = relative_entries(data)
        if dest.exists() and dest.read_bytes() == data:
            continue
        with tempfile.NamedTemporaryFile(dir=target, prefix=".", delete=False) as temp:
            temp.write(data)
        os.replace(temp.name, dest)
    for dest in target.iterdir():
        if dest.is_file() and dest.name not in seen and dest.suffix.lower() in (".m3u", ".m3u8", ".nsp"):
            dest.unlink()


if __name__ == "__main__":
    refresh(Path(sys.argv[1]), Path(os.environ["STATE_DIRECTORY"]))
