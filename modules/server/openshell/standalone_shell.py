"""Start or stop one NixOS-managed sandbox on the local OpenShell gateway."""

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time


def run(*args):
    return subprocess.check_output(args, stdin=subprocess.DEVNULL, text=True)


def digest(data):
    return hashlib.sha256(json.dumps(data, sort_keys=True).encode()).hexdigest()[:24]


def read_spec(file, *, stopping=False):
    # A gateway may start before the first checkout arrives. Both the service
    # and the launcher must hash the same set of mounts. A later change in
    # availability makes the sandbox outdated until the service restarts.
    spec = json.loads(Path(file).read_text())
    paths = []
    for share in spec["paths"]:
        # Stop must also clean up hard links left by optional file shares.
        if share.pop("optional", False) and not stopping:
            try:
                Path(share["source"]).lstat()
            except FileNotFoundError:
                continue
        paths.append(share)
    spec["paths"] = paths
    return spec


def volume_name(name, share):
    return f"matrix-shell-{name}-{digest(share)}"


def mount(name, share):
    source = Path(share["source"])
    if source.resolve(strict=True) != source or not (source.is_file() or source.is_dir()):
        raise ValueError(f"Expected a file or directory without symbolic links at {source}")

    # Only labelled named volumes pass the gateway's admission checks.
    # Give each access mode its own volume, read-only at both layers.
    volume = volume_name(name, share)
    result = dict(type="volume", source=volume, target=share["target"], read_only=share["readOnly"])
    if source.is_file():
        # Never approve an entire parent directory to share one file.
        folder = Path.home() / "shares" / volume
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
        item = folder / "item"
        if not item.exists() or not item.samefile(source):
            item.unlink(missing_ok=True)
            item.hardlink_to(source)
        source = folder
        result["subpath"] = "item"

    options = {"device": str(source), "type": "none", "o": "bind,ro" if share["readOnly"] else "bind"}
    labels = {"openshell.ai/sandbox-attachable": "true",
              "openshell.ai/sandbox-attachable-workspace": "default", "matrix-shell": name}
    run("docker", "volume", "create", "--driver", "local",
        *(arg for k, v in options.items() for arg in ("--opt", f"{k}={v}")),
        *(arg for k, v in labels.items() for arg in ("--label", f"{k}={v}")), volume)
    # Docker silently reuses an existing volume even if its options differ.
    actual = json.loads(run("docker", "volume", "inspect", volume))[0]
    if (actual["Driver"] != "local" or actual["Options"] != options
            or not labels.items() <= (actual["Labels"] or {}).items()):
        raise ValueError(f"Unexpected backing path, permissions or owner of volume {volume}")
    return result


def sandbox_cli(spec):
    return ["openshell", "-g", spec["gateway"], "--workspace", "default", "sandbox"]


def sandboxes(cli):
    # A failed gateway request must never be mistaken for an unused name.
    token = ""
    while True:
        page = json.loads(run(*cli, "list", "-o", "json", "--page-token", token))
        yield from page["sandboxes"]
        token = page.get("next_page_token")
        if not token:
            return


def owned(entry):
    labels = entry.get("labels") or {}
    return labels.get("matrix-shell") == entry["name"] and "matrix-project" not in labels


def matches(spec, entry):
    return entry["labels"].get("matrix-shell-revision") == digest(spec)


def lookup(cli, name):
    for entry in sandboxes(cli):
        if entry["name"] == name:
            if not owned(entry):
                raise ValueError(f"OpenShell name {name} belongs to another sandbox")
            return entry
    return None


def start(cli, entry):
    if entry["phase"] == "Error":
        run(*cli, "stop", entry["name"])
    if entry["phase"] != "Ready":
        run(*cli, "start", entry["name"])


def copy_history(archive, agent, destination):
    """Import only conversation data from docker cp, never links or host settings."""
    folders = {"codex": {"sessions", "archived_sessions", "memories"},
               "claude": {"projects", "file-history", "todos"}}[agent]
    databases = r"(?:state|thread_history|goals|memories(?:_v2)?)_\d+\.sqlite(?:-wal|-shm|-journal)?"
    for item in archive:
        path = Path(item.name)
        if path.parts[:1] != ("." + agent,):
            raise ValueError(f"Unexpected archive root while saving {agent} conversations")
        if not item.isfile() or ".." in path.parts:
            continue
        relative = path.relative_to("." + agent)
        if not relative.parts:
            continue
        index = agent == "codex" and (str(relative) == "session_index.jsonl" or re.fullmatch(databases, str(relative)))
        if relative.parts[0] not in folders and str(relative) != "history.jsonl" and not index:
            continue
        target = destination / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        with archive.extractfile(item) as source, target.open("xb") as output:
            shutil.copyfileobj(source, output)


