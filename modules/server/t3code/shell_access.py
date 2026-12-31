"""Per-project OpenShell grants. Only the owner-side launcher reads this file's state."""

import errno
import fcntl
from functools import cached_property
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
ACCESS_DEFAULTS = {"network": True, "adb": False, "builds": False}
BUILD_DIR = "/sandbox/.pmc-builds"
SKILL_DIR = "/sandbox/skills"


def managed_env(key):
    return key.startswith(("OPENSHELL_", "PROJECT_")) or key in MANAGED_ENV


def host_path(value):
    path = Path.home() / value[2:].lstrip("/") if value.startswith("~/") else Path(value).expanduser()
    if not path.is_absolute() or ".." in path.parts or not value.isprintable():
        raise ValueError("Give an absolute path or a path starting with ~/")
    if len(path.parts) < 2 or path == Path.home():
        raise ValueError("Choose a specific file or folder inside the host filesystem")
    return path


def sandbox_path(source, target):
    if source.parts[1] in ("dev", "proc", "sys", "run"):
        raise ValueError("Host devices, process files and service sockets cannot be mounted here")
    if target:
        if target.startswith("~/"):
            target = "/sandbox/" + target[2:]
        dest = Path(target)
    elif source.is_relative_to(Path.home()):
        dest = Path("/sandbox") / source.relative_to(Path.home())
    else:
        dest = Path("/sandbox/shared") / source.name
    if (not str(dest).isprintable() or ".." in dest.parts or len(dest.parts) < 3
            or dest.parts[:2] != ("/", "sandbox")
            or dest.parts[2] in ("Projects", "data", ".config", Path(BUILD_DIR).name, Path(SKILL_DIR).name)):
        raise ValueError("Choose a target inside /sandbox outside Projects, data, skills, .config and .pmc-builds")
    # The ADB policy trusts the SDK binary at this exact location.
    if dest.parts[2] == "Opt" and source != Path.home() / dest.relative_to("/sandbox"):
        raise ValueError("Only the matching path under ~/Opt can be mounted under /sandbox/Opt")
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


def env_value(key, value):
    if (value and not value.isprintable()) or len((key + "=" + value).encode()) > 8192:
        raise ValueError("Environment entries must fit on one line and in 8 KiB")
    return value


def skill_default(values, key, value):
    if values.setdefault(key, value) != value:
        raise ValueError(f"Selected skills give conflicting defaults for {key}")


class Access:
    def __init__(self, state, project_id, project, workdir, profiles=()):
        self.record = state / (project_id + ".access.json")
        self.project = str(project)
        self.workdir = workdir
        self.profiles = profiles
        self.settings = self.read()

    @cached_property
    def defaults(self):
        paths = {self.project: dict(target=self.workdir, mode="rwx")}
        for profile in self.profiles:
            for share in profile.get("paths", []):
                source = host_path(share["source"])
                target = sandbox_path(source, share["target"])
                skill_default(paths, str(source), dict(target=target, mode=share["mode"]))
        return paths

    @cached_property
    def skill_env(self):
        values = {}
        for profile in self.profiles:
            for key, value in profile.get("environment", {}).items():
                env_key(key)
                skill_default(values, key, env_value(key, value))
        return values

    def read(self):
        settings = {"paths": {}, "env": {}, "config": {}}
        if self.record.exists():
            settings.update(json.loads(self.record.read_text()))
        return settings

    @cached_property
    def missing_shares(self):
        # Use the same availability for validation, the mounts and their labels.
        return {source for source in self.defaults if source != self.project and not Path(source).exists()}

    @property
    def paths(self):
        # A null entry revokes a default even when the source appears later.
        merged = self.defaults | self.settings["paths"]
        return {key: spec for key, spec in merged.items() if spec is not None and key not in self.missing_shares}

    def validate_paths(self):
        paths = self.paths
        for source, spec in paths.items():
            if source in self.defaults and source != self.project:
                checked_source(Path(source))
                # A broader grant must not silently undo a previous removal,
                # e.g. ~/Opt after the owner removed ~/Opt/Android/Sdk.
                for child, override in self.settings["paths"].items():
                    if override is None and Path(child).is_relative_to(source):
                        raise ValueError(f"{source} would expose removed path {child}. "
                                         "Review the shares with pm shell path list.")
            for other, share in paths.items():
                if source != other and Path(spec["target"]).is_relative_to(share["target"]):
                    raise ValueError(f"Target {spec['target']} overlaps {share['target']}")

    def enabled(self, key):
        default = ACCESS_DEFAULTS[key] or any(profile.get(key) is True for profile in self.profiles)
        return self.settings["config"].get(key, default) is True

    def revision(self):
        # The project already has its own identity. Include changes to its
        # access, and to the availability and permissions of skill shares.
        paths = self.paths
        project = paths.pop(self.project, None)
        return [project and project["mode"], paths, self.settings["env"], self.skill_env,
                {key: self.enabled(key) for key in ACCESS_DEFAULTS}]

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
                if action not in ACCESS_DEFAULTS or args not in ([], ["on"], ["off"], ["reset"]):
                    raise ValueError("Use pm shell config network|adb|builds on|off|reset")
                if args:
                    if args == ["reset"]:
                        self.settings["config"].pop(action, None)
                    else:
                        self.settings["config"][action] = args == ["on"]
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
            status = "default" if source == self.project else "skill"
            if spec != default:
                status = "custom"
            note = f" (default a+{default['mode']})" if default and spec != default else ""
            if source == "/dev/shm":
                note = " (private shared memory)"
            print(f"[{status}] a+{spec['mode']}  {source} -> {spec['target']}{note}")

    def remove_path(self, key):
        paths = self.paths
        if key not in paths:
            for source in paths:
                if Path(key).is_relative_to(source):
                    raise ValueError(f"{key} is shared through {source}. Remove the parent share to revoke access.")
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
            self.settings["env"][key] = env_value(key, value)

    def env(self, defaults, overrides=None):
        result = defaults.copy()
        paths = self.paths
        if overrides is None:
            overrides = self.settings["env"]
        for key, value in overrides.items():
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

    def mounts(self, session_id, volume, *, create=False):
        # Creation includes the original named volumes. On restart only
        # custom shares need their file links and no-execute views refreshed.
        mounts = []
        for source, spec in self.paths.items():
            if source == "/dev/shm":
                continue
            path = Path(source)
            checked_source(path)
            mode = spec["mode"]
            if source == self.project and spec == self.defaults.get(source):
                if create:
                    mounts.append(volume(session_id + "-files", spec["target"], path, read_only=False))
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
