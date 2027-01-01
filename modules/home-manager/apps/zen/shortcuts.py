"""Apply the qutebrowser chords to the actions in Zen's own shortcut list."""

import argparse
import configparser
import json
import os
from pathlib import Path
import subprocess
import tempfile

# Zen 1.28b uses Firefox CustomKeys. These are <key> IDs from the Linux
# browser.xhtml. Bind the second location action so Ctrl+L keeps working.
CUSTOM_KEYS = {
    "Alt-t": "key_newNavigatorTab",
    "Alt-w": "key_close",
    "Alt-Shift-t": "key_undoCloseTab",
    "Alt-u": "zen-pinned-tab-reset-shortcut",
    "Alt-f": "key_searchTabs",
    "Alt-p": "zen-toggle-pin-tab",
    "Alt-m": "key_toggleMute",
    "Alt-h": "goBackKb",
    "Alt-l": "goForwardKb",
    "Alt-o": "focusURLBar2",
    "Alt-r": "key_reload",
    "Alt-Shift-r": "key_reload_skip_cache",
    "Alt-s": "key_find",
    "Alt-y": "zen-copy-url",
    "Alt-n": "key_newNavigator",
    "Alt-Shift-n": "key_privatebrowsing",
    "Alt-q": "key_closeWindow",
    "Ctrl-Alt-h": "zen-workspace-backward",
    "Ctrl-Alt-l": "zen-workspace-forward",
    "Alt-Shift-a": "zen-workspace-create",
    "Alt-a": "zen-toggle-sidebar",
    **{f"Ctrl-{i}": f"zen-workspace-switch-{i}" for i in range(1, 10)},
}

# These default bindings conflict even on a profile without customKeys.json.
DEFAULT_CONFLICTS = {
    "zen-new-little-window": "Alt-l",
    "zen-split-view-horizontal": "Ctrl-Alt-h",
}

# Older Zen profiles list actions explicitly. Only edit entries present there.
KEYS = {
    **{key: (action,) for key, action in CUSTOM_KEYS.items()},
    "Alt-j": ("key_nextTab", "zen-next-tab"),
    "Alt-k": ("key_prevTab", "key_previousTab", "zen-previous-tab"),
    "Alt-Shift-j": ("key_moveTabForward", "zen-move-tab-down"),
    "Alt-Shift-k": ("key_moveTabBackward", "zen-move-tab-up"),
    "Alt-u": ("zen-pinned-tab-reset-shortcut", "zen-reset-pinned-tab", "zen-pinned-tab-reset"),
    "Alt-f": ("key_searchTabs", "zen-search-tabs"),
    "Alt-p": ("zen-toggle-pin-tab", "key_pinTab"),
    "Alt-h": ("key_back", "goBackKb"),
    "Alt-l": ("key_forward", "goForwardKb"),
    "Alt-o": ("key_openLocation", "key_openLocation2", "focusURLBar"),
    "Alt-Shift-o": ("key_openLocation2", "focusURLBar"),
    "Alt-y": ("zen-copy-url", "zen-copy-current-url"),
    "Ctrl-Alt-h": ("zen-workspace-backward", "zen-workspace-prev"),
    "Ctrl-Alt-l": ("zen-workspace-forward", "zen-workspace-next"),
    "Ctrl-Alt-Shift-j": ("zen-move-tab-to-previous-workspace",),
    "Ctrl-Alt-Shift-k": ("zen-move-tab-to-next-workspace",),
    "Alt-Shift-s": ("zen-workspace-switcher",),
    "Alt-Shift-a": ("zen-workspace-create", "zen-new-workspace", "zen-workspace-new"),
    "Alt-Shift-p": ("zen-toggle-essential", "zen-toggle-essentials"),
    "Alt-Shift-g": ("zen-toggle-folder",),
    "Alt-Shift-w": ("zen-unload-tab", "key_unloadTab"),
    "Alt-a": ("zen-toggle-sidebar", "zen-compact-mode-toggle"),
}
for index in range(1, 10):
    KEYS[f"Alt-{index}"] = (f"zen-essential-{index}", f"zen-select-essential-{index}")
    KEYS[f"Ctrl-{index}"] = (f"zen-workspace-switch-{index}", f"zen-workspace-{index}")


def binding(keys):
    parts = keys.lower().split("-")
    modifiers = sorted("accel" if part == "ctrl" else part for part in parts[:-1])
    return {"key": parts[-1].upper(), "modifiers": ",".join(modifiers)}


def custom_chord(entry):
    mods = entry.get("modifiers", "").lower().replace(" ", "").split(",")
    mods = sorted("accel" if m in ("ctrl", "control") else m for m in mods)
    return entry.get("key", "").upper(), ",".join(mods)


def remap_custom(data):
    """Merge into the sparse action-to-binding map that CustomKeys loads."""
    if not isinstance(data, dict) or not all(isinstance(v, dict) for v in data.values()):
        raise ValueError("Unknown customKeys.json format")
    targets = {action: keys for keys, action in CUSTOM_KEYS.items()}
    assigned = {custom_chord(binding(keys)): keys for keys in CUSTOM_KEYS}
    defaults = {action: binding(keys) for action, keys in DEFAULT_CONFLICTS.items()}
    for action, entry in (defaults | data).items():
        if action in targets:
            continue
        conflict = assigned.get(custom_chord(entry))
        if conflict:
            print(f"Reassigned {conflict} from {action}")
            data[action] = {}  # CustomKeys.clearKey, suppress the shipped default
    for action, keys in targets.items():
        entry = data.setdefault(action, {})
        entry.pop("keycode", None)
        entry.update(binding(keys))  # Keep zen-website-conflict and other settings.
    return targets


