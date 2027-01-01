"""Install the managed Home files after Android user 0 has unlocked."""

from contextlib import contextmanager
import os
from pathlib import Path
import re
import secrets
import stat
import sys
import time

APP = Path("/data/user/0/dev.omalauncher")
STOCK = ("10-today.owl", "20-fetch.owl", "45-terminal.owl", "50-koi.owl", "60-owl.owl")
BACKUP = ".layout.before-matrix"
LAYOUT = "layout.toml"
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


def install(widget, layout, root=APP):
    with directory(root) as app, directory("files", app) as files, \
            directory("home", files) as home, directory("widgets", files) as widgets:
        original = read(home, LAYOUT)
        if not original:
            raise FileNotFoundError("Waiting for Omalauncher to initialize")
        if len(original) > 1024 * 1024:
            raise ValueError("Unexpected Home layout size")
        if read(home, BACKUP) is None:
            if read(widgets, "logos.owl") is not None:
                raise FileExistsError("Refusing to overwrite an unmanaged logos.owl")
            publish(home, BACKUP, original)
        publish(widgets, "logos.owl", widget)
        with archive(widgets) as saved:
            move(widgets, saved, STOCK)
        publish(home, LAYOUT, layout)


def restore(root=APP):
    with directory(root) as app, directory("files", app) as files, \
            directory("home", files) as home, directory("widgets", files) as widgets:
        original = read(home, BACKUP)
        if original:
            with archive(widgets) as saved:
                move(saved, widgets, STOCK)
            if read(widgets, "logos.owl") is not None:
                os.unlink("logos.owl", dir_fd=widgets)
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
        template = (sources / "widgets/logos.owl").read_bytes()
        layout = (sources / "home/layout.toml").read_bytes()
        while True:
            try:
                with directory("/var/lib/logos-tasks") as state:
                    pair = read(state, "pair")
                if pair:
                    install(render(template, pair), layout)
                    break
            except FileNotFoundError:
                pass  # Service startup, first unlock or first launch.
            time.sleep(10)
