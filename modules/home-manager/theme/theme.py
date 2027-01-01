"""Render one user profile into the files registered by Home Manager."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile


BUILTINS = Path(__file__).parent / "profiles"
ROOT = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "matrix/theme"
CUSTOM = ROOT / "profiles"
CURRENT = ROOT / "current"
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}")
TOKEN = re.compile(r"@(ui\.\w+|ansi\.\w+|fontSize|prompt|palette)(:hex)?@")
DARK = json.loads((BUILTINS / "dark.json").read_text())


def check_name(name):
    if not NAME.fullmatch(name):
        raise ValueError("Use 1–64 letters, digits, underscores or hyphens. Start with a letter or digit.")
    return name


def profiles(directory):
    return {p.stem for p in directory.glob("*.json") if NAME.fullmatch(p.stem) and p.is_file()}


def read_json(path):
    try:
        return json.loads(path.read_text())
    except json.JSONDecodeError as error:
        raise ValueError(f"{path.name} contains invalid JSON on line {error.lineno}: {error.msg}") from error


def merge(base, changes):
    """Accept data only. Values can appear in a shell prompt or tmux command."""
    if not isinstance(changes, dict):
        raise ValueError("Expected a JSON object")
    result = base.copy()
    for field, value in changes.items():
        if field in ("ui", "ansi"):
            if not isinstance(value, dict):
                raise ValueError(f"{field} must contain named colors")
            for key, color in value.items():
                if key not in DARK[field]:
                    raise ValueError(f"Unknown color {field}.{key}")
                if not isinstance(color, str) or not re.fullmatch(r"#[0-9a-fA-F]{6}", color):
                    raise ValueError(f"Use #RRGGBB for {field}.{key}")
            result[field] = base[field] | value
        elif field == "fontSize":
            if type(value) is not int or not 6 <= value <= 72:
                raise ValueError("fontSize must be a whole number from 6 to 72")
            result[field] = value
        elif field == "prompt" and value in ("strug", "compact", "minimal"):
            result[field] = value
        else:
            raise ValueError(f"Unknown setting or invalid value for {field}")
    return result


def validate(data):
    if not isinstance(data, dict) or not isinstance(data.get("modules", {}), dict):
        raise ValueError("The profile and its modules must be JSON objects")
    changes = data.copy()
    modules = changes.pop("modules", {})
    result = merge(DARK, changes)
    for module, overrides in modules.items():
        check_name(module)
        merge(result, overrides)
    result["modules"] = modules
    return result


def load(name):
    filename = check_name(name) + ".json"
    for directory in (CUSTOM, BUILTINS):
        path = directory / filename
        if path.is_file():
            return validate(read_json(path))
    raise ValueError(f"Unknown theme {name}. Run matrix theme list.")


def current():
    # The snapshot describes what apps see, even during a manual profile edit.
    path = CURRENT / "theme.json"
    if not path.is_file():
        return "dark", DARK
    data = read_json(path)
    if not isinstance(data, dict) or not isinstance(data.get("name"), str):
        raise ValueError("Invalid current theme")
    return check_name(data.pop("name")), validate(data)


def render(template, name, profile, module):
    palette = merge(profile, profile["modules"].get(module, {}))
    del palette["modules"]

    def replace(match):
        key = match[1]
        if key == "palette":
            return json.dumps({"name": name, **palette})
        if "." not in key:
            return str(palette[key])
        group, color = key.split(".")
        if color not in palette[group]:
            raise ValueError(f"Unknown template color {key} in {module}")
        value = palette[group][color]
        return value[1:] if match[2] else value

    return TOKEN.sub(replace, template)


def reload_apps():
    # Source just the colors, leaving plugins, key bindings and sessions alone.
    if (CURRENT / "tmux.conf").exists() and shutil.which("tmux"):
        try:
            tmux = ["tmux", "-N"]
            probe = subprocess.run(tmux + ["display-message", "-p", "#{pid}"],
                                   capture_output=True, timeout=2)
            if probe.returncode == 0 and probe.stdout.strip():
                command = tmux + ["source-file", CURRENT / "tmux.conf"]
                if (CURRENT / "zsh.zsh").exists():
                    # The same private FIFOs Alt+0 uses. Busy shells read on
                    # return to ZLE, without any input sent into their panes.
                    command += [";", "run-shell", "-b",
                                'for p in "${TMUX%,*}".zsh-*; do [ -p "$p" ] && echo theme 1<>"$p"; done; :']
                subprocess.run(command, check=True, timeout=3, stdout=sys.stderr)
        except (OSError, subprocess.SubprocessError) as error:
            print(f"Theme saved. tmux could not reload: {error}", file=sys.stderr)

    # Never signal a Ghostty version that has no reload handler. An absent
    # client is normal, and remote set-theme only talks to existing players.
    for filename, command in [
        ("ghostty.conf", ["pkill", "--signal", "USR2", "--require-handler",
                          "--euid", str(os.geteuid()), "--exact", "ghostty"]),
        ("rmpc.ron", ["rmpc", "remote", "set-theme", str(CURRENT / "rmpc.ron")]),
    ]:
        if (CURRENT / filename).exists() and shutil.which(command[0]):
            try:
                subprocess.run(command, timeout=2, capture_output=True)
            except (OSError, subprocess.TimeoutExpired) as error:
                print(f"Theme saved. Could not reload {filename}: {error}", file=sys.stderr)


def apply(name, profile, *, activate=False, save_profile=False):
    registry = ROOT / "templates.json"
    templates = read_json(registry) if registry.is_file() else {}
    if not isinstance(templates, dict):
        raise ValueError("Invalid theme template registry")
    if CURRENT.exists() and not CURRENT.is_symlink():
        raise ValueError(f"Cannot switch themes because {CURRENT} is not a link")
    previous = os.readlink(CURRENT) if CURRENT.is_symlink() else ""
    # The system monitor can also run on machines without Home Manager.
    files = {"theme.json": json.dumps({"name": name, **profile}, indent=2),
             "monitor.json": render("@palette@", name, profile, "monitor")}
    for filename, source in templates.items():
        module = filename.partition(".")[0]
        if (not NAME.fullmatch(module) or not re.fullmatch(r"[\w-]+(?:\.[\w-]+)+", filename)
                or filename in files or not isinstance(source, str)):
            raise ValueError(f"Invalid theme template {filename}")
        files[filename] = render(Path(source).read_text(), name, profile, module)

    # A single rename publishes all files, including the QuickShell snapshot.
    folder = Path(tempfile.mkdtemp(prefix=".generation-", dir=ROOT))
    try:
        for filename, content in files.items():
            (folder / filename).write_text(content + "\n")
        link = folder / ".link"
        link.symlink_to(folder.name)
        if save_profile:
            save(name, profile)
        link.replace(CURRENT)
    except BaseException:
        if not CURRENT.is_symlink() or os.readlink(CURRENT) != folder.name:
            shutil.rmtree(folder)
        raise
    if re.fullmatch(r"\.generation-[a-z0-9_]+", previous):
        shutil.rmtree(ROOT / previous, ignore_errors=True)
    if not activate:
        reload_apps()


def pick(names, title):
    if not names:
        raise ValueError("No matching profiles")
    result = subprocess.run(["fzf", "--no-multi", "--prompt", title + " > "],
                            input="\n".join(sorted(names)) + "\n", text=True, stdout=subprocess.PIPE)
    if result.returncode in (1, 130):
        sys.exit(0)
    selected = result.stdout.strip()
    if result.returncode or selected not in names:
        raise ValueError("Theme picker failed")
    return selected


def edit(profile):
    editor = shlex.split(os.environ.get("VISUAL") or os.environ.get("EDITOR") or "vim")
    if not editor:
        raise ValueError("Set VISUAL or EDITOR to an editor")
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "theme.json"
        path.write_text(json.dumps(profile, indent=2) + "\n")
        subprocess.run([*editor, path], check=True)
        return validate(read_json(path))


def save(name, profile):
    CUSTOM.mkdir(mode=0o700, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=CUSTOM) as tmp:
        draft = Path(tmp) / "theme.json"
        draft.write_text(json.dumps(profile, indent=2) + "\n")
        draft.replace(CUSTOM / (name + ".json"))


def main():
    parser = argparse.ArgumentParser(prog="matrix theme", allow_abbrev=False)
    parser.add_argument("action", nargs="?", choices=["apply", "list", "current", "add", "edit", "remove", "activate"])
    parser.add_argument("name", nargs="?")
    parser.add_argument("--from", dest="base", metavar="THEME")
    parser.add_argument("--pick", action="store_true")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_intermixed_args()
    action = args.action or ("apply" if args.pick else "current")
    if args.base is not None and (action != "add" or args.pick):
        parser.error("Use --from with add instead of --pick")
    if args.name and (action in ("current", "list", "activate") or args.pick and action != "add"):
        parser.error("Unexpected theme name")
    if args.pick and action in ("current", "activate"):
        parser.error(f"{action} does not take --pick")
    if args.json and action == "activate":
        parser.error("activate does not take --json")

    def output(data, message):
        print(json.dumps(data) if args.json else message)

    active, snapshot = current()
    if action == "current":
        return output({"name": active, **snapshot}, active)

    custom = profiles(CUSTOM)
    names = profiles(BUILTINS) | custom
    name = check_name(args.name) if args.name is not None else None
    if action == "list" and not args.pick:
        lines = [("* " if item == active else "  ") + item for item in sorted(names)]
        return output({"current": active, "themes": sorted(names)}, "\n".join(lines))
    if action == "add":
        if not name and args.pick and sys.stdin.isatty():
            print("New theme name: ", end="", file=sys.stderr, flush=True)
            name = check_name(input().strip())
        if not name:
            parser.error("add needs a new theme name")
        base = pick(names, "Copy theme") if args.pick else args.base
        profile = load(base) if base is not None else snapshot
    elif action != "activate":
        if args.pick or (action == "apply" and not name):
            choices = custom - {active} if action == "remove" else names
            name = pick(choices, action.capitalize() + " theme")
        if action == "list":
            return output({"name": name}, name)
        if action == "edit":
            name = name or active
            original = load(name)
            profile = edit(original)
            if profile == original:
                return output({"name": name, "action": "unchanged"}, f"No changes to {name}")
        if not name:
            parser.error(f"{action} needs a theme name or --pick")

    # Never hold the lock while an editor or menu waits for input.
    ROOT.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (ROOT / ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        active, snapshot = current()
        if action == "activate":
            try:
                profile = load(active)
            except (ValueError, OSError) as error:
                print(f"Keeping the last applied theme: {error}", file=sys.stderr)
                profile = snapshot
            return apply(active, profile, activate=True)
        if action == "apply":
            apply(name, load(name))
            message = f"Applied {name}"
        elif action == "remove":
            if name == active:
                raise ValueError("Apply another theme before removing the current one")
            target = CUSTOM / (name + ".json")
            if not target.is_file():
                raise ValueError(f"No personal theme or override named {name}")
            target.unlink()
            message = f"Restored built-in {name}" if name in profiles(BUILTINS) else f"Removed {name}"
        else:
            if action == "add" and name in profiles(CUSTOM) | profiles(BUILTINS):
                raise ValueError(f"Theme {name} already exists")
            if action == "edit" and load(name) != original:
                raise ValueError(f"Theme {name} changed while editing. Reopen it to avoid losing changes.")
            if name == active:
                apply(name, profile, save_profile=True)
            else:
                save(name, profile)
            message = f"Saved {name}"
        output({"name": name, "action": action}, message)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError, EOFError) as error:
        sys.exit(f"matrix theme: {error}")
    except KeyboardInterrupt:
        sys.exit(130)
