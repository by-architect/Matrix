"""Prepare Navidrome on mjolnir or retire the Logos MPD connections after testing.

NX_VAULT_TOOL="$PWD/scripts/music-gateway.py" nx-vault server [--apply]
NX_VAULT_TOOL="$PWD/scripts/music-gateway.py" nx-vault retire-mpd [--apply]

Both phases preview first. Rerun a phase to resume after an interrupted save.
"""
import argparse
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import sys

REPO = Path(__file__).resolve().parents[1]
GATEWAY = "modules/server/music-gateway"
STORAGE = "matrix/home/storage-manager"
MPD = "modules/android/services/mpd"
CLIENTS = {"modules/home-manager/apps/rmpc": ("programs", "rmpc"),
           "modules/home-manager/services/mpd-mpris": ("services", "mpd-mpris")}
LIBRARY = "/mnt/local-storage-ssd/Musics"


def field(doc, path, value):
    """Change a leaf or insert missing parents, retaining adjacent JSONC comments."""
    pos = doc.skip(0)
    for depth, key in enumerate(path):
        members = doc.members(pos)
        if key not in members:
            for child in reversed(path[depth + 1:]):
                value = {child: value}
            start, end, text = doc.insert(pos, depth, {key: json.dumps(value, indent=2)}, members)
            break
        _, pos, end = members[key]
    else:
        start, text = pos, json.dumps(value)
        if doc.text[start:end] == text:
            return doc
    return type(doc)(doc.text[:start] + text + doc.text[end:])


def configure(doc):
    modules = doc.data["modules"]
    storage = modules.get(STORAGE, {})
    music = storage.get("options", {}).get("services", {}).get("storage-manager", {}).get("music", {})
    if (not storage.get("enabled") or music.get("artistsPath") != LIBRARY + "/Artists"
            or music.get("playlistsPath") != LIBRARY + "/playlists"):
        raise ValueError("Finish the verified music SSD copy and save its Storage Manager paths first.")
    if GATEWAY in modules:
        if not modules[GATEWAY]["enabled"]:
            raise ValueError("The gateway was explicitly disabled. Review matrix config mjolnir music-gateway.")
        return doc
    user = doc.data["user"]["name"]
    settings = {"user": user, "library": LIBRARY, "requestUsers": [user], "httpsPort": 4534}
    return field(doc, ("modules", GATEWAY), {
        "enabled": True, "options": {"services": {"music-gateway": settings}}})


def retire(host, doc, phone_ip):
    targets = {"logos"}
    if phone_ip:
        targets.add(phone_ip)
    modules = doc.data["modules"]
    if host == "logos" and modules.get(MPD, {}).get("enabled"):
        doc = field(doc, ("modules", MPD, "enabled"), False)
    for module, (group, name) in CLIENTS.items():
        entry = modules.get(module, {})
        if not entry.get("enabled"):
            continue
        settings = entry["options"].get(group, {}).get(name, {})
        if name == "rmpc" and settings.get("host") == "":
            continue  # Explicitly local, even if a stale address is still saved.
        if settings.get("host") in targets or settings.get("address") in targets:
            doc = field(doc, ("modules", module, "enabled"), False)
        elif settings.get("host") is None and settings.get("address") is None:
            print(f"{host}: check inherited {name} target in main/host. Left unchanged.")
    storage = modules.get(STORAGE, {})
    if storage.get("enabled"):
        branch = ("modules", STORAGE, "options", "services", "storage-manager", "music")
        music = storage["options"].get("services", {}).get("storage-manager", {}).get("music", {})
        mpd = music.get("mpd", {})
        mirror = music.get("mirror", {})
        if mpd.get("host") in targets:
            doc = field(doc, (*branch, "mpd", "enable"), False)
        elif mpd.get("enable") and mpd.get("host") is None:
            print(f"{host}: check inherited Storage Manager MPD host in main/host. Left unchanged.")
        mirror_host = mirror.get("mpd", {}).get("host")
        if mirror_host in targets:
            doc = field(doc, (*branch, "mirror", "mpd", "host"), "")
        elif mirror_host is None and mirror.get("enable"):
            print(f"{host}: inherited mirror MPD host. Storage Manager skips disabled phones at build time.")
    return doc


