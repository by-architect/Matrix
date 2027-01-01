"""Install the managed Home files after Android user 0 has unlocked."""

from contextlib import contextmanager
import hmac
import json
import os
from pathlib import Path
import re
import secrets
import stat
import sys
import time
import tomllib

APP = Path("/data/user/0/dev.omalauncher")
STOCK = ("10-today.owl", "20-fetch.owl", "45-terminal.owl", "50-koi.owl", "60-owl.owl")
BACKUP = ".layout.before-matrix"
LAYOUT = "layout.toml"
STYLE = "style.toml"
STYLE_BACKUP = ".style.before-matrix"
APPS = "logos-apps.owl"
SEARCH = "logos-search.owl"
ENTRY = "logos-entry.owl"
DOWN_BACKUP = ".style.before-notifications"
DOWN_KEYS = ("swipe-down", "swipe-down-left", "swipe-down-right")
SEARCH_BACKUP = ".style.before-drawer"
FACE_BACKUP = ".style.before-search"
RECENTS_BACKUP = ".style.before-recents"
TASKS = "logos.owl"
MATRIX = "logos-matrix.owl"
MATRIX_MARKER = ".matrix-dashboard"
PAGE_KEYS = ("home-page", "empty-page-left", "empty-page-right", "recent-apps")
DIRECTORY = os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY


@contextmanager
def directory(name, parent=None, *, create=False):
    # An app can replace any of its files. Never follow its links as root.
    if create:
        try:
            os.mkdir(name, 0o700, dir_fd=parent)
        except FileExistsError:
            create = False
    fd = os.open(name, DIRECTORY, dir_fd=parent)
    try:
        if create:
            match_owner(fd, parent)
        yield fd
    finally:
        os.close(fd)


def read(folder, name):
    try:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, "rb") as stream:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError("Expected a regular launcher file")
        return stream.read(1024 * 1024 + 1)


def match_owner(fd, folder):
    owner = os.fstat(folder)
    os.fchown(fd, owner.st_uid, owner.st_gid)
    # Android app files have the directory's per-app SELinux categories.
    if "security.selinux" in os.listxattr(folder):
        os.setxattr(fd, "security.selinux", os.getxattr(folder, "security.selinux"))


def publish(folder, name, data):
    if read(folder, name) == data:
        return
    temp = ".matrix-" + secrets.token_hex(12)
    fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=folder)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
            stream.flush()
            match_owner(fd, folder)
        os.replace(temp, name, src_dir_fd=folder, dst_dir_fd=folder)
    except BaseException:
        os.unlink(temp, dir_fd=folder)
        raise


@contextmanager
def archive(widgets):
    # Keep Matrix backups separate from the launcher's own undo history.
    with directory(".removed", widgets, create=True) as removed, directory("logos", removed, create=True) as saved:
        yield saved


def move(source, target, names):
    present = [name for name in names if read(source, name) is not None]
    if any(read(target, name) is not None for name in present):
        raise FileExistsError("Refusing to replace an existing launcher backup")
    for name in present:
        os.rename(name, name, src_dir_fd=source, dst_dir_fd=target)


def merge_style(current, source, table, keys):
    """Replace the managed settings, leaving other style edits intact."""
    settings = tomllib.loads(source.decode()).get(table, {})
    lines = []
    section = ""
    start = None
    for line in current.decode().splitlines(keepends=True):
        key = line.split("=", 1)[0].strip()
        if key.startswith("["):
            section = key.split("#", 1)[0].strip()
            if section == f"[{table}]":
                start = len(lines) + 1
                if not line.endswith("\n"):
                    line += "\n"
        if (section == f"[{table}]" and key in keys) or (
                not section and key.startswith(table + ".") and key[len(table)+1:] in keys):
            continue
        lines.append(line)
    values = [f"{key} = {json.dumps(settings[key], ensure_ascii=False)}\n" for key in keys if key in settings]
    if start is None and values:
        lines.append(f"\n[{table}]\n")
        start = len(lines)
    if start is not None:
        lines[start:start] = values
    result = "".join(lines)
    tomllib.loads(result)
    return result.encode()


def page_style(current, source, gestures=None, down=None):
    result = merge_style(current, source, "home", PAGE_KEYS)
    if gestures is not None:
        result = merge_style(result, gestures, "gestures", ("swipe-up",))
    if down is not None:
        result = merge_style(result, down, "gestures", DOWN_KEYS)
    return result


