"""Inspect and use the local sandboxes declared in services.openshell.shells."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

from codex_preferences import codex_preferences
import shell_clipboard
import standalone_shell as shell


def status(spec, current):
    if not current:
        return "Missing"
    if not shell.owned(current):
        return "Name in use"
    if not shell.matches(spec, current):
        return "Outdated"
    return current["phase"]


def show_status(specs):
    if not specs:
        print("No shells configured in services.openshell.shells.")
        return
    cli = shell.sandbox_cli(next(iter(specs.values())))
    live = {entry["name"]: entry for entry in shell.sandboxes(cli) if entry["name"] in specs}
    print(f"{'NAME':20} STATUS")
    for name, spec in specs.items():
        print(f"{name:20} {status(spec, live.get(name))}")


def choose(names):
    if not names:
        raise ValueError("No shells configured in services.openshell.shells.")
    result = subprocess.run(["fzf", "--reverse", "--prompt", "Shell > "],
                            input="\n".join(names), text=True, stdout=subprocess.PIPE)
    if result.returncode:
        sys.exit(result.returncode)
    name = result.stdout.rstrip("\n")
    if name not in names:
        raise ValueError("Choose a listed shell.")
    return name


def config_directory(spec, path):
    """Translate a host directory through the existing Matrix mounts only."""
    directory = Path.cwd() if path is None else Path(path)
    if directory.parts[:1] == ("~",):
        directory = directory.expanduser()
    project = Path("Matrix")
    project_target = Path("/sandbox/Projects") / project
    for share in spec["paths"]:
        target = Path(share["target"])
        if target not in (project_target, Path("/sandbox/Matrix")):
            continue
        source = Path(share["source"])
        if target == project_target and directory.is_relative_to(project):
            # Like pm shell, accept a project-relative selection from any folder.
            folder = source / directory.relative_to(project)
        elif directory.is_relative_to(source):
            folder = directory
        else:
            continue
        if (".." in folder.parts or not str(folder).isprintable()
                or not folder.is_dir() or folder.resolve() != folder):
            raise ValueError(f"Missing or unsafe Matrix directory: {folder}")
        return str(target / folder.relative_to(source))
    if path is not None:
        raise ValueError("Choose a directory in the Matrix project or the host's read-only ~/Matrix.")
    # Diagnostics are available from any folder, including on hosts without a checkout.
    return "/sandbox"


def session(spec, action, command, clients=None, directory="/sandbox"):
    name = spec["name"]
    cli = shell.sandbox_cli(spec)
    current = shell.lookup(cli, name)
    if not current or not shell.matches(spec, current):
        if current and name == "config":
            raise ValueError("config is out of date. After creating the Matrix project folder or changing "
                             "shares, save your work and run sudo systemctl restart matrix-openshell-shell-config "
                             "on the host. Files outside shared folders may be lost.")
        raise ValueError(f"{name} is missing or out of date. Check systemctl status matrix-openshell-shell-{name}.")
    if action == "stop":
        if current["phase"] != "Stopped":
            shell.run(*cli, "stop", name)
        return
    # The system service alone creates or replaces sandboxes and host shares.
    shell.start(cli, current)
    if action == "start":
        return
    args = [*cli, "exec", "-n", name, "--no-login-shell", "--workdir", directory]
    for key, value in spec["environment"].items():
        args.extend(["--env", f"{key}={value}"])
    if spec.get("syncCodex"):
        preferences = codex_preferences(Path.home())
        if preferences:
            # Use a separate call so a direct command still gets its original
            # arguments, standard input and terminal. No host file is mounted.
            result = subprocess.run([*args, "--no-tty", "--", "/etc/openshell/merge-codex"],
                                    input=json.dumps(preferences).encode(), stdout=sys.stderr)
            if result.returncode:
                print("matrix shell: could not refresh Codex preferences, using sandbox settings.", file=sys.stderr)
    if action == "open" or (sys.stdin.isatty() and sys.stdout.isatty()):
        args.append("--tty")
    if action == "open":
        command = [spec["environment"].get("SHELL", "/bin/bash"), "-i"]
    elif Path(command[0]).name == "codex":
        action = "codex"
    # Use the entry process, even when Codex runs commands in short-lived
    # child shells. Recording the owner starts no guest or background task.
    if name == "config" and any(p["target"] == "/sandbox/.matrix-test" for p in spec["paths"]):
        command = ["/bin/bash", "-c", 'export MATRIX_TEST_OWNER=$$; exec "$@"', "matrix-test-owner", *command]
    shell_clipboard.launch([*args, "--", *command], spec["gateway"], name, action, clients)


def main(registry, argv):
    parser = argparse.ArgumentParser(prog="matrix shell",
        description="Use local OpenShell sandboxes. Edit services.openshell.shells in Nix to change settings.",
        epilog="Use matrix shell NAME [COMMAND ...] or pm shell NAME [COMMAND ...] on the host. "
               "Reopen a saved conversation with matrix shell NAME codex resume or matrix shell NAME claude --resume. "
               "Paste with Ctrl+V in matrix shell NAME codex or Alt+V inside matrix shell NAME. "
               "Paste a Clipboard Runner image path alone with Ctrl+Shift+V and press Y to send it. "
               "Over SSH, use Ctrl+Shift+V for text and a configured desktop for images. "
               "Copy a Codex reply with Alt+Y or /copy.")
    parser.add_argument("--pick", nargs=argparse.REMAINDER, metavar="COMMAND",
                        help="Choose a local shell to open or run a command in")
    actions = parser.add_subparsers(dest="action", title="commands", metavar="COMMAND")
    actions.add_parser("list", help="Show configured shells and their current status")
    actions.add_parser("status", help="Check one shell or all shells").add_argument("name", nargs="?")
    actions.add_parser("open", help="Open an interactive shell").add_argument("name", nargs="?")
    for action in ("start", "stop"):
        actions.add_parser(action, help=f"{action.capitalize()} an existing shell").add_argument("name")
    run = actions.add_parser("exec", help="Run a command in a shell")
    run.add_argument("name")
    run.add_argument("command", nargs=argparse.REMAINDER)
    if "config" in registry:
        config = actions.add_parser("config",
            help="Open the Matrix project, run a command, or show settings for a named shell",
            description="Open the current folder in the Matrix project or run a command there. "
                        "Use system-helper hosts inside for read-only diagnostics. "
                        "A single shell name or --pick shows that shell's settings.")
        config.add_argument("--path", help="Absolute host directory or a path under Projects such as Matrix or Matrix/assets")
        config.add_argument("command", nargs=argparse.REMAINDER, metavar="COMMAND")
    else:
        actions.add_parser("config", help="Show the effective Nix settings").add_argument("name")
    for action, field in (("package", "packages"), ("path", "paths"), ("env", "environment"),
                          ("provider", "providers")):
        view = actions.add_parser(action, aliases=[field], help=f"Show {field}")
        view.add_argument("listing", nargs="?", choices=["list"])
        view.add_argument("name")
        view.set_defaults(field=field)

    # Stop parsing at the shell name. Everything else belongs to the program.
    if argv and argv[0] in registry and argv[0] not in actions.choices:
        argv = ["open", argv[0]] if len(argv) == 1 else ["exec", argv[0], "--", *argv[1:]]
    elif len(argv) > 1 and argv[0] in actions.choices and argv[0] != "list":
        # Views allow an optional "list" before the name.
        view = actions.choices[argv[0]].get_default("field")
        index = 2 if view and argv[1] == "list" else 1
        if len(argv) > index and argv[index] == "--pick":
            argv = [*argv[:index], choose(registry), *argv[index + 1:]]
    args = parser.parse_args(argv)
    action = args.action or ("open" if sys.stdin.isatty() else "list")
    name = getattr(args, "name", None)
    if action == "config" and "config" in registry:
        # Preserve the existing offline view, including 'config --pick'.
        if args.path is None and len(args.command) == 1 and args.command[0] in registry:
            name = args.command[0]
        else:
            name = "config"
            if args.command[:1] == ["--"]:
                args.command = args.command[1:]
            action = "exec" if args.command else "open"
    elif args.pick is not None:
        action = "exec" if args.pick else "open"
        name = choose(registry)
        args.command = args.pick
    elif action == "open" and not name:
        name = choose(registry)
    if name is not None and name not in registry:
        parser.error(f"Unknown shell {name!r}. See matrix shell list.")
    if action == "exec" and not args.command:
        run.error("Specify a command after the shell name.")

    def read(key):
        return shell.read_spec(registry[key]["spec"])

    if action in ("list", "status"):
        return show_status({key: read(key) for key in ([name] if name else registry)})
    spec = read(name)
    if action == "config" or hasattr(args, "field"):
        settings = {key: spec[key] for key in ("name", "gateway", "environment", "paths", "providers", "command")}
        settings.update(packages=registry[name]["packages"], network=registry[name]["network"],
                        skills=registry[name].get("skills", []))
        if registry[name].get("tcp"):
            settings["tcp"] = registry[name]["tcp"]
        print(json.dumps(settings if action == "config" else settings[args.field], indent=2))
        return
    directory = "/sandbox"
    if name == "config" and action in ("open", "exec"):
        directory = config_directory(spec, getattr(args, "path", None))
    session(spec, action, getattr(args, "command", None), registry[name].get("sshClipboardClients"), directory)


if __name__ == "__main__":
    try:
        main(json.loads(Path(sys.argv[1]).read_text()), sys.argv[2:])
    except (EOFError, KeyboardInterrupt):
        sys.exit(130)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f"matrix shell: {exc}")
