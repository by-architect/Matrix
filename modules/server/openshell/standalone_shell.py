"""Start or stop one NixOS-managed sandbox on the local OpenShell gateway."""

import hashlib
import json
from pathlib import Path
import subprocess
import sys
import time


def run(*args):
    return subprocess.check_output(args, stdin=subprocess.DEVNULL, text=True)


def digest(data):
    return hashlib.sha256(json.dumps(data, sort_keys=True).encode()).hexdigest()[:24]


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
    manage(json.loads(Path(sys.argv[1]).read_text()), sys.argv[2])