def install(tasks, apps, search, entry, matrix, layout, page_settings, root=APP):
    with directory(root) as app, directory("files", app) as files, \
            directory("home", files) as home, directory("widgets", files) as widgets, \
            directory("style", files) as style:
        original = read(home, LAYOUT)
        current = read(style, STYLE)
        if not original or current is None:
            raise FileNotFoundError("Waiting for Omalauncher to initialize")
        if max(len(original), len(current)) > 1024 * 1024:
            raise ValueError("Unexpected Home configuration size")
        updated = page_style(current, page_settings, page_settings, page_settings)
        first_entry = read(style, DOWN_BACKUP) is None
        if first_entry and read(widgets, ENTRY) is not None:
            raise FileExistsError("Refusing to overwrite an unmanaged search entry")
        if read(home, MATRIX_MARKER) is None and read(widgets, MATRIX) is not None:
            raise FileExistsError("Refusing to overwrite an unmanaged Matrix page")
        first_search = read(style, SEARCH_BACKUP) is None
        if first_search and read(widgets, SEARCH) is not None:
            raise FileExistsError("Refusing to overwrite an unmanaged search page")
        # Phones with the old tasks-only preset already have a layout backup.
        first_apps_install = read(style, STYLE_BACKUP) is None
        if first_apps_install and read(widgets, APPS) is not None:
            raise FileExistsError("Refusing to overwrite an unmanaged apps widget")
        if read(home, BACKUP) is None:
            if read(widgets, TASKS) is not None:
                raise FileExistsError("Refusing to overwrite an unmanaged logos.owl")
            publish(home, BACKUP, original)
        if first_apps_install:
            publish(style, STYLE_BACKUP, current)
        # The full-screen preset already saved the user's original swipe-up.
        previous = read(style, FACE_BACKUP)
        if first_search:
            publish(style, SEARCH_BACKUP, current if previous is None else previous)
        # Earlier presets left the recent apps strip under the user's control.
        if read(style, RECENTS_BACKUP) is None:
            publish(style, RECENTS_BACKUP, current)
        # The right-hand entry face and swipe-down overrides arrived together.
        if first_entry:
            publish(style, DOWN_BACKUP, current)
        publish(widgets, SEARCH, search)
        publish(widgets, ENTRY, entry)
        publish(widgets, APPS, apps)
        publish(widgets, TASKS, tasks)
        publish(home, MATRIX_MARKER, b"1")
        publish(widgets, MATRIX, matrix)
        with archive(widgets) as saved:
            move(widgets, saved, STOCK)
            if previous is not None:
                move(widgets, saved, ("logos-blank.owl",))
                os.unlink(FACE_BACKUP, dir_fd=style)
        publish(style, STYLE, updated)
        # Omalauncher debounces OWL changes for 200 ms. Let it register the
        # new faces and the change from tile to face before reading the layout.
        if original != layout:
            time.sleep(1)
        publish(home, LAYOUT, layout)


def restore(root=APP):
    with directory(root) as app, directory("files", app) as files, \
            directory("home", files) as home, directory("widgets", files) as widgets, \
            directory("style", files) as style:
        original = read(home, BACKUP)
        if original:
            before = read(style, STYLE_BACKUP)
            if before is not None:
                current = read(style, STYLE)
                search = read(style, SEARCH_BACKUP)
                down = read(style, DOWN_BACKUP)
                recents = read(style, RECENTS_BACKUP)
                if recents is not None and recents != before:
                    before = merge_style(before, recents, "home", ("recent-apps",))
                # Restore the exact original unless other style settings changed.
                if current and (page_style(before, current, current if search is not None else None,
                                           current if down is not None else None) != current
                                or (search is not None and search != before)
                                or (down is not None and down != before)):
                    before = page_style(current, before, search, down)
                publish(style, STYLE, before)
                if down is not None:
                    if read(widgets, ENTRY) is not None:
                        os.unlink(ENTRY, dir_fd=widgets)
                    os.unlink(DOWN_BACKUP, dir_fd=style)
                if recents is not None:
                    os.unlink(RECENTS_BACKUP, dir_fd=style)
                if search is not None:
                    if read(widgets, SEARCH) is not None:
                        os.unlink(SEARCH, dir_fd=widgets)
                    os.unlink(SEARCH_BACKUP, dir_fd=style)
                if read(widgets, APPS) is not None:
                    os.unlink(APPS, dir_fd=widgets)
                os.unlink(STYLE_BACKUP, dir_fd=style)
            with archive(widgets) as saved:
                move(saved, widgets, STOCK)
            if read(home, MATRIX_MARKER) is not None:
                if read(widgets, MATRIX) is not None:
                    os.unlink(MATRIX, dir_fd=widgets)
                os.unlink(MATRIX_MARKER, dir_fd=home)
            if read(widgets, TASKS) is not None:
                os.unlink(TASKS, dir_fd=widgets)
            time.sleep(1)
            publish(home, LAYOUT, original)
            os.unlink(BACKUP, dir_fd=home)


def render(template, pair):
    if not re.fullmatch(rb"[0-9a-f]{64} [0-9a-f]{64}", pair or b""):
        raise ValueError("Invalid local launcher pairing")
    pin, token = pair.split()
    return template.replace(b"@PIN@", pin).replace(b"@TOKEN@", token)


def client(template, pair, role):
    if not re.fullmatch(rb"[0-9a-f]{64} [0-9a-f]{64}", pair or b""):
        raise ValueError("Invalid Home pairing")
    pin, token = pair.split()
    key = hmac.digest(token, role.encode(), "sha256").hex().encode()
    return template.replace(b"@HUB_PIN@", pin).replace(b"@HUB_TOKEN@", key)


if __name__ == "__main__":
    if sys.argv[1:] == ["restore"]:
        restore()
    else:
        sources = Path("/etc/omalauncher")
        template = (sources / "widgets" / TASKS).read_bytes()
        apps = (sources / "widgets" / APPS).read_bytes()
        search = (sources / "widgets" / SEARCH).read_bytes()
        entry = (sources / "widgets" / ENTRY).read_bytes()
        matrix = (sources / "widgets" / MATRIX).read_bytes()
        layout = (sources / "home/layout.toml").read_bytes()
        page_settings = (sources / "style" / STYLE).read_bytes()
        while True:
            try:
                with directory("/var/lib/logos-tasks") as state:
                    pair = read(state, "pair")
                with directory("/var/lib/logos-calls") as state:
                    calls = read(state, "pair")
                with directory("/var/lib/logos-hub") as state:
                    hub = read(state, "pair")
                if pair and calls and hub:
                    install(render(template, pair), client(apps, hub, "apps"),
                            client(render(search, calls), hub, "search"), entry, client(matrix, hub, "matrix"),
                            layout, page_settings)
                    break
            except FileNotFoundError:
                pass  # Service startup, first unlock or first launch.
            time.sleep(10)
