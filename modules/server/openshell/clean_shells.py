"""Review retired Matrix environments on this machine's OpenShell gateway."""

import argparse
import fcntl
import json
from pathlib import Path
import re
import subprocess
import sys

import standalone_shell as shell


def candidates(cli, protected, state):
    # Use the same retirement records as pm shell. Stopped alone does not
    # mean obsolete. Never interpolate an arbitrary gateway label into a path.
    result = {}
    for entry in shell.sandboxes(cli):
        name = entry["name"]
        if (name in protected or not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,18}", name)
                or entry["phase"] not in ("Stopped", "Completed") or not entry.get("id")):
            continue
        labels = entry.get("labels") or {}
        if shell.owned(entry):
            reason = "removed from shell settings"
        else:
            key = labels.get("matrix-project", "")
            if "matrix-shell" in labels or not re.fullmatch(r"pm-[a-z0-9]{1,6}-[a-f0-9]{9}", key):
                continue
            online = state / (key + ".online")
            if online.exists() and online.read_text().strip() == name:
                continue
            record = state / (key + ".retired")
            if name != key and (not record.exists() or name not in record.read_text().splitlines()):
                continue
            reason = "retired project " + key
        result[name] = (entry["id"], entry["phase"], reason)
    return result


def review(gateway, protected, dry_run):
    cli = shell.sandbox_cli({"gateway": gateway})
    state = Path.home() / ".local/state/matrix/project-shell"
    offered = candidates(cli, protected, state)
    if not offered:
        print(f"No obsolete OpenShell environments on {gateway}.")
        return
    print(f"Obsolete OpenShell environments on {gateway}")
    for name, (_, phase, reason) in sorted(offered.items()):
        print(f"  {name:20} {phase:10} {reason}")
    if dry_run:
        return
    if not (sys.stdin.isatty() and sys.stdout.isatty()):
        raise ValueError("Select environments in an interactive terminal. Use --dry-run to list them.")
    selected = input("Enter names separated by spaces, or press Enter to cancel: ").split()
    if not selected:
        return
    if len(set(selected)) != len(selected) or not set(selected).issubset(offered):
        raise ValueError("Choose only listed names, once each. Nothing was deleted.")
    print("Deleting these environments permanently removes their private files. Shared volumes stay intact.")
    if input(f"Type delete to remove {', '.join(selected)}: ") != "delete":
        print("Cancelled.")
        return

    # Serialize against pm shell start/stop. Recheck identity and eligibility
    # after the prompt, since the gateway deletes by name, not by ID.
    state.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (state / "names.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        for name in selected:
            if candidates(cli, protected, state).get(name) != offered[name]:
                raise ValueError(f"{name} changed during review. Skipping it and any remaining selections.")
            print(shell.run(*cli, "delete", name).strip())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(prog="matrix clean --openshell", description=__doc__)
    parser.add_argument("gateway")
    parser.add_argument("protected", type=json.loads)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    try:
        review(args.gateway, args.protected, args.dry_run)
    except (EOFError, KeyboardInterrupt):
        sys.exit(130)
    except (OSError, KeyError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"OpenShell cleanup failed: {error}")
