"""pm shell: one sandbox and T3 environment per project on its owning machine."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import socket
import subprocess as sp
import sys
import tempfile
import time
from urllib.parse import parse_qs, urlencode, urlsplit

from codex_preferences import codex_preferences
from docker_images import project_image, project_packages, skill_packages, storage_id
from shell_access import Access, BUILD_DIR, SKILL_DIR, managed_env
import shell_clipboard
import shell_skills


ADB_HOST = "host.openshell.internal"
ADB_PORT = 5037
T3_DESCRIPTOR = "/.well-known/t3/environment"
TMUX_CONFIG = "/sandbox/.config/tmux/tmux.conf"
AGENTS = ("claude", "codex")
PROJECT_EFFORT = "max"


def editors(home):
    # Only import editor names that the image provides.
    try:
        settings = json.loads((home / ".claude/settings.json").read_text())
        env = settings.get("env", {})
    except (OSError, ValueError, AttributeError):
        env = {}
    return {key: env[key] if isinstance(env, dict) and env.get(key) in ("vim", "nvim", "nano") else "nvim"
            for key in ("EDITOR", "VISUAL")}


def environment_id(descriptor):
    try:
        data = json.loads(descriptor)
    except ValueError:
        return None
    identity = data.get("environmentId") if isinstance(data, dict) else None
    return identity if isinstance(identity, str) and identity else None


def directories(root):
    return sorted(p for p in root.iterdir()
                  if not p.name.startswith(".") and p.name.isprintable()
                  and not p.is_symlink() and p.is_dir())


def workspaces(root):
    for project in directories(root):
        yield project.name


def current(root):
    try:
        relative = Path.cwd().relative_to(root.resolve())
    except ValueError:
        return None
    return str(relative) if relative.parts else None


def workspace(root, path):
    parts = path.split("/")
    if any(p in ("", ".", "..") or not p.isprintable() for p in parts):
        raise ValueError(f"Unsafe project path: {path}")
    validate(root, parts[0])
    folder = root / path
    if not folder.is_dir() or folder.resolve() != root.resolve() / path:
        raise ValueError(f"Missing or unsafe directory: {path}")
    return parts[0]


def validate(root, path):
    folder = root / path
    if (not path or "/" in path or path.startswith(".") or not path.isprintable()
            or folder.is_symlink() or not folder.is_dir()):
        raise ValueError(f"Missing or unsafe project name: {path}")
    return folder


def readable_name(path, taken):
    # OpenShell 0.1.8 accepts at most 19 characters.
    prefix = re.sub("[^a-z0-9]+", "-", path.lower()).strip("-") or "project"
    if prefix[0].isdigit():
        prefix = "p-" + prefix
    number = 1
    while True:
        suffix = "" if number == 1 else f"-{number}"
        limit = 19 - len(suffix)
        name = prefix[:limit].rstrip("-") + suffix
        if name not in taken:
            return name
        number += 1


def output(*command, **kwargs):
    return sp.check_output(command, text=True, **kwargs).strip()


def run(*command):
    sp.run(command, check=True, stdin=sp.DEVNULL, stdout=sys.stderr)


def pick(items, prompt):
    result = sp.run(["fzf", "--reverse", "--prompt", prompt], input="\n".join(items),
                    text=True, stdout=sp.PIPE)
    if result.returncode:
        sys.exit(result.returncode)
    return result.stdout.rstrip("\n")


def pairing_request(web, link, host):
    # T3 saves environments per browser origin. Its hosted pairing route
    # keeps the app on the shared page and connects directly to the project.
    # Only the fragment carries the one-time code.
    target = urlsplit(link)
    tokens = parse_qs(target.fragment).get("token", [])
    if (target.scheme != "http" or target.path != "/pair" or len(tokens) != 1
            or target.hostname != host + "." + urlsplit(web).hostname.partition(".")[2]
            or target.port not in range(18000, 20000) or target.username is not None):
        raise ValueError("Unexpected T3 pairing address for " + host)
    return {"host": f"http://{target.hostname}:{target.port}", "pairingCode": tokens[0]}


def add_environment(web, link, host, path):
    pairing = pairing_request(web, link, host)
    query = urlencode({"host": pairing["host"], "label": f"{host} / {path}"})
    url = f"{web}/pair?{query}#" + urlencode({"token": pairing["pairingCode"]})
    if os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY"):
        # Do not include a pairing URL in command failure messages.
        if sp.run(["xdg-open", url], stdout=sp.DEVNULL, stderr=sp.DEVNULL).returncode == 0:
            print(f"Choose Open app after pairing, or reload {web} in the same browser.")
            return
    print(f"Open this one-time link in your T3 browser within 10 minutes.\n{url}")


def allocate_port(state, name, address):
    # A stable, separate port per environment lets a paired device reconnect.
    with (state / "ports.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        record = state / (name + ".port")
        if record.exists():
            return record.read_text().strip()
        used = {p.read_text().strip() for p in state.glob("*.port")}
        for port in range(18000, 20000):
            if str(port) in used:
                continue
            with socket.socket() as sock:
                try:
                    sock.bind((address, port))
                except OSError:
                    continue
            record.write_text(str(port))
            return str(port)
    raise ValueError("No free T3 port on the tailnet address")


def volume(name, target, source=None, read_only=False):
    options = {"device": str(source), "type": "none",
               "o": "bind,ro" if read_only else "bind"} if source else {}
    labels = {"openshell.ai/sandbox-attachable": "true",
              "openshell.ai/sandbox-attachable-workspace": "default"}
    command = ["docker", "volume", "create", "--driver", "local"]
    for flag, fields in (("--opt", options), ("--label", labels)):
        for key, value in fields.items():
            command.extend([flag, f"{key}={value}"])
    output(*command, name)
    # Docker returns an existing volume unchanged, even if the path differs.
    actual = json.loads(output("docker", "volume", "inspect", name))[0]
    if (actual["Driver"] != "local" or (actual["Options"] or {}) != options
            or not labels.items() <= (actual["Labels"] or {}).items()):
        raise ValueError(f"Wrong path, driver or labels on volume {name}")
    return dict(type="volume", source=name, target=str(target), read_only=read_only)


def state_dir():
    state = Path.home() / ".local/state/matrix/project-shell"
    state.mkdir(parents=True, exist_ok=True, mode=0o700)
    return state


class Skills:
    """The owning host chooses skills. A project's checkout cannot add to the pool."""
    def __init__(self, gateway, state, key, project):
        self.record = state / (key + ".skills")
        self.configured = set(gateway.config.get("projectSkills", {}).get(project, []))
        self.common = gateway.root / "Common/skills"
        self.pool = Path(gateway.config["skillPool"]) if gateway.config.get("skillPool") else None
        self.common_state = Path(gateway.config.get("commonSkillState", state.parent / "skills/common"))
        self.pool_state = gateway.config.get("skillState")
        self.settings = gateway.config.get("skillSettings", {})

    def available(self):
        skills = {}
        for root in (self.pool, self.common):
            if root is None or not root.is_dir() or root.resolve() != root:
                continue
            for folder in directories(root):
                entry = folder / "SKILL.md"
                if (re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", folder.name)
                        and not entry.is_symlink() and entry.is_file()):
                    # A local addition cannot override a packaged skill.
                    skills.setdefault(folder.name, folder)
        return skills

    def names(self):
        return set(self.record.read_text().splitlines()) if self.record.exists() else set()

    def choice(self, name):
        profile = self.settings.get(name, {})
        details = [key + " on" for key in ("adb", "builds") if profile.get(key)]
        details += [f"a+{p['mode']} {p['source']} -> {p['target']}" for p in profile.get("paths", [])]
        details.extend(sorted(profile.get("environment", {})))
        details.extend(profile.get("packages", []))
        return name + ("\t" + ", ".join(details) if details else "")

    def show(self):
        available = self.available()
        saved = self.names() | self.configured
        print("Selected:", ", ".join(sorted(saved)) or "none")
        if self.configured:
            print("From Nix:", ", ".join(sorted(self.configured)))
        print("Available:", ", ".join(sorted(available)) or "none")
        for name in sorted(saved & available.keys() & self.settings.keys()):
            print("Skill defaults:", self.choice(name))
        missing = saved.difference(available)
        if missing:
            print("Unavailable:", ", ".join(sorted(missing)))

    def change(self, action, args, check):
        if args or action not in ("pick", "list", "reset"):
            raise ValueError("Use pm shell skill, pm shell skill list or pm shell skill reset")
        if action == "list":
            return self.show()
        old = self.names()
        selected = set()
        if action == "pick":
            choices = sorted(self.available().keys() - self.configured)
            if not choices and self.configured:
                return self.show()
            if not choices:
                raise ValueError(f"No skills found. Add {self.common}/<name>/SKILL.md")
            command = ["fzf", "--reverse", "--multi", "--sync", "--prompt", "Skills > ",
                       "--header", "Shared edits on this machine · Tab toggles · Enter saves · Esc cancels"]
            marks = [f"pos({i})+select" for i, name in enumerate(choices, 1) if name in old]
            if marks:
                command += ["--bind", "load:" + "+".join(marks) + "+first"]
            result = sp.run(command, input="\n".join(map(self.choice, choices)), text=True, stdout=sp.PIPE)
            if result.returncode in (1, 130):
                return
            result.check_returncode()
            selected = {line.partition("\t")[0] for line in result.stdout.splitlines()}
            if not selected or selected.difference(choices):
                raise ValueError("Invalid skill selection")
        if selected != old:
            if selected:
                check(selected | self.configured)
            with tempfile.NamedTemporaryFile("w", dir=self.record.parent, delete=False) as temp:
                temp.writelines(name + "\n" for name in sorted(selected))
            os.replace(temp.name, self.record)
            print("Stop a running project with pm shell stop, then reopen it to change attached skills.")
        self.show()

    def attachments(self, selected=None):
        if selected is None:
            selected = self.names() | self.configured
        if not selected:
            return {}
        available = self.available()
        result = {}
        for name in sorted(selected):
            if name not in available:
                print(f"pm shell: skipping unavailable skill {name}", file=sys.stderr)
                continue
            folder = available[name]
            directory = self.common_state if folder.parent == self.common else Path(self.pool_state)
            result[name] = (folder, directory / name)
        return result

    def sync(self, session):
        # Also retire links when the last Nix selection has been removed.
        if "syncSkills" not in session.cfg:
            return
        # Only link the mounts chosen by the host. Ignore other files in
        # the sandbox, including manually installed and built-in skills.
        sp.run([*session.command("/bin"), "--no-tty", "--", "bash", "-c",
                session.cfg["syncSkills"], "pm-skills", session.cfg["dataPath"],
                SKILL_DIR, *session.attached_skills], stdin=sp.DEVNULL, check=True, stdout=sys.stderr)


