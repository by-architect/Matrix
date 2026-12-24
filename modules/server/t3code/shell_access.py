"""Per-project OpenShell grants. Only the owner-side launcher reads this file's state."""

import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess as sp
import tempfile
import time


MANAGED_ENV = {"HOME", "USER", "SHELL", "SSL_CERT_FILE", "T3CODE_HOME", "CODEX_HOME",
               "CLAUDE_CONFIG_DIR", "ANTHROPIC_API_KEY", "LD_PRELOAD"}
ACCESS_DEFAULTS = {"network": True, "adb": True, "builds": False}
BUILD_DIR = "/sandbox/.pmc-builds"
SKILL_DIR = "/sandbox/skills"


def managed_env(key):
    return key.startswith(("OPENSHELL_", "PROJECT_")) or key in MANAGED_ENV


def host_path(value):
    path = Path(value).expanduser()
    if not path.is_absolute() or ".." in path.parts or not value.isprintable():
        raise ValueError("Give an absolute path or a path starting with ~/")
    if path == Path("/") or path == Path.home():
        raise ValueError("Choose a specific file or folder inside the host filesystem")
    return path


def sandbox_path(source, target):
    if target:
        if target.startswith("~/"):
            target = "/sandbox/" + target[2:]
        dest = Path(target)
    elif source.is_relative_to(Path.home()):
        dest = Path("/sandbox") / source.relative_to(Path.home())
    else:
        dest = Path("/sandbox/shared") / source.name
    if (not str(dest).isprintable() or ".." in dest.parts or len(dest.parts) < 3
            or dest.parts[1] != "sandbox" or not dest.is_absolute()
            or dest.parts[2] in ("Projects", "data", "Opt", ".config", Path(BUILD_DIR).name, Path(SKILL_DIR).name)):
        raise ValueError("Choose a target inside /sandbox outside Projects, data, Opt, skills, .config and .pmc-builds")
    return str(dest)


def checked_source(path):
    if path.resolve(strict=True) != path or not (path.is_file() or path.is_dir()):
        raise ValueError(f"Choose a real file or directory without symbolic links: {path}")
    if not os.access(path, os.R_OK):
        raise ValueError(f"Cannot read {path}")


def env_key(key):
    if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", key):
        raise ValueError("Expected an environment variable name")
    if managed_env(key):
        raise ValueError(f"{key} is managed by the shell")
    if re.search(r"(?:^|_)(?:TOKEN|PASSWORD|SECRET|API_KEY|PRIVATE_KEY|CREDENTIALS)$", key, re.I):
        raise ValueError("Use an OpenShell provider for credentials. Shell variables are public to tools.")


