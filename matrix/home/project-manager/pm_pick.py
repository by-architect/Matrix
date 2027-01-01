"""Pick a project across pm hosts and open its tmux session on the owner."""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shlex
import socket
import subprocess as sp
import sys


def directories(root):
    return sorted(p for p in root.iterdir()
                  if p.name.isprintable() and not p.name.startswith(".")
                  and not p.is_symlink() and p.is_dir())


def projects(root):
    if root.is_dir():
        for folder in directories(root):
            branches = folder / "branches"
            main = branches / "main"
            if not branches.is_symlink() and not main.is_symlink() and main.is_dir():
                yield folder.name


def ssh(host, *args, tty=False):
    return ["ssh", "-t" if tty else "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5",
            "--", host, shlex.join(["pm", "--pick", *args])]


def remote_projects(host):
    try:
        return sp.check_output(ssh(host, "--list"), stdin=sp.DEVNULL, stderr=sp.DEVNULL,
                               timeout=8, text=True).splitlines()
    except (OSError, sp.SubprocessError):
        print(f"pm --pick: skipping {host}, could not list projects", file=sys.stderr)
        return []


def pick(root, local, hosts):
    rows = {f"{local}\t{name}": (local, name) for name in projects(root)}
    peers = [host for host in hosts if host != local]
    with ThreadPoolExecutor() as pool:
        for host, names in zip(peers, pool.map(remote_projects, peers)):
            for name in names:
                if name.isprintable() and "/" not in name and not name.startswith("."):
                    rows[f"{host}\t{name}"] = (host, name)
    if not rows:
        raise ValueError("No projects with branches/main found")
    result = sp.run(["fzf", "--reverse", "--no-multi", "--prompt", "Project > "],
                    input="\n".join(rows), text=True, stdout=sp.PIPE)
    if result.returncode in (1, 130):
        sys.exit(0)
    result.check_returncode()
    host, name = rows[result.stdout.rstrip("\n")]
    if host != local:
        os.execvp("ssh", ssh(host, "--open", name, tty=True))
    return name


def literal(value):
    # tmux expands formats in names and working directories.
    return str(value).replace("#", "##")


def tmux(*args):
    return sp.check_output(["tmux", *args], text=True).strip()


def create_session(folder, name):
    branches = folder / "branches"
    main = branches / "main"
    checkouts = [("main", main)]
    for group in directories(folder):
        if group.name.startswith("branches"):
            for path in directories(group):
                if path != main:
                    title = path.name if group == branches else f"{group.name}-{path.name}"
                    checkouts.append((title, path))

    session, index = tmux("new-session", "-dP", "-F", "#{session_id} #{window_index}",
                          "-s", literal(name), "-n", "EDITOR", "-c", literal(main),
                          'nvim . || exec "$SHELL"').split()
    if index != "1":
        tmux("set-option", "-t", session, "base-index", "1")
        tmux("move-window", "-s", f"{session}:{index}", "-t", f"{session}:1")
    tmux("new-window", "-d", "-t", session + ":", "-n", "build", "-c", literal(main))
    for title, path in checkouts:
        window = tmux("new-window", "-dP", "-F", "#{window_id}", "-t", session + ":",
                      "-n", literal(title), "-c", literal(path),
                      'pm shell codex resume --last; exec "$SHELL"')
        tmux("split-window", "-dh", "-t", window, "-c", literal(path))
        if path == main:
            tmux("select-window", "-t", window)
    return session


def main(root, local, hosts, args):
    if args == ["--list"]:
        for name in projects(root):
            print(name)
        return
    if not args:
        project = pick(root, local, hosts)
    elif len(args) == 2 and args[0] == "--open":
        project = args[1]
    else:
        raise ValueError("Usage: pm --pick")
    if project not in projects(root):
        raise ValueError("Missing project or branches/main")
    # Match pm clone's session names. An exact lookup avoids prefix matches.
    name = project.replace(".", "_").replace(":", "_")
    target = "=" + name
    if sp.run(["tmux", "has-session", "-t", target], stderr=sp.DEVNULL).returncode:
        target = create_session(root / project, name)
    action = "switch-client" if os.environ.get("TMUX") else "attach-session"
    os.execvp("tmux", ["tmux", action, "-t", target])


if __name__ == "__main__":
    try:
        main(Path(sys.argv[1]), sys.argv[2] or socket.gethostname(), json.loads(sys.argv[3]), sys.argv[4:])
    except (OSError, ValueError, sp.SubprocessError) as error:
        sys.exit(f"pm --pick: {error}")