class Packages:
    """Only host commands can select packages, never a file in a checkout."""
    def __init__(self, gateway, project):
        self.config = gateway.config
        self.record = state_dir() / (storage_id(gateway.host, project) + ".packages")
        self.defaults = set(self.config.get("defaultPackages", []))
        self.required = set(self.config.get("requiredPackages", []))
        self.skills = ()

    def selection(self, changes):
        return project_packages(self.config, changes, self.skills)

    def names(self):
        # Keep older lists of additions readable. A leading minus, which
        # cannot be part of a package name, records a removed default.
        return self.record.read_text().splitlines() if self.record.exists() else []

    def show(self):
        changes = set(self.names())
        removed = {name[1:] for name in changes if name.startswith("-")}
        extras = {name for name in changes if not name.startswith("-")} - self.defaults
        inherited = skill_packages(self.config, self.skills) - self.defaults - self.required - removed - extras
        for label, group in (("Required", self.required), ("Default", self.defaults - removed),
                             ("From skills", inherited), ("Added", extras), ("Removed", removed)):
            print(f"{label}: {', '.join(sorted(group)) or 'none'}")

    def image(self, packages):
        return project_image(self.config, packages)

    def ensure_image(self, packages):
        image = self.image(packages)
        if not packages and self.config.get("prepareImage"):
            run("pmc", "limited", self.config["prepareImage"])
        elif packages and sp.run(["docker", "image", "inspect", image],
                                 stdout=sp.DEVNULL, stderr=sp.DEVNULL).returncode:
            run("pmc", "limited", self.config["packageBuilder"], image.split(":")[-1],
                json.dumps(packages))
        return image

    def change(self, action, names):
        if action not in ("add", "remove", "reset", "list") or bool(names) != (action != "list"):
            raise ValueError("Use pm shell package list or package add|remove|reset NAME ...")
        for name in names:
            if not re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_+-]*(?:\.[a-zA-Z0-9_][a-zA-Z0-9_+-]*)*", name):
                raise ValueError(f"Expected a nixpkgs package name: {name}")
            if action == "remove" and name in self.required:
                raise ValueError(f"{name} is required to run the project shell")
        with self.record.with_suffix(".packages.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            old = self.names()
            selected = set(old)
            inherited = self.defaults | skill_packages(self.config, self.skills)
            for name in names:
                selected.discard(name)
                selected.discard("-" + name)
                if action == "add" and name not in self.defaults | self.required:
                    selected.add(name)
                if action == "remove" and name in inherited:
                    selected.add("-" + name)
            new = sorted(selected)
            if new != old:
                self.ensure_image(self.selection(new))
                with tempfile.NamedTemporaryFile("w", dir=self.record.parent, delete=False) as temp:
                    temp.writelines(name + "\n" for name in new)
                os.replace(temp.name, self.record)
                print("Use pm shell stop and reopen the project to apply changes.")
            self.show()


class Gateway:
    def __init__(self, config):
        self.config = config
        self.host = config["gateway"]
        self.root = Path(config["projectRoot"])
        self.cli = ["openshell", "-g", self.host, "--workspace", "default"]

    def pages(self, key, *command, **kwargs):
        token = ""
        while True:
            page = json.loads(output(*self.cli, *command, "-o", "json", "--page-token", token, **kwargs))
            yield from page[key]
            token = page.get("next_page_token")
            if not token:
                return

    def inventory(self):
        return {s["name"]: s for s in self.pages("sandboxes", "sandbox", "list")}

    def prepare_network(self, name):
        # Older images lack the relay rule. OpenShell 0.1.8 accepts tls: skip
        # only in a complete policy file. Copy just the base policy so the
        # gateway continues to own and refresh the attached providers.
        policy = [*self.cli, "policy"]
        base = json.loads(output(*policy, "get", name, "--base", "-o", "json"))
        if base["policy_source"] != "sandbox":
            raise ValueError("A gateway policy controls this sandbox")
        data = base["policy"]
        rules = data.setdefault("network_policies", {})
        desired = self.config["networkRule"]
        if "matrix_network" in rules:
            if not desired.items() <= rules["matrix_network"].items():
                raise ValueError("Existing matrix_network rule differs from the configured proxy")
            return
        rules["matrix_network"] = desired
        with tempfile.NamedTemporaryFile("w", suffix=".yaml") as file:
            json.dump(data, file)
            file.flush()
            run(*policy, "set", name, "--policy", file.name, "--wait")

    def prepare_provider_launchers(self, name):
        # Give older projects the same per-tool proxy exceptions as the
        # current image. Never overwrite an existing launcher in a live shell.
        directory = self.config["providerBin"]
        scripts = self.config["providerLaunchers"]
        command = '''
            set -euC
            mkdir -p "$1"
            cd "$1"
            shift
            while [ "$#" -gt 0 ]; do
                if ! test -e "$1"; then
                    printf '%s' "$2" >"$1"
                    chmod 755 "$1"
                fi
                shift 2
            done
        '''
        run(*self.cli, "sandbox", "exec", "-n", name, "--no-login-shell", "--no-tty",
            "--", "sh", "-c", command, "sh", directory, *[arg for pair in scripts.items() for arg in pair])

    def names(self, inventory, paths):
        owned = {}
        # Old stopped containers keep their writable layers. Only the last
        # selected one may reuse a project's persistent volume.
        retired = set()
        for record in state_dir().glob("*.retired"):
            retired.update(record.read_text().splitlines())
        for name, info in inventory.items():
            key = (info.get("labels") or {}).get("matrix-project")
            if not key:
                continue
            # Leave old stopped sandboxes intact. Their next launch uses
            # the new image and the same persistent data under a new name.
            if (name == key or name in retired) and info["phase"] in ("Stopped", "Completed"):
                continue
            if key in owned:
                raise ValueError(f"Multiple sandboxes share state: {name}, {owned[key]}")
            owned[key] = name
        # A deleted retired name would still be ignored on the next stop.
        # Do not assign that name to a new project environment.
        taken = set(inventory) | retired
        for path in paths:
            name = owned.get(storage_id(self.host, path)) or readable_name(path, taken)
            taken.add(name)
            yield path, name

    def rows(self):
        for row in self.catalog():
            phase = "Restart required" if row.get("restart") else row["phase"]
            yield f"{self.host}\t{phase}\t{row['path']}\t{row['name']}"

    def catalog(self):
        try:
            inventory = self.inventory()
        except sp.CalledProcessError:
            inventory = None
        for path, name in self.names(inventory or {}, workspaces(self.root)):
            info = (inventory or {}).get(name, {})
            phase = "Offline" if inventory is None else info.get("phase", "New")
            row = dict(host=self.host, path=path, phase=phase, name=name, online=False)
            if phase == "Ready":
                session = Session(self, path)
                if session.restart_required(info.get("labels") or {}):
                    row["restart"] = True
                else:
                    try:
                        row["online"] = session.online.read_text() == name
                    except FileNotFoundError:
                        pass
            yield row

    def live(self):
        # Only poll terminal names while someone has the Running view open.
        # Never read pane contents or start a stopped environment for a list.
        def sessions(row):
            if row["phase"] == "Ready" and not row.get("restart"):
                try:
                    listing = output(*self.cli, "sandbox", "exec", "-n", row["name"],
                                     "--no-login-shell", "--no-tty", "--", "tmux",
                                     "list-sessions", "-F", "#{session_name}",
                                     timeout=4, stdin=sp.DEVNULL, stderr=sp.DEVNULL)
                    row["terminals"] = listing.splitlines()
                except (OSError, sp.SubprocessError):
                    row["terminals"] = []
            return row
        with ThreadPoolExecutor(max_workers=4) as pool:
            return list(pool.map(sessions, self.catalog()))

    def health(self):
        """Check only environments already started by the owner on this machine."""
        rows = []
        for row in self.catalog():
            if row["phase"] == "Offline":
                raise ValueError("OpenShell gateway offline")
            if row["online"]:
                rows.append(row)

        def check(row):
            try:
                session = Session(self, row["path"])
                session.name = row["name"]
                return session.health()
            except (OSError, ValueError, sp.SubprocessError):
                return {"name": row["name"], "path": row["path"], "error": True}
        with ThreadPoolExecutor(max_workers=3) as pool:
            return list(pool.map(check, rows))


class Session:
    def __init__(self, gateway, path):
        self.gateway = gateway
        self.cfg = gateway.config
        self.path = workspace(gateway.root, path)
        self.project = gateway.root / self.path
        self.key = storage_id(gateway.host, self.path)
        self.title = f"{gateway.host} / {self.path}"
        self.workdir = "/sandbox/Projects/" + self.path
        self.cwd = "/sandbox/Projects/" + path
        self.state = state_dir()
        self.online = self.state / (self.key + ".online")
        self.packages = Packages(gateway, self.path)
        self.skills = Skills(gateway, self.state, self.key, self.path)
        self.load_settings()
        self.sandbox = [*gateway.cli, "sandbox"]
        self.legacy_provider_bin = None
        self.editors = editors(Path.home())
        self.unit = self.key + "-t3.service"
        self.build_dir = self.state / (self.key + "-builds")

    def load_settings(self, selected=None):
        # Use one snapshot for the image, mounts, policy, T3 and exec sessions.
        self.attached_skills = self.skills.attachments(selected)
        profiles = [self.skills.settings[name] for name in self.attached_skills if name in self.skills.settings]
        self.access = Access(self.state, self.key, self.project, self.workdir, profiles)
        self.packages.skills = self.attached_skills.keys()
        self.selection = self.packages.selection(self.packages.names())
        self.image = self.packages.image(self.selection)

    def check_selection(self, selected):
        previous = self.selection
        self.load_settings(selected)
        if self.attached_skills.keys() != selected:
            raise ValueError("A selected skill is no longer available")
        self.access.validate_paths()
        self.defaults()  # validate skill environment before saving
        if self.selection and self.selection != previous:
            self.packages.ensure_image(self.selection)

    @property
    def network(self):
        return self.access.enabled("network")

    @property
    def adb(self):
        return self.network and self.access.enabled("adb")

    @property
    def builds(self):
        return self.access.enabled("builds")

    @property
    def providers(self):
        packages = self.cfg.get("providerPackages", {})
        return [p for p in self.cfg.get("projectProviders", AGENTS)
                if (self.network or p in AGENTS) and "-" + packages.get(p, p) not in self.selection]

    def defaults(self):
        values = dict(item.split("=", 1) for item in self.cfg["agentEnv"]) | self.editors | {
            "PROJECT_WORKDIR": self.workdir, "PROJECT_LABEL": self.title, "PROJECT_ROOT": self.workdir,
            "CLAUDE_CODE_EFFORT_LEVEL": PROJECT_EFFORT,
        }
        if self.access.enabled("adb"):
            values["ADB_SERVER_SOCKET"] = f"tcp:{ADB_HOST}:{ADB_PORT}"
        # Codex checks VISUAL first. Explicit project settings still win.
        if "-codex" not in self.selection and "-neovim" not in self.selection:
            values["VISUAL"] = "nvim"
        if self.builds:
            values["PROJECT_BUILDS"] = "1"
        return self.access.env(values, self.access.skill_env)

    def environment(self):
        defaults = self.defaults()
        if self.legacy_provider_bin:
            defaults["PATH"] = self.legacy_provider_bin + ":" + defaults["PATH"]
        values = self.access.env(defaults)
        if not self.network:
            for key in self.cfg.get("networkKeys", []):
                if key != "JAVA_TOOL_OPTIONS" or key not in self.access.settings["env"]:
                    values.pop(key, None)
        if not self.adb:
            values.pop("ADB_SERVER_SOCKET", None)
        return values

    def env_args(self, create=False):
        values = self.environment()
        if create:
            # OpenShell strips proxy variables when starting the workload.
            # The image restores only entries explicitly supplied here.
            for key in self.cfg.get("networkKeys", []):
                if key in values and self.network:
                    values["PROJECT_PROXY_" + key] = values[key]
        return [arg for key, value in values.items() for arg in ("--env", f"{key}={value}")]

    def command(self, directory):
        return [*self.sandbox, "exec", "-n", self.name, "--no-login-shell",
                "--workdir", directory, *self.env_args()]

    def configure(self, kind, action, args):
        print(self.title)
        if kind == "package":
            self.packages.change(action, args)
            return
        if kind == "skill":
            self.skills.change(action, args, self.check_selection)
            return
        self.access.change(kind, action, args, self.defaults())
        if kind == "config":
            def status(key):
                enabled = self.access.enabled(key)
                origin = "project" if key in self.access.settings["config"] else (
                    "skill" if key != "network" and enabled else "default")
                return f"{'on' if enabled else 'off'} ({origin})"

            print("network:", status("network") if self.network else "off (Claude and Codex only)")
            adb = status("adb")
            print("adb:", adb if self.network else f"off while network is off, configured {adb}")
            print("builds:", status("builds"),
                  "for device and system builds. Local builds and checks are always available.")
            if action != "list":
                return
            print("\nPackages")
            self.packages.show()
            print("\nSkills")
            self.skills.show()
        if kind in ("config", "path"):
            print("\nHost access")
            self.access.show_paths()
            print("\nPrivate sandbox access")
            print("[required] read/write home /sandbox")
            for mode, paths in self.cfg.get("filesystem", {}).items():
                label = "read only" if mode == "read_only" else "read/write"
                print(f"[required] {label}: {', '.join(paths)}")
        if kind in ("config", "env"):
            print("\nEnvironment")
            fixed = dict(item.split("=", 1) for item in self.cfg.get("imageEnv", []))
            defaults = self.defaults() | fixed
            current = self.environment() | fixed
            for key in sorted(defaults.keys() | current.keys()):
                if key not in current:
                    print(f"[removed] {key} (default {defaults[key]})")
                elif key in self.access.settings["env"]:
                    default = f" (default {defaults[key]})" if key in defaults else ""
                    print(f"[custom] {key}={current[key]}{default}")
                else:
                    status = "required" if managed_env(key) or key == "PATH" else (
                        "skill" if key in self.access.skill_env else "default")
                    print(f"[{status}] {key}={current[key]}")

    @property
    def execute(self):
        return self.command(self.workdir)

    def create(self):
        data = self.key + "-state"
        mounts = [volume(data, self.cfg["dataPath"])]
        mounts.extend(self.access.mounts(self.key, volume, create=True))
        for name, (_, directory) in self.attached_skills.items():
            tag = hashlib.sha256(str(directory).encode()).hexdigest()[:24]
            mounts.append(volume(f"matrix-skill-{tag}", f"{SKILL_DIR}/{name}", directory))
        if self.builds:
            self.build_dir.mkdir(mode=0o700, exist_ok=True)
            mounts.append(volume(self.build_dir.name, BUILD_DIR, self.build_dir, read_only=True))
        shared_memory = "/dev/shm" in self.access.paths
        policy = []
        if not self.network:
            key = "offlineSharedMemoryPolicy" if shared_memory else "offlinePolicy"
            policy = ["--policy", self.cfg[key]]
        elif shared_memory:
            policy = ["--policy", self.cfg["sharedMemoryPolicy"]]
        run("docker", "run", "--rm", "--user", "0", "--network", "none",
            "--entrypoint", "/bin/chown", "-v", data + ":/data",
            self.image, f"{os.getuid()}:1000", "/data")
        providers = []
        for provider in self.providers:
            if provider not in AGENTS and sp.run(
                    [*self.gateway.cli, "provider", "get", provider], stdin=sp.DEVNULL,
                    stdout=sp.DEVNULL, stderr=sp.DEVNULL).returncode:
                print(f"{provider} unavailable. After a vault refresh, run pm shell again from the host.",
                      file=sys.stderr)
                continue
            providers.append(provider)
        run(*self.sandbox, "create", "--name", self.name, "--detach",
            "--from", self.image, "--no-auto-providers", *policy,
            *(arg for provider in providers for arg in ("--provider", provider)),
            "--cpu", self.cfg["cpu"],
            "--label", "matrix-project=" + self.key,
            "--label", "matrix-revision=" + self.revision(providers),
            "--label", "matrix-settings=" + self.settings_id(),
            *self.env_args(create=True),
            "--driver-config-json", json.dumps({"docker": {"mounts": mounts}}),
            "--", "/bin/t3-start", self.port)

    def revision(self, providers=None):
        if providers is None:
            providers = self.providers
        settings = [self.image, providers, self.settings_id()]
        return hashlib.sha256(json.dumps(settings, sort_keys=True).encode()).hexdigest()[:16]

    def settings_id(self):
        # Provider availability and image upgrades can vary independently
        # of the owner's access decisions. Do not reconnect with stale grants.
        settings = [self.selection, *self.access.revision()]
        if self.attached_skills:
            settings.append({name: str(path) for name, (_, path) in self.attached_skills.items()})
        return hashlib.sha256(json.dumps(settings, sort_keys=True).encode()).hexdigest()[:16]

    def restart_required(self, labels):
        applied = labels.get("matrix-settings")
        if applied is None:
            # Pre-settings images granted every project ADB and the SDK.
            return bool("skillSettings" in self.cfg or self.selection or any(self.access.settings.values())
                        or self.attached_skills)
        return applied != self.settings_id()

    def check_settings(self, labels):
        if self.restart_required(labels):
            raise ValueError("This shell still has its previous access. Run pm shell stop "
                             "on the host, then reopen the project.")

    def attached_providers(self):
        return {p["name"] for p in self.gateway.pages(
            "providers", "sandbox", "provider", "list", self.name,
            timeout=10, stdin=sp.DEVNULL, stderr=sp.DEVNULL)}

    def verify_network(self):
        if self.network:
            return
        # A global policy or a manually attached provider can change the
        # sandbox independently of our labels. Check before granting entry.
        base = json.loads(output(*self.gateway.cli, "policy", "get", self.name, "--base", "-o", "json"))
        if (base.get("policy_source") != "sandbox" or base["policy"].get("network_policies")
                or self.attached_providers().difference(self.providers)):
            raise ValueError(f"{self.name} has extra network access. Check its OpenShell policy and providers.")

    def attach_project_providers(self):
        # Older shells and shells created before a vault refresh can lack tool
        # providers. OpenShell adds their policy and sign-in to new exec sessions.
        # Leave the agent providers and any manually attached providers alone.
        tools = [p for p in self.providers if p not in AGENTS]
        if not tools:
            return
        try:
            attached = self.attached_providers()
        except (OSError, sp.SubprocessError, ValueError, KeyError, TypeError):
            print("pm shell: could not check tool sign-ins. Reopen from the host to retry.", file=sys.stderr)
            return
        for provider in tools:
            if provider in attached:
                continue
            try:
                sp.run([*self.sandbox, "provider", "attach", self.name, provider, "--wait", "--timeout", "20"],
                       check=True, timeout=30, stdin=sp.DEVNULL, stdout=sp.DEVNULL, stderr=sp.DEVNULL)
            except (OSError, sp.SubprocessError):
                print(f"pm shell: {provider} is not ready. Check the Matrix vault and reopen from the host.",
                      file=sys.stderr)
                continue
            print(f"pm shell: connected {provider} for new sessions. Already open terminals keep their old settings.",
                  file=sys.stderr)

    def ensure(self, action):
        with (self.state / (self.key + ".lock")).open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            if action != "stop":
                self.load_settings()
                self.access.validate_paths()
                # Older saved host shares could claim the new agent write path.
                for source, share in self.access.paths.items():
                    if Path(share["target"]).is_relative_to(SKILL_DIR):
                        raise ValueError(f"Move the host share for {source} outside {SKILL_DIR} with pm shell path.")
            if action == "pair-running":
                # The browser's inventory may predate a stop. Automatic
                # discovery must never provision or start a sandbox.
                self.name = self.online.read_text()
                info = self.gateway.inventory().get(self.name, {})
                if (info.get("phase") != "Ready" or
                        (info.get("labels") or {}).get("matrix-project") != self.key):
                    raise ValueError("Shell is no longer running")
                self.check_settings(info["labels"])
                self.verify_network()
                self.port = self.active_port()
                self.environment_id = self.read_identity()
                if not self.environment_id:
                    raise ValueError("T3 unavailable")
                self.prepare_builds()
                self.ensure_forward()
                self.issue_pairing("connect")
                return
            if action != "stop":
                self.image = self.packages.ensure_image(self.selection)
                for source, target in self.attached_skills.values():
                    shell_skills.prepare(source, target)
            # Two projects can request the same readable name concurrently.
            with (self.state / "names.lock").open("a") as names:
                fcntl.flock(names, fcntl.LOCK_EX)
                inventory = self.gateway.inventory()
                names_by_path = self.gateway.names(inventory, workspaces(self.gateway.root))
                self.name = next((name for path, name in names_by_path if path == self.path), None)
                if not self.name:
                    raise ValueError(f"Missing project: {self.path}")
                print(f"{self.title}  [{self.name}]", file=sys.stderr)
                phase = inventory.get(self.name, {}).get("phase")
                if action == "stop":
                    self.stop(phase)
                    self.stop_branches(inventory)
                    return
                labels = inventory.get(self.name, {}).get("labels") or {}
                if phase and phase not in ("Stopped", "Completed"):
                    self.check_settings(labels)
                if phase and labels.get("matrix-revision") != self.revision():
                    if phase in ("Stopped", "Completed"):
                        self.access.release(self.key)
                        with (self.state / (self.key + ".retired")).open("a") as retired:
                            retired.write(self.name + "\n")
                        self.name = dict(self.gateway.names(inventory, workspaces(self.gateway.root)))[self.path]
                        phase = None
                    else:
                        print("Shell settings changed. Stop and reopen this shell to update tools, "
                              "mounts and the T3 environment.", file=sys.stderr)
                self.port = allocate_port(self.state, self.key, self.cfg["address"])
                if not phase:
                    self.create()
                elif phase in ("Stopped", "Completed"):
                    self.access.mounts(self.key, volume)
                    run(*self.sandbox, "start", self.name)
                elif phase == "Error":
                    raise ValueError(f"{self.name} is in Error. Run pm shell stop and try again.")
                elif self.name == self.key:
                    print("Reusing the older image. When finished, run pm shell stop and then "
                          "pm shell on the host for the new tools and name.", file=sys.stderr)
            self.wait_ready()
            self.verify_network()
            self.prepare_builds()
            self.legacy_provider_bin = None
            if phase and labels.get("matrix-project") == self.key:
                self.attach_project_providers()
                if (self.network and "networkRule" in self.cfg and "matrix-settings" not in labels
                        and labels.get("matrix-revision") != self.revision()):
                    try:
                        self.gateway.prepare_network(self.name)
                        self.gateway.prepare_provider_launchers(self.name)
                        self.legacy_provider_bin = self.cfg["providerBin"]
                    except (OSError, sp.SubprocessError, ValueError, KeyError) as error:
                        print(f"pm shell: could not update networking for {self.name}: {error}", file=sys.stderr)
            if self.adb:
                self.prepare_adb()
            if self.cfg.get("tmuxConfig") and "-tmux" not in self.selection:
                self.prepare_tmux()
            if "-codex" not in self.selection:
                self.prepare_codex()
            self.instructions()
            # Ordinary pm shell and agents are visible in T3 too.
            self.t3(action)

    def stop_unit(self, unit):
        # A failed service can be in auto-restart. is-active returns false
        # then, but the unit still holds the old sandbox name.
        if output("systemctl", "--user", "show", "-p", "LoadState", "--value", unit) == "loaded":
            run("systemctl", "--user", "stop", unit)

    def ensure_forward(self):
        if sp.run(["systemctl", "--user", "is-active", "--quiet", self.unit]).returncode:
            self.stop_unit(self.unit)
            run("systemd-run", "--user", "--collect", "--unit", self.unit,
                "--property=Restart=on-failure", "--property=RestartSec=5s",
                "--setenv=PATH=" + os.environ["PATH"],
                *self.gateway.cli, "forward", "start", f'{self.cfg["address"]}:{self.port}', self.name)

    def prepare_builds(self):
        if not self.builds:
            return
        # Device and system builds require a verified group. Local jobs can
        # still run inside the project container.
        try:
            self.ensure_builds()
        except (OSError, ValueError, sp.SubprocessError) as error:
            print(f"pm shell: device and system builds unavailable on {self.gateway.host}: {error}", file=sys.stderr)

    def ensure_builds(self):
        # Only the owning host can identify the running container and start
        # the helper. A stopped sandbox may get a new Docker ID on restart.
        name = self.build_dir.name
        unit = name + ".service"
        container = output("docker", "ps", "--no-trunc", "--quiet", "--filter", "volume=" + name)
        if not re.fullmatch("[0-9a-f]{64}", container):
            raise ValueError("Expected one running project container for " + name)
        description = "OpenShell builds for container " + container
        if (not (self.build_dir / "scope.sock").is_socket()
                or sp.run(["systemctl", "--user", "is-active", "--quiet", unit]).returncode
                or output("systemctl", "--user", "show", "-p", "Description", "--value", unit) != description):
            self.stop_unit(unit)
            limits = json.loads(output("docker", "inspect", "--type=container",
                                       "--format", "{{json .HostConfig}}", container))
            # The build group has its own CPU and task accounting. Apply
            # the same ceilings as the project container to all its builds.
            properties = []
            if limits.get("NanoCpus"):
                properties.append(f"--property=CPUQuota={limits['NanoCpus'] / 10_000_000:g}%")
            if (limits.get("PidsLimit") or 0) > 0:
                properties.append(f"--property=TasksMax={limits['PidsLimit']}")
            run("systemd-run", "--user", "--collect", "--unit", unit, "--slice=pmc.slice",
                "--description=" + description, "--property=Type=notify", "--property=Delegate=yes",
                "--property=NoNewPrivileges=yes", *properties, "--working-directory=" + str(self.build_dir),
                self.cfg["buildService"], unit, container)
        # Check the real route through OpenShell before offering it to agents.
        group = self.probe("pmc", "limited", "cat", "/proc/self/cgroup")
        if not group or not group.endswith(f"/pmc.slice/{unit}"):
            raise ValueError(f"Could not verify pmc.slice. Check journalctl --user -u {unit} "
                             "or set pm shell config builds off and restart the shell.")

    def stop(self, phase):
        self.stop_owned(self.key, self.name, phase)

    def stop_owned(self, key, name, phase):
        (self.state / (key + ".online")).unlink(missing_ok=True)
        self.stop_unit(key + "-t3.service")
        if phase and phase not in ("Stopped", "Completed"):
            run(*self.sandbox, "stop", name)
        if (self.state / (key + "-builds")).is_dir():
            self.stop_unit(key + "-builds.service")
        self.access.release(key)

    def stop_branches(self, inventory):
        # Only an explicit project stop should interrupt a pre-upgrade
        # branch terminal. Match the owner's label, never a name prefix.
        old_keys = {storage_id(self.gateway.host, str(branch.relative_to(self.gateway.root)))
                    for group in directories(self.project) if group.name.startswith("branches")
                    for branch in directories(group)}
        for name, info in inventory.items():
            key = (info.get("labels") or {}).get("matrix-project")
            if key in old_keys and (info["phase"] not in ("Stopped", "Completed") or
                                    (self.state / (key + ".online")).exists()):
                print(f"Stopping previous branch shell {name}", file=sys.stderr)
                self.stop_owned(key, name, info["phase"])

    def active_port(self):
        port = int((self.state / (self.key + ".port")).read_text())
        if port not in range(18000, 20000) or self.online.read_text() != self.name:
            raise ValueError("Inactive shell")
        return str(port)

    def probe(self, *args):
        try:
            return output(*self.command("/bin"), "--no-tty", "--", *args,
                          timeout=10, stdin=sp.DEVNULL, stderr=sp.DEVNULL)
        except (OSError, sp.SubprocessError):
            return None

    def read_identity(self):
        descriptor = self.probe("curl", "--noproxy", "*", "-fsS", "--max-time", "3",
                                f"http://127.0.0.1:{self.port}{T3_DESCRIPTOR}")
        return environment_id(descriptor or "")

    def wait_ready(self):
        for _ in range(90):
            self.environment_id = self.read_identity()
            if self.environment_id:
                return
            time.sleep(2)
        raise ValueError(f"T3 did not start in {self.name}. Check openshell logs -g {self.gateway.host} {self.name}")

    def health(self):
        # Never return account details, device serials or command output to
        # the web service or journal.
        self.port = self.active_port()
        identity = self.read_identity()
        if not identity:
            raise ValueError("T3 unavailable")
        # Restore a lost forward after a reboot. A stop clears the online
        # marker under this same lock, so a check cannot undo it.
        with (self.state / (self.key + ".lock")).open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            if self.active_port() != self.port:
                raise ValueError("Inactive shell")
            self.ensure_forward()
        # Health checks run independently of ensure(), including in older
        # images. Ask OpenShell itself for the two authenticated reads.
        direct = ["env", "NO_PROXY=*", "no_proxy=*"]
        github = gitlab = None
        if self.network and "-gh" not in self.selection:
            github = self.probe(*direct, "gh", "api", "--hostname", "github.com", "--silent", "user") is not None
        if self.network and "-glab" not in self.selection:
            gitlab = self.probe(*direct, "glab", "api", "--hostname", self.cfg["gitlabHost"], "--silent", "user") is not None
        devices = self.probe("adb", "devices") if self.adb else None
        android = "unavailable" if self.adb else "off"
        if devices is not None:
            states = [line.split("\t", 1)[1] for line in devices.splitlines() if "\t" in line]
            android = "ready" if "device" in states else "no device" if not states else "not ready"
        return dict(name=self.name, path=self.path, port=int(self.port), environmentId=identity,
                    github=github, gitlab=gitlab, android=android)

    def prepare_adb(self):
        # The host owns USB and the device authorizations. Use its normal adb
        # (including Android Studio's version) and keep its listener local.
        try:
            sp.run(["adb", "-L", f"tcp:localhost:{ADB_PORT}", "start-server"],
                   check=True, stdin=sp.DEVNULL, stdout=sys.stderr, timeout=10)
            # Update existing project sandboxes too. Merge just this rule,
            # leaving the providers and any user-approved rules alone.
            policy = [*self.gateway.cli, "policy"]
            base = json.loads(output(*policy, "get", self.name, "--base", "-o", "json"))
            if "matrix_adb" not in (base["policy"].get("network_policies") or {}):
                run(*policy, "update", self.name, "--rule-name", "matrix_adb",
                    "--binary", "/nix/store/*-android-tools-*/bin/adb",
                    "--binary", "/sandbox/Opt/Android/Sdk/platform-tools/adb",
                    "--add-endpoint", f"{ADB_HOST}:{ADB_PORT}::tcp", "--wait")
        except (OSError, sp.SubprocessError, ValueError) as error:
            print(f"pm shell: ADB unavailable on {self.gateway.host}: {error}", file=sys.stderr)

    def sync_file(self, source, target):
        digest = hashlib.sha256(Path(source).read_bytes()).hexdigest()
        if self.probe("sha256sum", target) == f"{digest}  {target}":
            return False
        run(*self.sandbox, "upload", "--no-git-ignore", self.name, str(source), target)
        return True

    def prepare_tmux(self):
        # Also update existing sandboxes without stopping their tmux servers.
        changed = self.sync_file(self.cfg["tmuxConfig"], TMUX_CONFIG)
        if changed and self.probe("tmux", "has-session") is not None:
            run(*self.command("/bin"), "--no-tty", "--", "tmux", "source-file", TMUX_CONFIG)

    def prepare_codex(self):
        # Older project images have Neovim only.
        if "vim" in self.editors.values() and self.probe("which", "vim") is None:
            self.editors = {k: ("nvim" if v == "vim" else v) for k, v in self.editors.items()}
        preferences = codex_preferences(Path.home())
        # Keep the host's model, but use the project default even on volumes
        # that previously copied a lower effort from the desktop.
        preferences["model_reasoning_effort"] = PROJECT_EFFORT
        if self.cfg.get("codexMerge") and "-python3" not in self.selection:
            data = self.cfg["dataPath"]
            helper = f"{data}/project-codex-merge.pyz"
            self.sync_file(self.cfg["codexMerge"], helper)
            sp.run([*self.command("/bin"), "--no-tty", "--", "python3", "-I", helper,
                    f"{data}/codex/config.toml", "-"], input=json.dumps(preferences).encode(),
                   check=True, stdout=sys.stderr)
        # Also cover plain `codex` in a shell or T3 terminal. Keep this in
        # the sandbox's own CODEX_HOME so older images get the setting too.
        features = [*self.execute, "--no-tty", "--", "codex", "features"]
        try:
            current = output(*features, "list", stdin=sp.DEVNULL)
            if re.search(r"^daemon_auto_start\s+\S+\s+true$", current, re.MULTILINE):
                run(*features, "disable", "daemon_auto_start")
        except sp.CalledProcessError:
            print("pm shell: could not set Codex defaults. Use codex --no-daemon.", file=sys.stderr)

    def instructions(self):
        rules = Path.home() / ".claude/CLAUDE.md"
        if not rules.is_file():
            raise ValueError(f"Missing {rules}")
        # Copy just the instructions. Neither agent needs the host login files.
        data = self.cfg["dataPath"]
        codex_rules = Path.home() / ".codex/AGENTS.md"
        for dest, source in (("claude/CLAUDE.md", rules),
                             ("codex/AGENTS.md", codex_rules if codex_rules.is_file() else rules)):
            run(*self.sandbox, "upload", "--no-git-ignore", self.name, str(source.resolve()), f"{data}/{dest}")
        self.skills.sync(self)
        # Project scripts and Android release notes use these templates. Copy
        # only those files, never mount another project or its secrets.
        if self.project.name != "Common":
            for relative in ("docs/project-scripts.md", "templates/project-script.sh",
                             "templates/project-script.py", "templates/release-X.Y.Z.json"):
                source = self.gateway.root / "Common" / relative
                if source.is_file() and source.resolve() == source:
                    run(*self.sandbox, "upload", "--no-git-ignore", self.name, str(source),
                        "/sandbox/Projects/Common/" + relative)

    def t3(self, action):
        marker = self.state / (self.key + ".registered")
        if not marker.exists():
            added = sp.run([*self.execute, "--no-tty", "--", "t3", "project", "add",
                            self.workdir, "--title", self.title], stdin=sp.DEVNULL,
                           stdout=sp.PIPE, stderr=sp.STDOUT, text=True)
            if added.returncode and "already exists" not in added.stdout.lower():
                raise ValueError(added.stdout)
            marker.touch()
        address = self.cfg["address"]
        self.ensure_forward()
        url = f'http://{self.cfg["dnsName"]}:{self.port}'
        for _ in range(30):
            reply = sp.run(["curl", "--noproxy", "*", "-fsS", "--max-time", "2",
                            f"http://{address}:{self.port}{T3_DESCRIPTOR}"],
                           stdin=sp.DEVNULL, stdout=sp.PIPE, stderr=sp.DEVNULL)
            if reply.returncode == 0 and environment_id(reply.stdout) == self.environment_id:
                break
            time.sleep(1)
        else:
            raise ValueError(f"T3 forward failed. Check systemctl --user status {self.unit}")
        print(self.title, url, file=sys.stderr if action == "connect" else sys.stdout, flush=True)
        self.online.write_text(self.name)
        if action in ("pair", "add", "connect"):
            self.issue_pairing(action)
        else:
            print("Project shells in T3:", self.cfg["t3Web"], file=sys.stderr)

    def issue_pairing(self, action):
        url = f'http://{self.cfg["dnsName"]}:{self.port}'
        issued = output(*self.execute, "--no-tty", "--", "t3", "auth", "pairing", "create",
                        "--base-url", url, "--ttl", "10m", "--json", stdin=sp.DEVNULL)
        link = json.loads(issued)["pairUrl"]
        pairing = pairing_request(self.cfg["t3Web"], link, self.gateway.host)
        if pairing["host"] != url:
            raise ValueError("Unexpected T3 pairing port")
        if action == "connect":
            print(json.dumps(dict(pairing, expectedEnvironmentId=self.environment_id)))
            return
        secrets = self.project / "secrets"
        if secrets.is_symlink():
            raise ValueError("Refusing a symlinked secrets folder")
        secrets.mkdir(mode=0o700, exist_ok=True)
        dest = secrets / (self.gateway.host + "-" + self.name + "-pair.txt")
        with tempfile.NamedTemporaryFile(mode="w", dir=secrets, delete=False) as file:
            file.write(link + "\n")
        os.replace(file.name, dest)
        if action == "add":
            add_environment(self.cfg["t3Web"], link, self.gateway.host, self.path)
        else:
            print(f"One use within 10 minutes. Saved in {dest}\n{link}")

    def enter(self, action, *, resume_last=False):
        # The shared daemon runs a writable copy under CODEX_HOME. Only the
        # packaged Codex may use OpenShell's model provider.
        commands = {"open": ["bash", "-i"], "claude": ["claude"], "codex": ["codex", "--no-daemon"],
                    "resume": ["bash", "-c", '''
                        if compgen -G "$CLAUDE_CONFIG_DIR/projects/*/*.jsonl" >/dev/null; then
                            exec claude --continue
                        fi
                        exec claude
                    ''']}
        if action in commands:
            command = commands[action]
            if action == "codex" and resume_last:
                command += ["resume", "--last"]
            if self.cfg.get("persistentTerminals"):
                label = f"{action}-{time.strftime('%H%M%S')}-{os.getpid()}"
                command = ["tmux", "new-session", "-s", label, "--", *command]
            directory = self.cwd if str(self.project) in self.access.paths else self.workdir
            argv = [*self.command(directory), "--tty", "--", *command]
            shell_clipboard.launch(argv, self.gateway.host, self.name, action, self.cfg.get("sshClipboardClients"))


def remote_sandbox(ssh, path):
    # Look up the owning project's actual name, including collision suffixes.
    project = path.split("/")[0]
    rows = output(*ssh, "matrix-project-shell list", stdin=sp.DEVNULL, timeout=12)
    for line in rows.splitlines()[1:]:
        _, phase, folder, name = line.split("\t")
        if folder == project and phase == "Ready":
            return name
    raise ValueError("Remote shell is not running")


def main(config, argv):
    gateway = Gateway(config)
    groups = {"package": "list", "skill": "pick", "path": "list", "env": "list"}
    parser = argparse.ArgumentParser(prog="pm shell", formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""One shell per project. Run inside a project or select one explicitly with --pick.
Codex and Claude default to max effort. Local builds and checks work with builds off.
Run pm shell codex resume --last to continue the latest conversation in this folder.
Paste an image with Ctrl+V in pm shell codex or Alt+V in pm shell.
Paste a Clipboard Runner image path alone with Ctrl+Shift+V and press Y to send it.
Over SSH, the host needs a configured clipboard desktop and a single client on the tmux pane.
Project settings on the selected host (use --project NAME outside a project)
  pm shell config                            show all defaults and changes
  pm shell config network on|off|reset       off keeps only Claude and Codex model access
  pm shell config adb on|off|reset           allow the host's Android devices when online
  pm shell config builds on|off|reset        allow device and system builds through pmc
  pm shell package add|remove|reset NAME ... pm shell package list
  pm shell skill                             choose skills with packages, variables and host paths
  pm shell skill list|reset                  show skills or clear manual selections
  pm shell path add a+rwx ~/.mozbuild        pm shell path list
  pm shell path a-w ~/.mozbuild              pm shell path remove ~/.mozbuild
  pm shell path add a+r SOURCE /sandbox/DEST
  pm shell path add a+rw /dev/shm            private shared memory
  pm shell env set JAVA_HOME=/sandbox/jdk    pm shell env list
  pm shell env add NAME                      copy a non-secret value from this host
  pm shell env remove|reset NAME             pm shell path reset SOURCE
Select android for Android tools, read-only ~/Opt, builds and ADB. ADB requires networking.
Project settings override skill defaults. Reset an override to follow the selection again.
Skill edits are shared immediately. After changing settings or the selection, run pm shell stop and reopen.
Use OpenShell providers for secrets.""")
    parser.add_argument("action", nargs="?", default="open",
                        choices=("list", "open", "claude", "resume", "codex", "t3", "pair", "add", "stop",
                                 "config", *groups, "catalog", "live", "health", "connect", "pair-running"))
    parser.add_argument("path", nargs="?", help="Directory relative to this machine's projects folder")
    parser.add_argument("values", nargs="*")
    parser.add_argument("--project", help="Project name for host-side settings")
    parser.add_argument("--host", choices=config["projectHosts"])
    parser.add_argument("--pick", action="store_true", help="Choose machine and project")
    parser.add_argument("--last", action="store_true", help="Use with codex resume")
    args = parser.parse_intermixed_args(argv)
    if args.last:
        if args.action != "codex" or args.path != "resume":
            parser.error("Use pm shell codex resume --last [folder]")
        # Without --last, 'resume' can still be a project folder.
        args.path = args.values.pop(0) if args.values else None
    if not args.host:
        args.host = pick(config["projectHosts"], "Machine > ") if args.pick else gateway.host
    settings = args.action == "config" or args.action in groups
    setting = args.path or groups.get(args.action, "list")
    listing = args.action in ("list", "catalog", "live", "health")
    if not settings and (args.project or args.values):
        parser.error("Only config, package, skill, path and env take --project or additional arguments")
    path = args.project if settings else args.path
    if not listing and not path and not args.pick:
        path = current(gateway.root)
        if not path:
            raise ValueError(f"Run pm shell inside a project under {gateway.root}")
        project = workspace(gateway.root, path)
        if settings:
            path = project
    if args.host != gateway.host:
        # Pass a relative selection only. The remote host resolves its own
        # projects root, runs its own gateway and allocates its own T3 port.
        ssh = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", args.host]
        desktop = shell_clipboard.enabled(args.action)
        if not listing and not path:
            rows = output(*ssh, "matrix-project-shell list", stdin=sp.DEVNULL).splitlines()[1:]
            path = pick((row for row in rows if "/" not in row.split("\t")[2]), "Project > ").split("\t")[2]
        if args.action == "add":
            # Run the browser here even if the sandbox is on the other host.
            # Older launchers also print the direct link last for 'pair'.
            command = ["matrix-project-shell", "pair", "--host", args.host, "--", path]
            result = output(*ssh, shlex.join(command), stdin=sp.DEVNULL)
            add_environment(config["t3Web"], result.rpartition("\n")[2], args.host, path.split("/")[0])
            return
        command = ["matrix-project-shell", args.action, "--host", args.host]
        if settings:
            command += ["--project", path, "--", setting, *args.values]
        elif path and not listing:
            if args.last:
                command += ["resume", "--last"]
            command += ["--", path]
        interactive = not listing and args.action not in ("connect", "pair-running")
        tty = "-t" if sys.stdin.isatty() and interactive else "-T"
        remote = ["ssh", tty, *ssh[1:], shlex.join(command)]
        if desktop:
            shell_clipboard.terminal(remote, args.host, lambda: remote_sandbox(ssh, path), args.action)
        os.execvp("ssh", remote)
    if args.action in ("catalog", "live", "health"):
        command = {"catalog": gateway.catalog, "live": gateway.live, "health": gateway.health}
        print(json.dumps(list(command[args.action]())))
        return
    if args.action == "list":
        print("MACHINE\tSTATE\tPROJECT\tSANDBOX")
        print(*gateway.rows(), sep="\n")
        return
    if not path:
        path = pick(workspaces(gateway.root), "Project > ")
    if settings:
        validate(gateway.root, path)
        kind, action, values = args.action, setting, args.values
        if kind == "config" and action in groups:
            kind = action
            action = values.pop(0) if values else groups[kind]
        with (state_dir() / (storage_id(gateway.host, path) + ".lock")).open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            Session(gateway, path).configure(kind, action, values)
        return
    if args.action in ("connect", "pair-running"):
        validate(gateway.root, path)
    session = Session(gateway, path)
    session.ensure(args.action)
    session.enter(args.action, resume_last=args.last)


if __name__ == "__main__":
    for key in ("OPENSHELL_GATEWAY", "OPENSHELL_GATEWAY_ENDPOINT", "OPENSHELL_WORKSPACE",
                "DOCKER_HOST", "DOCKER_CONTEXT"):
        os.environ.pop(key, None)
    try:
        main(json.loads(Path(sys.argv[1]).read_text()), sys.argv[2:])
    except (OSError, ValueError, sp.SubprocessError) as error:
        sys.exit(f"pm shell: {error}")
