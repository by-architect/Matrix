"""Open an archived Matrix attachment using Nextcloud's private file link."""

import json
from pathlib import Path, PurePosixPath
import re
import subprocess

from message_log import room_sources, save_media


CONTAINER = "matrix-server-nextcloud"
DATA = PurePosixPath("/var/www/html/data")


def files_path(archive, mounts):
    """Map the host file to /<owner>/files/... using Nextcloud's actual mounts."""
    host_file = Path(archive).resolve(strict=True)
    matches = set()
    for mount in mounts:
        dest = PurePosixPath(mount["Destination"])
        if mount["Type"] != "bind" or not dest.is_relative_to(DATA):
            continue
        relative = dest.relative_to(DATA)
        if len(relative.parts) < 2 or relative.parts[1] != "files":
            continue
        source = Path(mount["Source"]).resolve()
        if host_file.is_relative_to(source):
            target = dest / host_file.relative_to(source)
            # A more specific mount (including storageExclude) hides this file.
            if not any(target.is_relative_to(other["Destination"])
                       and dest in PurePosixPath(other["Destination"]).parents for other in mounts):
                matches.add(target)
    if len(matches) != 1:
        raise ValueError("expected one visible Nextcloud file for the archived attachment")
    return "/" + str(matches.pop().relative_to(DATA))


def file_link(cfg, archive):
    """Index only this file. The internal link grants no new access."""
    def docker(*args):
        return subprocess.run(
            ["docker", *args], capture_output=True, text=True, check=True,
            timeout=cfg["httpTimeout"],
        ).stdout

    mounts = json.loads(docker("inspect", "--format", "{{json .Mounts}}", CONTAINER))
    path = files_path(archive, mounts)
    occ = ("exec", "--user", "www-data", CONTAINER, "php", "occ", "--no-ansi")
    docker(*occ, "files:scan", "--path", path)
    info = docker(*occ, "info:file", path)
    match = re.search(r"^ +fileid: ([1-9][0-9]*)$", info, re.MULTILINE)
    if not match:
        raise ValueError("Nextcloud did not return a file id")
    return cfg["nextcloudUrl"].rstrip("/") + "/index.php/f/" + match[1]


def archived_link(cfg, conn, content, event_id, room_id, room_name, timestamp):
    """Reuse the message log's copy even if this worker reaches the event first."""
    sources = room_sources(conn, cfg["sources"], room_id).get(room_id, set())
    record = {
        "bridge": ",".join(sorted(sources)) or "matrix",
        "room": room_name, "room_id": room_id, "event_id": event_id,
        "epoch": (timestamp or 0) // 1000,
    }
    archive, _, upload_name, _, _ = save_media(cfg, conn, content, record)
    if not archive:
        raise FileNotFoundError("attachment not yet available")

    return file_link(cfg, archive), upload_name, Path(archive).name
