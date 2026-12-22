# merge-config — puts the codex module's settings into Codex's own config.toml.
#
# Usage: merge-config.py <config.toml> <wanted.toml|.json|->…  (- reads JSON from stdin)
#
# Codex writes to its config.toml itself (trusted projects, a model picked
# with /model, notices it showed), so the file stays Codex's: each wanted
# file, in order, replaces only the same keys, everything else stays. TOML or
# JSON, by the file's ending (the settings from Claude Code's come as JSON).
# Each provider under [model_providers] is replaced whole, so a key the module
# dropped does not linger. A file Codex cannot read either is kept as
# config.toml.broken and started over. Written readable only by its owner.
from copy import deepcopy
import json
import os
import sys
import tempfile
import tomllib

import tomli_w


def merge(current, wanted, path=()):
    for key, value in wanted.items():
        replace_whole = path == ("model_providers",)
        if isinstance(value, dict) and isinstance(current.get(key), dict) and not replace_whole:
            merge(current[key], value, path + (key,))
        else:
            current[key] = value


def load(path):
    if path == "-":
        return json.load(sys.stdin)
    with open(path, "rb") as file:
        if path.endswith(".json"):
            return json.load(file)
        return tomllib.load(file)


def main():
    config_path, wanted_paths = sys.argv[1], sys.argv[2:]

    current = {}
    try:
        with open(config_path, "rb") as file:
            current = tomllib.load(file)
    except FileNotFoundError:
        pass
    except tomllib.TOMLDecodeError as error:
        os.replace(config_path, config_path + ".broken")
        print(f"{config_path} was not valid TOML ({error}); kept as {config_path}.broken", file=sys.stderr)

    # Shells refresh on every launch, including while Codex is open.
    previous = deepcopy(current) if "-" in wanted_paths else None
    for wanted_path in wanted_paths:
        merge(current, load(wanted_path))
    if current == previous:
        return

    # Concurrent shell commands can refresh the same config. Each writer
    # needs a private temporary file beside it for the atomic replacement.
    descriptor, new_path = tempfile.mkstemp(dir=os.path.dirname(config_path))
    try:
        with os.fdopen(descriptor, "wb") as file:
            tomli_w.dump(current, file)
        os.replace(new_path, config_path)
    except BaseException:
        os.unlink(new_path)
        raise


if __name__ == "__main__":
    main()