class Access:
    def __init__(self, state, project_id, project, workdir):
        self.record = state / (project_id + ".access.json")
        self.sdk = Path.home() / "Opt/Android/Sdk"
        self.defaults = {
            str(project): dict(target=workdir, mode="rwx"),
            str(self.sdk): dict(target="/sandbox/Opt/Android/Sdk", mode="rx"),
        }
        self.settings = self.read()

    def read(self):
        settings = {"paths": {}, "env": {}, "config": {}}
        if self.record.exists():
            settings.update(json.loads(self.record.read_text()))
        return settings

    @property
    def paths(self):
        # A null entry explicitly revokes a default, including when the
        # optional Android SDK is installed after the setting was saved.
        merged = self.defaults | self.settings["paths"]
        if not self.sdk.is_dir() or self.sdk.resolve() != self.sdk:
            merged.pop(str(self.sdk), None)
        return {key: spec for key, spec in merged.items() if spec is not None}

    def enabled(self, key):
        return self.settings["config"].get(key, ACCESS_DEFAULTS[key]) is True

    def revision(self):
        return [self.settings] if any(self.settings.values()) else []

    def change(self, kind, action, args, env_defaults):
        with self.record.with_suffix(".lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.settings = self.read()
            old = self.settings
            self.settings = {k: dict(v) for k, v in old.items()}
            if action == "list":
                if args:
                    raise ValueError("list takes no additional arguments")
            elif kind == "config":
                if action not in ACCESS_DEFAULTS or args not in ([], ["on"], ["off"]):
                    raise ValueError("Use pm shell config network|adb|builds on|off")
                if args:
                    enabled = args == ["on"]
                    if enabled == ACCESS_DEFAULTS[action]:
                        self.settings["config"].pop(action, None)
                    else:
                        self.settings["config"][action] = enabled
            elif kind == "path":
                self.change_path(action, args)
            else:
                self.change_env(action, args, env_defaults)
            if old != self.settings:
                with tempfile.NamedTemporaryFile("w", dir=self.record.parent, delete=False) as temp:
                    json.dump(self.settings, temp, sort_keys=True)
                os.replace(temp.name, self.record)
                print("Running shells keep their access until stopped. "
                      "Use pm shell stop and reopen the project to apply changes.")

    def show_paths(self):
        paths = self.paths
        for source in sorted(self.defaults.keys() | paths.keys()):
            default = self.defaults.get(source)
            if source not in paths:
                status = "removed" if self.settings["paths"].get(source, default) is None else "unavailable"
                print(f"[{status}] {source} -> {default['target']} (default a+{default['mode']})")
                continue
            spec = paths[source]
            status = "default" if spec == default else "custom"
            note = f" (default a+{default['mode']})" if default and spec != default else ""
            if source == "/dev/shm":
                note = " (private shared memory)"
            print(f"[{status}] a+{spec['mode']}  {source} -> {spec['target']}{note}")

    def remove_path(self, key):
        if key in self.defaults:
            self.settings["paths"][key] = None
        else:
            self.settings["paths"].pop(key, None)

    def change_path(self, action, args):
        paths = self.settings["paths"]
        if action in ("remove", "reset") and args:
            for arg in args:
                key = str(host_path(arg))
                if action == "reset":
                    paths.pop(key, None)
                else:
                    self.remove_path(key)
            return
        if action in ("add", "set") and args:
            action, *args = args
        match = re.fullmatch(r"a([+=-])([rwx]+)", action)
        if not match or len(args) not in (1, 2):
            raise ValueError("Use pm shell path add a+r[w][x] SOURCE [TARGET], path a-w SOURCE, "
                             "path remove|reset SOURCE or path list")
        path = host_path(args[0])
        key = str(path)
        old = self.paths.get(key, {})
        op, letters = match.groups()
        rights = set(old.get("mode", ""))
        if op == "-":
            if not old:
                raise ValueError("This path is not shared")
            rights -= set(letters)
        else:
            rights = set(letters) if op == "=" else rights.union(letters)
        if not rights:
            self.remove_path(key)
            return
        if "r" not in rights:
            # OpenShell volumes provide read-only or read/write access.
            if old or op != "+":
                raise ValueError("Read access is required. Use path remove to revoke access.")
            # The requested mode is printed before the shell is created.
            rights.add("r")
        mode = "".join(c for c in "rwx" if c in rights)
        if key in self.defaults:
            checked_source(path)
            target = self.defaults[key]["target"]
            if len(args) == 2 and args[1] != target:
                raise ValueError(f"The default location is fixed at {target}")
        elif key == "/dev/shm":
            if mode != "rw" or len(args) != 1:
                raise ValueError("Use path add a+rw /dev/shm for private shared memory")
            target = key
        else:
            if path.parts[1] in ("dev", "proc", "sys", "run"):
                raise ValueError("Host devices, process files and service sockets cannot be mounted here")
            checked_source(path)
            target = sandbox_path(path, args[1] if len(args) == 2 else old.get("target"))
        for other, spec in self.paths.items():
            if other != key and (Path(target).is_relative_to(spec["target"]) or
                                 Path(spec["target"]).is_relative_to(target)):
                raise ValueError(f"Target overlaps {spec['target']}")
        new = dict(target=target, mode=mode)
        if new == self.defaults.get(key):
            paths.pop(key, None)
        else:
            paths[key] = new

    def change_env(self, action, args, defaults):
        if not args or action not in ("add", "set", "remove", "reset"):
            raise ValueError("Use pm shell env set NAME=VALUE, env add NAME, env remove|reset NAME or env list")
        for arg in args:
            key, sep, value = arg.partition("=")
            env_key(key)
            if action in ("remove", "reset"):
                if sep:
                    raise ValueError(f"Pass names only to env {action}")
                if action == "remove" and key == "PATH":
                    raise ValueError("PATH is required. Use env reset PATH to restore it.")
                if action == "remove" and key in defaults:
                    self.settings["env"][key] = None
                else:
                    self.settings["env"].pop(key, None)
                continue
            if not sep:
                if key not in os.environ:
                    raise ValueError(f"{key} is unset on this machine")
                value = os.environ[key]
            if (value and not value.isprintable()) or len((key + "=" + value).encode()) > 8192:
                raise ValueError("Environment entries must fit on one line and in 8 KiB")
            self.settings["env"][key] = value

    def env(self, defaults):
        result = defaults.copy()
        paths = self.paths
        for key, value in self.settings["env"].items():
            if value is None:
                result.pop(key, None)
                continue
            # Only these literal substitutions. Never run shell code from state.
            value = value.replace("${HOME}", "/sandbox").replace("$HOME/", "/sandbox/")
            if value.startswith("~/"):
                value = "/sandbox/" + value[2:]
            if key == "PATH":
                value = value.replace("${PATH}", defaults["PATH"]).replace("$PATH", defaults["PATH"])
            for source, spec in paths.items():
                if value == source or value.startswith(source + "/"):
                    value = spec["target"] + value[len(source):]
                    break
            result[key] = value
        return result

    def mounts(self, session_id, volume, *, host=None):
        # Creation includes the original named volumes. On restart only
        # custom shares need their file links and no-execute views refreshed.
        mounts = []
        for source, spec in self.paths.items():
            if source == "/dev/shm":
                continue
            path = Path(source)
            checked_source(path)
            mode = spec["mode"]
            if spec == self.defaults.get(source):
                if host:
                    name = f"pm-{host}-android-sdk" if path == self.sdk else session_id + "-files"
                    mounts.append(volume(name, spec["target"], path, read_only="w" not in mode))
                continue
            tag = hashlib.sha256(json.dumps([source, mode, spec["target"]]).encode()).hexdigest()[:16]
            name = f"{session_id}-share-{tag}"
            folder = self.record.parent / name
            folder.mkdir(mode=0o700, exist_ok=True)
            single = path.is_file()
            if single:
                # Docker volumes are directories. Do not approve the parent
                # (and all its siblings) just to share one file.
                files = folder / "files"
                files.mkdir(mode=0o700, exist_ok=True)
                link = files / "item"
                if not link.exists() or not link.samefile(path):
                    with tempfile.TemporaryDirectory(dir=folder) as temp:
                        new = Path(temp) / "item"
                        try:
                            os.link(path, new, follow_symlinks=False)
                        except OSError as error:
                            if error.errno not in (errno.EXDEV, errno.EPERM):
                                raise
                            raise ValueError("A single file must support hard links in your home "
                                             "filesystem. Share a folder instead.") from error
                        os.replace(new, link)
                path = files
            if "x" not in mode:
                path = noexec_view(name, path, folder)
            mount = volume(name, spec["target"], path, read_only="w" not in mode)
            if single:
                mount["subpath"] = "item"
            mounts.append(mount)
        return mounts

    def release(self, session_id):
        # Also release mounts removed from settings while the shell ran.
        for folder in self.record.parent.glob(session_id + "-share-*"):
            if not re.fullmatch(re.escape(session_id) + r"-share-[0-9a-f]{16}", folder.name):
                continue
            view = folder / "view"
            if view.is_mount():
                sp.run(["systemctl", "--user", "stop", folder.name + ".service"], check=True)
                if view.is_mount():
                    sp.run(["fusermount3", "-u", str(view)], check=True)
            (folder / "files/item").unlink(missing_ok=True)


def noexec_view(name, source, folder):
    # A Linux bind mount silently drops "noexec" on the first mount. A
    # separate filesystem preserves it when Docker rebinds the volume.
    target = folder / "view"
    target.mkdir(mode=0o700, exist_ok=True)
    if not target.is_mount():
        sp.run(["systemd-run", "--user", "--collect", "--unit", name,
                "--property=Type=exec", "--setenv=PATH=" + os.environ["PATH"],
                "bindfs", "-f", "-o", "noexec,nodev,nosuid", "--perms=af-x",
                "--create-with-perms=af-x", "--chmod-deny",
                "--chown-deny", "--chgrp-deny", "--xattr-none", str(source), str(target)],
               check=True, stdout=sp.DEVNULL)
        for _ in range(100):
            if target.is_mount():
                break
            time.sleep(0.05)
    if not target.is_mount() or not os.statvfs(target).f_flag & os.ST_NOEXEC:
        raise ValueError(f"Cannot enforce no-execute access on {source}")
    return target
