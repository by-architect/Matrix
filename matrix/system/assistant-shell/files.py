"""Read user files and make new copies. No caller supplies a host command."""

from contextlib import contextmanager
import os
import shutil
import stat

from user_files import user_path


@contextmanager
def parent(roots, location):
    machine, sep, path = location.partition(":")
    if not sep or machine not in roots:
        raise ValueError("Choose a device and relative path: " + ", ".join(roots))
    parts = path.rstrip("/").split("/") if path else []
    checked = (["Storage"] if machine == "storage" else []) + parts
    if not user_path(checked):
        raise ValueError("Use a relative path to user files. Private files and navigation are excluded.")
    root = roots[machine]
    if root.startswith("/mnt/"):
        # An offline SSH mount leaves an empty directory underneath it.
        mount = "/".join(root.split("/")[:3])
        os.stat(root)
        if not os.path.ismount(mount):
            raise ValueError(f"{machine} is offline.")
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    directory = os.open(root, flags)
    try:
        for part in parts[:-1]:
            following = os.open(part, flags, dir_fd=directory)
            os.close(directory)
            directory = following
        yield directory, parts[-1] if parts else ".", checked
    finally:
        os.close(directory)


@contextmanager
def regular(roots, location):
    with parent(roots, location) as (directory, name, _):
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
        with os.fdopen(fd, "rb") as source:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_nlink > 1:
                raise ValueError("Choose a regular file without links.")
            yield source


def copy_entry(src, name, dst, new_name, source_parts, target_parts):
    """Create an entirely new tree. Never merge into an existing folder."""
    info = os.stat(name, dir_fd=src, follow_symlinks=False)
    if stat.S_ISREG(info.st_mode) and info.st_nlink == 1:
        with os.fdopen(os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=src), "rb") as incoming:
            if not os.path.samestat(info, os.fstat(incoming.fileno())):
                raise ValueError("Source changed while copying.")
            flags = os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_WRONLY
            with os.fdopen(os.open(new_name, flags, 0o600, dir_fd=dst), "wb") as outgoing:
                shutil.copyfileobj(incoming, outgoing, length=1024 * 1024)
        return 1, 0
    if not stat.S_ISDIR(info.st_mode):
        return 0, 1
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    folder = os.open(name, flags, dir_fd=src)
    try:
        os.mkdir(new_name, 0o700, dir_fd=dst)
        destination = os.open(new_name, flags, dir_fd=dst)
        try:
            copied = skipped = 0
            with os.scandir(folder) as listing:
                for child in listing:
                    before, after = [*source_parts, child.name], [*target_parts, child.name]
                    if not user_path(before) or not user_path(after):
                        skipped += 1
                        continue
                    added, ignored = copy_entry(folder, child.name, destination, child.name, before, after)
                    copied += added
                    skipped += ignored
            return copied, skipped
        finally:
            os.close(destination)
    finally:
        os.close(folder)


def copy(roots, source, target):
    with parent(roots, source) as (src, name, before), parent(roots, target) as (dst, new_name, after):
        if name == "." or new_name == ".":
            raise ValueError("Name a file or folder on each device.")
        if (source.partition(":")[0] == target.partition(":")[0] and len(after) > len(before)
                and [p.casefold() for p in after[:len(before)]] == [p.casefold() for p in before]):
            raise ValueError("Choose a destination outside the source folder.")
        copied, skipped = copy_entry(src, name, dst, new_name, before, after)
    if not copied and skipped:
        return f"No files copied. Skipped {skipped} private or linked entries."
    return f"Copied {copied} files from {source} to {target}. Skipped {skipped} private or linked entries."


def entries(fd, parts):
    with os.scandir(fd) as listing:
        for item in listing:
            if user_path([*parts, item.name]) and not item.is_symlink():
                yield item


def usage(fd, parts):
    total = 0
    for item in entries(fd, parts):
        if item.is_dir(follow_symlinks=False):
            child = os.open(item.name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            try:
                total += usage(child, [*parts, item.name])
            finally:
                os.close(child)
        elif item.is_file(follow_symlinks=False):
            total += item.stat(follow_symlinks=False).st_size
    return total


def files(roots, args):
    match args:
        case ["copy", source, target]:
            return copy(roots, source, target)
        case ["read", path]:
            with regular(roots, path) as source:
                content = source.read(32769)
                return content[:32768].decode(errors="replace") + ("\n[shortened]" if len(content) > 32768 else "")
        case [("list" | "du") as action, path, *filters] if len(filters) <= 1:
            with parent(roots, path) as (directory, name, parts):
                fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory)
                try:
                    if action == "du":
                        return f"{usage(fd, parts)} bytes of user files in {path}"
                    query = filters[0].casefold() if filters else ""
                    rows = sorted(item.name + ("/" if item.is_dir() else "") for item in entries(fd, parts)
                                  if query in item.name.casefold())
                    return "\n".join(rows[:250] + (["[narrow the search]"] if len(rows) > 250 else []))
                finally:
                    os.close(fd)
        case _:
            raise ValueError("Use files list DEVICE:folder [text], du DEVICE:folder, read DEVICE:file "
                             "or copy DEVICE:path DEVICE:new-path. Devices: " + ", ".join(roots))
