"""One request on a private systemd socket. The worker never sees player credentials."""

import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit, parse_qs, urlencode

from catalog import AUDIO, MBID, codes, fetch_json, identity, normalize

VIDEO = re.compile(r"[A-Za-z0-9_-]{11}")


class Rejected(ValueError):
    """Only fixed, non-sensitive diagnostics may be sent to the journal."""


def related(track):
    for link in track["links"]:
        url = urlsplit(link)
        if url.scheme not in ("http", "https"):
            continue
        if url.hostname in ("deezer.com", "www.deezer.com"):
            match = re.fullmatch(r"/(?:[a-z]{2}/)?track/([0-9]{1,16})/?", url.path)
            if match:
                yield "deezer", match[1]
        if url.hostname in ("www.youtube.com", "music.youtube.com", "youtube.com") and url.path == "/watch":
            key = parse_qs(url.query).get("v", [""])[0]
            if VIDEO.fullmatch(key):
                yield "youtube", key
        if url.hostname == "youtu.be" and VIDEO.fullmatch(url.path[1:]):
            yield "youtube", url.path[1:]


def youtube(track):
    if track["version"] or not track["duration"]:
        return None
    query = f'{track["artist"]} {track["title"]} audio'
    result = subprocess.run(["yt-dlp", "--ignore-config", "--flat-playlist", "--dump-single-json",
                             "--", "ytsearch8:" + query], check=True, capture_output=True, timeout=40)
    found = set()
    for video in json.loads(result.stdout).get("entries") or []:
        key = video.get("id") or ""
        channel = video.get("channel") or video.get("uploader") or ""
        if (VIDEO.fullmatch(key) and channel.endswith(" - Topic")
                and normalize(channel.removesuffix(" - Topic")) == normalize(track["artist"])
                and normalize(video.get("title") or "") == normalize(track["title"])
                and abs((video.get("duration") or 0) - track["duration"]) <= 3):
            found.add(key)
    return next(iter(found)) if len(found) == 1 else None


def deezer_search(track):
    """Recover missing recording links without guessing between different masters."""
    if track["version"] or not track["duration"]:
        return None
    query = track["artist"] + " " + track["title"]
    results = fetch_json("https://api.deezer.com/search?" + urlencode({"q": query, "limit": 25}))
    if "error" in results:
        raise Rejected("Deezer search unavailable")

    def exact(row):
        return (row.get("readable", True)
                and normalize(row["artist"]["name"]) == normalize(track["artist"])
                and normalize(row["title"]) == normalize(track["title"])
                and abs(row["duration"] - track["duration"]) <= 3)

    # Singles and albums can have different track IDs for the same ISRC.
    by_code = {}
    for row in results.get("data", []):
        key = str(row.get("id"))
        if not re.fullmatch(r"[0-9]{1,16}", key) or not exact(row):
            continue
        code = (row.get("isrc") or "").upper()
        if not codes([code]):
            return None
        if code not in by_code or normalize(row.get("album", {}).get("title", "")) == normalize(track["album"]):
            by_code[code] = key
    if len(by_code) == 1:
        code, key = by_code.popitem()
        return "deezer", key, code
    return None


def resolve(track):
    # Only use a recording's own relationships. An album or artist URL
    # isn't sufficient evidence to select a particular track.
    links = list(related(track))
    keys = [key for provider, key in links if provider == "deezer"]
    keys += ["isrc:" + code for code in codes(track["isrcs"])]
    for key in keys:
        data = fetch_json("https://api.deezer.com/track/" + key)
        if "error" in data:
            if data["error"].get("code") == 800:  # no data
                continue
            raise Rejected("Deezer unavailable")
        code = (data.get("isrc") or "").upper()
        if not re.fullmatch("[0-9]{1,16}", str(data["id"])):
            raise Rejected("Invalid track ID")
        if key.isdigit() and key != str(data["id"]):
            continue
        if key.startswith("isrc:") and code != key[5:]:
            continue
        if code and track["isrcs"] and code not in track["isrcs"]:
            continue
        if track["duration"] and abs(data["duration"] - track["duration"]) > 4:
            continue
        if data.get("readable", True):
            return "deezer", str(data["id"]), code
    match = deezer_search(track) if not track["isrcs"] else None
    if match:
        return match
    videos = {key for provider, key in links if provider == "youtube"}
    if len(videos) > 1:
        raise Rejected("Ambiguous video links")
    video = next(iter(videos), None) or youtube(track)
    if video:
        return "youtube", video, ""
    raise Rejected("No unambiguous source")


