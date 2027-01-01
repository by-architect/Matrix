"""Install the managed Home files after Android user 0 has unlocked."""

from contextlib import contextmanager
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
TASKS = "logos.owl"
PAGE_KEYS = ("home-page", "empty-page-left", "empty-page-right")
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


def page_style(current, source):
    """Replace only the three page preferences, leaving other style edits intact."""
    settings = tomllib.loads(source.decode()).get("home", {})
    lines = []
    section = ""
    start = None
    for line in current.decode().splitlines(keepends=True):
        key = line.split("=", 1)[0].strip()
        if key.startswith("["):
            section = key.split("#", 1)[0].strip()
            if section == "[home]":
                start = len(lines) + 1
                if not line.endswith("\n"):
                    line += "\n"
        if (section == "[home]" and key in PAGE_KEYS) or (
                not section and key.startswith("home.") and key[5:] in PAGE_KEYS):
            continue
        lines.append(line)
    values = [f"{key} = {str(settings[key]).lower()}\n" for key in PAGE_KEYS if key in settings]
    if start is None and values:
        lines.append("\n[home]\n")
        start = len(lines)
    if start is not None:
        lines[start:start] = values
    result = "".join(lines)
    tomllib.loads(result)
    return result.encode()


def install(tasks, apps, layout, page_settings, root=APP):
    with directory(root) as app, directory("files", app) as files, \
            directory("home", files) as home, directory("widgets", files) as widgets, \
            directory("style", files) as style:
        original = read(home, LAYOUT)
        current = read(style, STYLE)
        if not original or current is None:
            raise FileNotFoundError("Waiting for Omalauncher to initialize")
        if max(len(original), len(current)) > 1024 * 1024:
            raise ValueError("Unexpected Home configuration size")
        updated = page_style(current, page_settings)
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
        publish(widgets, APPS, apps)
        publish(widgets, TASKS, tasks)
        with archive(widgets) as saved:
            move(widgets, saved, STOCK)
        publish(style, STYLE, updated)
        # Omalauncher debounces OWL changes for 200 ms. Let it register the
        # new widget and the change from tile to face before reading the layout.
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
                # Restore the exact original unless other style settings changed.
                if current and page_style(before, current) != current:
                    before = page_style(current, before)
                publish(style, STYLE, before)
                if read(widgets, APPS) is not None:
                    os.unlink(APPS, dir_fd=widgets)
                os.unlink(STYLE_BACKUP, dir_fd=style)
            with archive(widgets) as saved:
                move(saved, widgets, STOCK)
            if read(widgets, TASKS) is not None:
                os.unlink(TASKS, dir_fd=widgets)
            time.sleep(1)
            publish(home, LAYOUT, original)
            os.unlink(BACKUP, dir_fd=home)


def render(template, pair):
    if not re.fullmatch(rb"[0-9a-f]{64} [0-9a-f]{64}", pair or b""):
        raise ValueError("Invalid local task pairing")
    pin, token = pair.split()
    return template.replace(b"@PIN@", pin).replace(b"@TOKEN@", token)


if __name__ == "__main__":
    if sys.argv[1:] == ["restore"]:
        restore()
    else:
        sources = Path("/etc/omalauncher")
        template = (sources / "widgets" / TASKS).read_bytes()
        apps = (sources / "widgets" / APPS).read_bytes()
        layout = (sources / "home/layout.toml").read_bytes()
        page_settings = (sources / "style" / STYLE).read_bytes()
        while True:
            try:
                with directory("/var/lib/logos-tasks") as state:
                    pair = read(state, "pair")
                if pair:
                    install(render(template, pair), apps, layout, page_settings)
                    break
            except FileNotFoundError:
                pass  # Service startup, first unlock or first launch.
            time.sleep(10)