def migrate(vault, phase, apply):
    server, entry, device, opened, token, key = vault.primary("config")

    def load(host):
        _, found = vault.named_items(opened, "host-" + host)
        if len(found) != 1:
            raise ValueError(f"Missing {host} note.")
        item_id, item = found[0]
        vault.check_note(item_id, item)
        doc = vault.host_document(item, {})
        if doc.data.get("version") != 2 or not doc.data.get("enabled", True):
            raise ValueError(f"Expected an active migrated {host} note.")
        return item_id, item, doc

    records = {"mjolnir": load("mjolnir")}
    phone_ip = ""
    if phase == "retire-mpd":
        if not records["mjolnir"][2].data["modules"].get(GATEWAY, {}).get("enabled"):
            raise ValueError("Configure and test the gateway before retiring MPD.")
        phone = load("logos")
        phone_ip = phone[2].data["host"].get("ip") or phone[1].get("ip")
        if MPD not in phone[2].data["modules"]:
            raise ValueError("Check the Logos MPD module in matrix config logos before retiring it.")
        for _, item in opened:
            match = re.fullmatch(r"(?:matrix-)?host-([\w.-]+)", item["name"])
            if (match and match[1] not in ("mjolnir", "logos") and not item.get("_archived")
                    and vault.in_matrix_folder(item) and item.get("kind") == "note"
                    and any(path in item.get("settings", "") for path in (*CLIENTS, STORAGE))):
                if vault.ConfigText(item["settings"]).data.get("enabled", True):
                    records[match[1]] = load(match[1])
        records["logos"] = phone  # Retire the server last if a save is interrupted.

    pending = []
    for host, (item_id, item, doc) in records.items():
        updated = configure(doc) if phase == "server" else retire(host, doc, phone_ip)
        if doc.data == updated.data:
            continue
        edited = {p: s for p, s in updated.data["modules"].items() if s != doc.data["modules"].get(p)}
        vault.check_host(updated.data)
        vault.config_options(REPO, host, check=edited, machine=updated.data["machine"])
        for path, spec in edited.items():
            if path == GATEWAY:
                print(f"{host}: enable {path} for {LIBRARY} on Tailscale HTTPS port 4534.")
                print("Use login-server-admin for Navidrome and allow requests from it and the library owner.")
            elif path == STORAGE:
                before = doc.data["modules"][path]["options"]["services"]["storage-manager"]["music"]
                after = spec["options"]["services"]["storage-manager"]["music"]
                if before.get("mpd") != after.get("mpd"):
                    print(f"{host}: disable Storage Manager's music.mpd.enable for Logos.")
                if before.get("mirror") != after.get("mirror"):
                    print(f"{host}: clear music.mirror.mpd.host for Logos. Keep the mirror schedule.")
            else:
                print(f"{host}: disable {path}. Keep its settings.")
        pending.append((host, item_id, item, updated))
    if not pending:
        print("No changes needed.")
    elif not apply:
        print("Preview only. Repeat with --apply to save the listed settings for the next builds.")
    else:
        for host, item_id, item, updated in pending:
            vault.save_config(server, entry, device, token, key, item_id, item, updated)
            print(f"Saved and verified {host}.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("phase", choices=("server", "retire-mpd"))
    parser.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    migration = runpy.run_path(str(REPO / "scripts/migrate-hosts.py"))
    os.environ["NIX_PATH"] = "nixpkgs=" + str(migration["resolve_nixpkgs"](REPO))
    vault = migration["load_vault"](REPO)
    try:
        migrate(vault, args.phase, args.apply)
    except vault.Failure as error:
        raise ValueError(str(error)) from None


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"music-gateway: {error}")