def chord(entry):
    mods = entry.get("modifiers", {})
    if entry.get("disabled") or mods.get("meta"):
        return None
    return (("Ctrl-" if mods.get("accel") or mods.get("control") else "")
            + ("Alt-" if mods.get("alt") else "")
            + ("Shift-" if mods.get("shift") else "")
            + (entry.get("key") or "").lower())


def remap(entries):
    by_id = {entry["id"]: entry for entry in entries}
    if len(by_id) != len(entries):
        raise ValueError("Duplicate shortcut IDs")
    targets = {}
    for keys, ids in KEYS.items():
        for action in ids:
            # Ctrl+L is also a qutebrowser key. Keep the primary address
            # shortcut on versions with only one location action.
            if action in by_id and action not in targets and chord(by_id[action]) != "Ctrl-l":
                targets[action] = keys
                break
    if not targets:
        raise ValueError("No matching Zen actions")
    for action, entry in by_id.items():
        if action in targets:
            keys = targets[action]
            mods = entry.setdefault("modifiers", {})
            mods.update(alt="Alt-" in keys, shift="Shift-" in keys,
                        control="Ctrl-" in keys, meta=False, accel=False)
            entry.update(key=keys.split("-")[-1], keycode="", disabled=False)
        elif chord(entry) in targets.values():
            print(f"Reassigned {chord(entry)} from {action}")
            entry["disabled"] = True
    return targets


PROFILE_FILES = ("customKeys.json", "zen-keyboard-shortcuts.json", "prefs.js")


def profile_candidates(root):
    ini = configparser.ConfigParser(interpolation=None)
    ini.read(root / "profiles.ini")
    installs = [ini[name] for name in ini if name.startswith("Install")]
    profiles = [ini[name] for name in ini if name.startswith("Profile")]
    for sections, key in ((installs, "Default"),
                          ([p for p in profiles if p.get("Default") == "1"], "Path"),
                          (profiles, "Path")):
        paths = {root / s[key] for s in sections if s.get(key)}
        existing = {p.resolve() for p in paths if p.is_dir()}
        if existing:
            return existing
    # A profile can exist before Zen has recorded an installation default.
    return {p.resolve() for p in root.iterdir() if p.is_dir() and
            any((p / name).is_file() for name in PROFILE_FILES)}


def default_profile():
    home = Path.home()
    config = Path(os.environ.get("XDG_CONFIG_HOME") or home / ".config")
    for root in (config / "zen", home / ".zen"):
        if not root.is_dir():
            continue
        candidates = profile_candidates(root)
        if len(candidates) == 1:
            return candidates.pop()
        if candidates:
            raise ValueError("Multiple Zen profiles. Pass the Root Directory from "
                             "about:profiles to zen-qute-shortcuts")
    raise ValueError("No Zen profile found. Pass the Root Directory from "
                     "about:profiles to zen-qute-shortcuts")


def apply(profile):
    modern = profile / "customKeys.json"
    legacy = profile / "zen-keyboard-shortcuts.json"
    path = legacy if not os.path.lexists(modern) and os.path.lexists(legacy) else modern
    if path.is_symlink():
        raise ValueError("This profile's shortcuts are managed by a symlink")
    if not path.exists() and not (profile / "prefs.js").is_file():
        raise ValueError("No Zen preferences in this directory. Pass the Root Directory "
                         "from about:profiles to zen-qute-shortcuts")
    original = path.read_bytes() if path.exists() else None
    data = json.loads(original) if original is not None else {}
    before = json.dumps(data)
    if path == modern:
        targets = remap_custom(data)
    else:
        entries = data if isinstance(data, list) else data["shortcuts"]
        if not isinstance(entries, list):
            raise ValueError("Unknown Zen shortcut format")
        targets = remap(entries)
    if before != json.dumps(data):
        backup = path.with_suffix(".json.before-qute")
        if original is not None and not backup.exists():
            with backup.open("xb") as output:
                output.write(original)
        with tempfile.TemporaryDirectory(dir=profile) as work:
            tmp = Path(work) / path.name
            tmp.write_text(json.dumps(data, indent=2, ensure_ascii=False), encoding="utf-8")
            tmp.chmod(0o600)
            tmp.replace(path)
    print("Zen shortcuts:", " ".join(targets.values()))
    missing = [keys for keys in KEYS if keys not in targets.values()]
    if missing:
        print("Unavailable in this Zen profile:", " ".join(missing))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(prog="zen-qute-shortcuts", description=__doc__)
    parser.add_argument("profile", nargs="?", type=Path, help="Zen profile directory")
    args = parser.parse_args()
    if subprocess.run(["pgrep", "-u", str(os.getuid()), "-x", "zen|zen-bin|zen-beta|zen-beta-bin"],
                      stdout=subprocess.DEVNULL).returncode != 1:
        parser.error("Quit Zen before changing shortcuts")
    try:
        apply(args.profile or default_profile())
    except (KeyError, TypeError, AttributeError, ValueError, OSError, configparser.Error) as exc:
        parser.error(str(exc))