def tag(path, track, provider, code):
    from mutagen import File

    audio = File(path, easy=True)
    if audio is None or not audio.info.length:
        raise Rejected("Missing audio")
    if audio.tags is None:
        audio.add_tags()
    if track["duration"] and abs(audio.info.length - track["duration"]) > 4:
        raise Rejected("Duration differs")
    if provider == "deezer":
        _, actual = identity(audio)
        if actual and code and code not in actual:
            raise Rejected("Different ISRC")
        if not (actual and code) and any(
                normalize(audio.get(k, [""])[0]) != normalize(track[k]) for k in ("artist", "title")):
            raise Rejected("Unverified track")
    tags = {"artist": track["artist"], "title": track["title"],
            "album": track["album"] or track["title"], "musicbrainz_trackid": track["id"]}
    if track["date"]:
        tags["date"] = track["date"]
    if track["release"]:
        tags["musicbrainz_albumid"] = track["release"]
    if track["artist_ids"]:
        tags["musicbrainz_artistid"] = track["artist_ids"]
    if code and path.suffix.lower() != ".m4a":
        tags["isrc"] = code
    for key, value in tags.items():
        audio[key] = value
    audio.save()
    checked = File(path, easy=True)
    if identity(checked)[0] != track["id"] or checked["title"][0] != track["title"]:
        raise Rejected("Tag verification failed")
    subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-xerror", "-i", str(path),
                    "-map", "0:a:0", "-f", "null", "-"], timeout=120, check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def component(value):
    text = re.sub(r'[/\\\x00-\x1f:*?"<>|]', "_", value)
    return text.encode()[:160].decode(errors="ignore").strip(" .") or "Unknown"


def publish(path, root, track):
    """Copy to a hidden sibling, then link without ever replacing an existing file."""
    # Work relative to pinned directory descriptors. A pre-existing symlink
    # in the library must not redirect the worker to another location.
    directory = os.open(root, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        parts = ("Artists", component(track["first_artist"]), component(track["album"] or track["title"]))
        for depth, part in enumerate(parts):
            if depth:
                try:
                    os.mkdir(part, 0o755, dir_fd=directory)
                except FileExistsError:
                    pass
            child = os.open(part, os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory)
            os.close(directory)
            directory = child
        name = component(track["artist"] + " - " + track["title"])
        target = f'{name} [{track["id"]}]{path.suffix.lower()}'
        temp = ".music-" + secrets.token_hex(12) + ".part"
        fd = os.open(temp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600, dir_fd=directory)
        try:
            with os.fdopen(fd, "wb") as out, path.open("rb") as source:
                shutil.copyfileobj(source, out, 1024 * 1024)
                out.flush()
                os.fchmod(out.fileno(), 0o644)
                os.fsync(out.fileno())
            os.link(temp, target, src_dir_fd=directory, dst_dir_fd=directory)
            os.fsync(directory)
        finally:
            os.unlink(temp, dir_fd=directory)
    finally:
        os.close(directory)


def acquire(track, root, sm):
    if not MBID.fullmatch(track["id"]) or not track["artist"] or not track["title"]:
        raise Rejected("Missing recording")
    if not (root / "Artists").is_dir() or not os.path.ismount(root.parent):
        raise Rejected("Music disk missing")
    if shutil.disk_usage(root).free < 2 * 1024**3:
        raise Rejected("Low space")
    provider, key, code = resolve(track)
    with tempfile.TemporaryDirectory() as work:
        subprocess.run([sm, "music", "fetch", provider, key, work], timeout=240, check=True,
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        files = [p for p in Path(work).rglob("*") if p.suffix.lower() in AUDIO and
                 p.is_file() and not p.is_symlink() and p.resolve().is_relative_to(work)]
        if len(files) != 1:
            raise Rejected("Expected one audio file")
        tag(files[0], track, provider, code)
        publish(files[0], root, track)


if __name__ == "__main__":
    try:
        acquire(json.loads(sys.stdin.buffer.readline(65536)), Path(sys.argv[1]), sys.argv[2])
        # Let the next sm search rebuild its path index. Publishing doesn't
        # need to wait for another full scan or start a phone mirror.
        try:
            Path(os.environ["SM_STATE_DIR_OVERRIDE"], "music-published").touch()
        except OSError:
            print("Storage Manager index refresh deferred", file=sys.stderr)
        print("ok")
    except Exception as error:
        # Provider errors can contain URLs and tokens.
        reason = str(error) if isinstance(error, Rejected) else type(error).__name__
        print("Music acquisition failed:", reason, file=sys.stderr)
        print("failed")
