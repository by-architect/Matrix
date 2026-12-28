"""Initialize writable desktop files once, keeping later desktop changes local."""

import json
import os
from pathlib import Path
import sys
import tempfile


def merge(settings, overrides):
    for key, value in overrides.items():
        if isinstance(settings.get(key), dict) and isinstance(value, dict):
            merge(settings[key], value)
        else:
            settings[key] = value


def seed(defaults, directory, cache):
    # Before DMS first runs, keep using the existing folder so new defaults
    # cannot shadow its settings. DMS also links dms back to this folder
    # when it cannot rename it (for example, a mount point).
    legacy = directory.with_name("DankMaterialShell")
    if not legacy.is_symlink() and legacy.is_dir():
        if directory.is_symlink():
            if directory.readlink() in (Path(legacy.name), legacy):
                directory = legacy
        elif not directory.exists():
            directory = legacy
    if directory.is_symlink():
        raise SystemExit(f"Use a local desktop settings directory at {directory} instead of a link.")
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    missing = []
    for source in defaults.glob("*.json"):
        target = directory / source.name
        if target.is_symlink():
            raise SystemExit(f"Remove the old desktop link for {source.name} before activation.")
        if not target.exists():
            missing.append(source)
    private = {}
    if any(path.name in ("settings.json", "plugin_settings.json") for path in missing):
        try:
            items = json.loads(cache.read_text())["items"]
            note = items.get("config-desktop") or items["matrix-desktop-settings"]
            private = json.loads(note["settings"])
            if not all(isinstance(private[name], dict) for name in ("settings.json", "plugin_settings.json")):
                raise ValueError
        except (OSError, ValueError, TypeError, KeyError):
            raise SystemExit("Desktop settings unavailable. Import config-desktop and run matrix vault pull.") from None

    for source in missing:
        settings = json.loads(source.read_text())
        merge(settings, private.get(source.name, {}))
        # Publish a complete 0600 file without replacing a concurrent edit or following a link.
        with tempfile.NamedTemporaryFile(mode="w", dir=directory) as tmp:
            json.dump(settings, tmp, ensure_ascii=False, indent=2)
            tmp.write("\n")
            tmp.flush()
            os.link(tmp.name, directory / source.name)


if __name__ == "__main__":
    seed(Path(sys.argv[1]), Path(sys.argv[2]),
         Path(os.environ.get("MATRIX_VAULT_FILE") or "/run/matrix-vault/vault.json"))