def import_history(current, agent, destination):
    # A stopped OpenShell workload retains its writable layer. Never restart
    # it or execute its programs to read it, and never import a user share.
    labels = {"sandbox-id": current["id"], "sandbox-name": current["name"], "isolation-role": "sandbox"}
    container = run("docker", "ps", "--all", "--no-trunc", "--quiet",
                    *(arg for k, v in labels.items() for arg in ("--filter", f"label=openshell.ai/{k}={v}"))).strip()
    if not re.fullmatch("[0-9a-f]{64}", container):
        raise ValueError(f"Cannot identify the old {current['name']} container to save conversations")
    home = "/sandbox/." + agent
    mounts = json.loads(run("docker", "inspect", "--format", "{{json .Mounts}}", container)) or []
    if any((m["Destination"] + "/").startswith(home + "/") or (home + "/").startswith(m["Destination"] + "/")
           for m in mounts):
        return
    with tempfile.TemporaryFile(dir=destination.parent) as data:
        cmd = ["docker", "cp", f"{container}:{home}", "-"]
        result = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=data, stderr=subprocess.PIPE, text=True)
        if result.returncode:
            # An agent newly added to an existing shell has no home yet.
            if f"Could not find the file {home} in container" in result.stderr:
                return
            result.check_returncode()
        data.seek(0)
        with tarfile.open(fileobj=data, mode="r|") as archive:
            copy_history(archive, agent, destination)


# Refresh the image's instructions and managed links as the sandbox user.
# Keep installed skills and never follow a link in place of the skills folder.
REFRESH_HOME = """
    src=$1
    dest=$2
    cp -T --remove-destination "$src/$3" "$dest/$3"
    [[ ! -L $dest/skills ]]
    mkdir -p "$dest/skills"
    shopt -s nullglob
    for link in "$dest"/skills/*; do
        if [[ -L $link && $(readlink "$link") == "/sandbox/skills/${link##*/}" ]]; then
            unlink "$link"
        fi
    done
    for link in "$src"/skills/*; do
        ln -sT "$(readlink "$link")" "$dest/skills/${link##*/}"
    done
"""


def agent_mount(spec, current, agent):
    name = spec["name"]
    uid = int(spec["uid"])
    folder = Path.home() / "shells" / name / agent
    if not folder.exists():
        folder.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        # Publish the directory only after a successful copy, so a failed
        # upgrade can retry without deleting the only copy of the history.
        with tempfile.TemporaryDirectory(dir=folder.parent) as temp:
            stage = Path(temp) / agent
            stage.mkdir(mode=0o700)
            if current:
                import_history(current, agent, stage)
            for root, _, files in os.walk(stage):
                os.chown(root, uid, 1000)
                for file in files:
                    os.chown(Path(root) / file, uid, 1000)
            stage.rename(folder)
    elif not folder.is_dir() or folder.is_symlink() or folder.stat().st_uid != uid:
        raise ValueError(f"Unexpected owner or path for {name}'s {agent} home")
    target = "/sandbox/." + agent
    volume = mount(name, dict(source=str(folder), target=target, readOnly=False))
    if not current or not matches(spec, current):
        run("docker", "run", "--rm", "--network", "none", "--entrypoint", "/bin/bash",
            "-v", volume["source"] + ":/data", spec["image"], "-ec", REFRESH_HOME,
            "refresh-home", target, "/data", "AGENTS.md" if agent == "codex" else "CLAUDE.md")
    return volume


def manage(spec, action):
    name = spec["name"]
    cli = sandbox_cli(spec)
    current = lookup(cli, name)
    if action == "stop":
        if current and current["phase"] != "Stopped":
            run(*cli, "stop", name)
        # Do not retain a second link to a file after its share is removed.
        for share in spec["paths"]:
            (Path.home() / "shares" / volume_name(name, share) / "item").unlink(missing_ok=True)
        return
    if action != "start":
        raise ValueError(f"Unknown sandbox action: {action}")

    mounts = [mount(name, share) for share in spec["paths"]]
    agents = spec.get("agentHomes", [])
    if agents and current and not matches(spec, current) and current["phase"] != "Stopped":
        run(*cli, "stop", name)
    mounts.extend(agent_mount(spec, current, agent) for agent in agents)
    if current and matches(spec, current):
        start(cli, current)
        return

    if current:
        # Docker cannot update an OpenShell workload in place. Only
        # replace our own sandbox, and wait for asynchronous deletion.
        run(*cli, "delete", name)
        for _ in range(60):
            if not lookup(cli, name):
                break
            time.sleep(2)
        else:
            raise TimeoutError(f"OpenShell did not release {name}")

    args = [*cli, "create", "--name", name, "--detach", "--no-auto-providers",
            "--from", spec["image"], "--policy", spec["policy"],
            "--label", f"matrix-shell={name}", "--label", f"matrix-shell-revision={digest(spec)}"]
    for key, value in spec["environment"].items():
        args.extend(["--env", f"{key}={value}"])
    for provider in spec["providers"]:
        args.extend(["--provider", provider])
    if mounts:
        args.extend(["--driver-config-json", json.dumps({"docker": {"mounts": mounts}})])
    if spec["command"]:
        args.extend(["--", *spec["command"]])
    run(*args)


if __name__ == "__main__":
    manage(read_spec(sys.argv[1], stopping=sys.argv[2] == "stop"), sys.argv[2])
