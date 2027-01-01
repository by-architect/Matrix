#!/usr/bin/env python3
"""Run once on the desktop with both browsers closed. See README.md, Zen.

Run again to resume. Never copy a session or sign in on the user's behalf.
"""

import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys


def browsers_closed():
    result = subprocess.run([
        "pgrep", "-u", str(os.getuid()), "-x",
        "zen|zen-bin|zen-beta|zen-beta-bin|qutebrowser|matrix-zen-sync",
    ], stdout=subprocess.DEVNULL)
    # A Python launcher can leave the process name set to python3.
    qute = subprocess.run([
        "pgrep", "-u", str(os.getuid()), "-f",
        r"(^|/)(qutebrowser|zensync\.py)( |$)",
    ], stdout=subprocess.DEVNULL)
    if result.returncode != 1 or qute.returncode != 1:
        sys.exit("Close Zen and qutebrowser before running this command.")


def prepare(home, config, data, cache, state):
    # Each rename stays on the same filesystem. A marker per directory
    # distinguishes a completed step from an interruption after the rename.
    sources = {
        "qute": data / "qutebrowser/zen-sync",
        "cache": cache / "zen",
        "xdg-profile": config / "zen",
        "profile": home / ".zen",
    }
    pending = []
    for name, path in sources.items():
        done = state / name
        backup = path.with_name(path.name + ".before-cloud")
        if done.exists():
            continue
        if os.path.lexists(path):
            if os.path.lexists(backup) or path.is_symlink() or not path.is_dir():
                sys.exit(f"Cannot safely set aside {path}. Check it and {backup}.")
        pending.append((path, backup, done))
    state.mkdir(mode=0o700, parents=True, exist_ok=True)
    for path, backup, done in pending:
        if path.exists():
            path.rename(backup)
            print(f"Saved {backup}")
        done.touch()


def shortcuts():
    # The installed command may predate XDG support on a recovery run.
    helper = Path(__file__).resolve().parents[1] / "modules/home-manager/apps/zen/shortcuts.py"
    return subprocess.run([sys.executable, "-I", helper]).returncode


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--shortcuts-only", action="store_true",
                      help="Apply keys to the existing profile without launching Zen or moving data")
    mode.add_argument("--fresh-xdg", action="store_true",
                      help="Set aside the XDG profile missed by an older run and start fresh")
    args = parser.parse_args()
    if args.shortcuts_only:
        return shortcuts()
    home = Path.home()
    config = Path(os.environ.get("XDG_CONFIG_HOME") or home / ".config")
    data = Path(os.environ.get("XDG_DATA_HOME") or home / ".local/share")
    cache = Path(os.environ.get("XDG_CACHE_HOME") or home / ".cache")
    state = Path(os.environ.get("XDG_STATE_HOME") or home / ".local/state") / "zen-cloud-start"
    if ((state / "profile").exists() and not (state / "xdg-profile").exists()
            and (config / "zen").exists() and not args.fresh_xdg):
        sys.exit("An earlier run missed the XDG profile. Use --shortcuts-only to keep it "
                 "or --fresh-xdg to back it up and start fresh.")
    zen = shutil.which("zen-beta")
    if not zen:
        sys.exit("Activate the Matrix Zen configuration first.")
    browsers_closed()
    prepare(home, config, data, cache, state)
    print("Skip importing browser data. Sign in to Mozilla in Zen. Enable Spaces and "
          "normal tabs, sync, then quit Zen to apply the shortcuts.", flush=True)
    result = subprocess.run([zen, "about:preferences#sync"])
    if result.returncode:
        sys.exit(f"Zen exited with status {result.returncode}. Run again to resume.")
    browsers_closed()
    return shortcuts()


if __name__ == "__main__":
    sys.exit(main())
