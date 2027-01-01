"""Build an offline vault cache with the same machine inventory used by the flake."""
import json


def write_sample_vault(path, items):
    notes = {}
    for key, value in items.items():
        if key.startswith("host-"):
            name = key.removeprefix("host-")
            phone = name in ("logos", "samsung")
            machine = {
                "system": "android" if phone else "nixos",
                "architecture": "aarch64" if phone else "x86_64",
                "access": "none" if name in ("samsung", "osiris") else "all",
            }
            if name == "mjolnir":
                machine["sudoReaders"] = ["nebuchadnezzar"]
            source = '{ hostName, ... }: { networking.hostName = hostName; }'
            path.with_name(f"{path.name}.{name}.nix").write_text(source)
            settings = {"version": 2, "machine": machine, "host": {}, "user": {"name": value.get("user", "example")},
                        "hostNix": source, "modules": {}}
            value = dict(value, kind="note", folder="Matrix", settings=json.dumps(settings))
        notes[key] = value
    path.write_text(json.dumps({"version": 3, "items": notes}))
