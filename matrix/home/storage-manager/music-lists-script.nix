# music-lists-script — `sm music lists`: install the songs in the Deezer
# account's own lists (loved tracks, playlists, favourite albums), and write
# each playlist as an MPD playlist. Returns the Python program as a store
# file; default.nix runs it from `sm` with the deezer library (deezer-py).
# Inside this Nix string, '' is written ''' and ${ is written ''${, so the
# Python uses double quotes only (an empty '' would end the string).
{ pkgs }:

pkgs.writeText "music_lists.py" ''
#!/usr/bin/env python3
"""Install the songs in the Deezer account's lists into the library.

Reads the lists with the same login deemix downloads with (the ARL), so
private playlists and the loved tracks are visible, which the open API is
not. Every song of every list is handed to `sm music install --rows`, which
skips what the library already has and downloads the rest; nothing here
decides where a song goes or whether it is owned.

Commands (sm passes the paths and the settings):
  login    say whether Deezer takes the login
  sync     read the lists, install what is missing, write the playlists
  status   what the last sync saw, from the state file (no network)

The state file remembers each song's outcome, so a song is installed once,
a song that failed is tried again later (not every run), and a song that
moved in the library is found again instead of downloaded twice.
"""

import argparse
import fcntl
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time

# A song that failed this often waits a week before the next try; before
# that it waits RETRY_AFTER. A track Deezer no longer offers would otherwise
# be downloaded, and fail, every half hour forever.
MAX_ATTEMPTS = 3
RETRY_AFTER = 6 * 3600
GIVE_UP_FOR = 7 * 86400

# deezer-py retries a failed connection forever, two seconds apart; this
# bounds the whole read so a Deezer outage ends the run instead of hanging it.
DEADLINE = 900

PLAYLIST_TAG = "(deezer) "


class Deadline(Exception):
    pass


def on_alarm(signum, frame):
    raise Deadline()


def say(text=""):
    print(text, flush=True)


def warn(text):
    print(text, file=sys.stderr, flush=True)


def load_json(path, default):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (FileNotFoundError, json.JSONDecodeError):
        return default


def save_json(path, data):
    # Through a temporary file and a rename, so a crash cannot leave half a
    # state file, which would make every song look new again.
    folder = os.path.dirname(path)
    os.makedirs(folder, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=folder, prefix=".tmp-")
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(data, handle, ensure_ascii=False, indent=1)
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(tmp, path)


def login(arl_path):
    """A logged-in Deezer session, or (None, why not)."""
    from deezer import Deezer

    try:
        with open(arl_path, encoding="utf-8") as handle:
            arl = handle.read().strip()
    except FileNotFoundError:
        return None, "no Deezer login (ARL) at " + arl_path
    if not arl:
        return None, "the Deezer login (ARL) at " + arl_path + " is empty"
    dz = Deezer()
    if not dz.login_via_arl(arl):
        return None, (
            "Deezer refused the login: the ARL has expired. Copy a new one "
            "from the arl cookie of deezer.com into the vault "
            "(deemix.deezer-arl) and rebuild."
        )
    return dz, ""


def track_row(track):
    """A Deezer track as the row `sm music install --rows` takes, or None."""
    try:
        sid = int(track.get("SNG_ID") or 0)
    except (TypeError, ValueError):
        return None
    # A negative id is a file the user uploaded to Deezer: there is no
    # Deezer track behind it to download.
    if sid <= 0:
        return None
    try:
        duration = int(track.get("DURATION") or 0)
    except (TypeError, ValueError):
        duration = 0
    return {
        "src": "deezer",
        "kind": "track",
        "id": sid,
        "link": "https://www.deezer.com/track/" + str(sid),
        "title": track.get("SNG_TITLE") or "",
        "artist": track.get("ART_NAME") or "",
        "album": track.get("ALB_TITLE") or "",
        "duration": duration,
    }


def profile_tab(dz, uid, tab):
    """Every entry of one tab of the account's profile page (raw fields).

    Asked for all of them (-1); should Deezer still stop short of the total
    it reports, asked again for exactly that many.
    """
    def entries(limit):
        page = dz.gw.get_user_profile_page(uid, tab, limit=limit) or {}
        block = (page.get("TAB") or {}).get(tab) or {}
        return block.get("data") or [], block.get("total")

    data, total = entries(-1)
    if isinstance(total, int) and total > len(data):
        data, _ = entries(total)
    return data


def read_lists(dz, cfg):
    """Every list the settings ask for, each with its songs in order."""
    user = dz.current_user
    uid = str(user.get("id") or "")
    loved = str(user.get("loved_tracks") or "")
    excluded = set(str(x).strip().lower() for x in cfg.get("exclude", []))

    def skipped(list_id, title):
        return str(list_id).lower() in excluded or (title or "").strip().lower() in excluded

    lists = []

    if cfg.get("lovedTracks", True) and not skipped(loved or "loved", "Loved tracks"):
        if loved:
            tracks = dz.gw.get_playlist_tracks(loved)
        else:
            ids = [x["SNG_ID"] for x in dz.gw.get_user_favorite_ids(limit=10000).get("data", [])]
            tracks = dz.gw.get_tracks(ids) if ids else []
        lists.append({"key": "loved", "kind": "loved", "id": loved,
                      "title": "Loved tracks", "tracks": tracks})

    mode = cfg.get("playlists", "all")
    if mode != "none":
        for playlist in profile_tab(dz, uid, "playlists"):
            pid = str(playlist.get("PLAYLIST_ID") or "")
            # The loved tracks are a playlist too, and already read above.
            if not pid or pid == loved:
                continue
            own = str(playlist.get("PARENT_USER_ID") or "") == uid
            if mode == "own" and not own:
                continue
            title = playlist.get("TITLE") or pid
            if skipped(pid, title):
                continue
            lists.append({"key": "playlist:" + pid, "kind": "playlist", "id": pid,
                          "title": title, "tracks": dz.gw.get_playlist_tracks(pid)})

    if cfg.get("albums", True):
        for album in profile_tab(dz, uid, "albums"):
            aid = str(album.get("ALB_ID") or "")
            if not aid:
                continue
            title = album.get("ALB_TITLE") or aid
            if skipped(aid, title):
                continue
            artist = album.get("ART_NAME") or ""
            lists.append({"key": "album:" + aid, "kind": "album", "id": aid,
                          "title": artist + " - " + title if artist else title,
                          "tracks": dz.gw.get_album_tracks(aid)})

    for entry in lists:
        rows = [track_row(t) for t in (entry.pop("tracks") or [])]
        entry["rows"] = [r for r in rows if r]
    return user, lists


def song_here(artists, song):
    rel = song.get("rel") or ""
    return (song.get("state") in ("installed", "owned") and rel != ""
            and os.path.exists(os.path.join(artists, rel)))


def install(args, rows, batch):
    """Hand the rows to `sm music install` and read back what it did."""
    with tempfile.TemporaryDirectory() as work:
        rows_path = os.path.join(work, "rows.json")
        results_path = os.path.join(work, "results.jsonl")
        with open(rows_path, "w", encoding="utf-8") as handle:
            json.dump(rows, handle, ensure_ascii=False)
        open(results_path, "w").close()
        env = dict(os.environ, SM_RESULTS_FILE=results_path)
        command = [args.sm, "music", "install", "--rows", rows_path, "--limit", str(batch)]
        # sm's own lines (one per song) go where this program's do, except
        # under --json, whose stdout is the summary alone.
        subprocess.run(command, env=env, stdin=subprocess.DEVNULL,
                       stdout=sys.stderr if args.json else None, check=False)
        results = []
        with open(results_path, encoding="utf-8") as handle:
            for line in handle:
                line = line.strip()
                if line:
                    try:
                        results.append(json.loads(line))
                    except json.JSONDecodeError:
                        pass
        return results


def safe_name(title):
    name = re.sub(r"[/\\:*?\"<>|]", "_", title or "").strip().rstrip(". ")
    return name or "_"


def write_text(path, text):
    try:
        with open(path, encoding="utf-8") as handle:
            if handle.read() == text:
                return False
    except FileNotFoundError:
        pass
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        handle.write(text)
    os.replace(tmp, path)
    return True


def remove_playlist(folder, name):
    # Only ever a file this program wrote: its name carries the tag.
    if name and name.startswith(PLAYLIST_TAG):
        try:
            os.remove(os.path.join(folder, name))
        except FileNotFoundError:
            pass


def write_playlists(args, lists, old_lists, songs):
    """One MPD playlist per Deezer playlist, with the songs that are here.

    Entries are named from MPD's music folder (prefix/Artist/Album/file),
    like the playlists MPD saves itself. A song not installed yet is left
    out and appears once it is. Albums get none: MPD lists albums already.
    """
    os.makedirs(args.playlists, exist_ok=True)
    taken = set()
    for key, entry in lists.items():
        if entry["kind"] == "album":
            entry["file"] = None
            continue
        base = PLAYLIST_TAG + safe_name(entry["title"])
        name, n = base, 2
        while name.lower() in taken:
            name = base + " (" + str(n) + ")"
            n += 1
        taken.add(name.lower())
        name += ".m3u"
        lines = [args.prefix + "/" + songs[tid]["rel"]
                 for tid in entry["tracks"]
                 if tid in songs and song_here(args.artists, songs[tid])]
        previous = (old_lists.get(key) or {}).get("file")
        if previous and previous != name:
            remove_playlist(args.playlists, previous)
        if lines:
            write_text(os.path.join(args.playlists, name), "".join(x + "\n" for x in lines))
            entry["file"] = name
        else:
            remove_playlist(args.playlists, name)
            entry["file"] = None
    for key, entry in old_lists.items():
        if key not in lists:
            remove_playlist(args.playlists, entry.get("file"))


def sync(args, cfg):
    state_path = os.path.join(args.state, "music-lists.json")
    os.makedirs(args.state, exist_ok=True)
    lock = open(state_path + ".lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        warn("another lists check is running")
        return 0

    state = load_json(state_path, {})
    old_lists = state.get("lists") or {}
    songs = state.get("tracks") or {}

    signal.signal(signal.SIGALRM, on_alarm)
    signal.alarm(DEADLINE)
    try:
        dz, why = login(args.arl)
        if dz is None:
            warn(why)
            return 2
        user, lists = read_lists(dz, cfg)
    except Deadline:
        warn("Deezer did not answer within " + str(DEADLINE // 60) + " minutes")
        return 1
    except Exception as exc:  # deezer-py raises its own and requests' errors
        warn("could not read the Deezer lists: " + str(exc))
        return 1
    finally:
        signal.alarm(0)

    now = int(time.time())
    wanted, member_of = {}, {}
    for entry in lists:
        for row in entry["rows"]:
            tid = str(row["id"])
            wanted.setdefault(tid, row)
            member_of.setdefault(tid, []).append(entry["title"])

    need = []
    for tid, row in wanted.items():
        song = songs.get(tid) or {}
        if song_here(args.artists, song):
            continue
        if song.get("state") == "failed":
            wait = GIVE_UP_FOR if song.get("attempts", 0) >= MAX_ATTEMPTS else RETRY_AFTER
            if now - song.get("last", 0) < wait:
                continue
        need.append(row)

    installed, owned, failed = [], [], []
    if need:
        if not args.json:
            say(str(len(need)) + " song(s) from the Deezer lists are not in the library; at most "
                + str(cfg["batch"]) + " are downloaded this run")
        for result in install(args, need, cfg["batch"]):
            tid = str(result.get("id") or "")
            if tid not in wanted:
                continue
            song = songs.setdefault(tid, {})
            song["artist"] = result.get("artist") or wanted[tid]["artist"]
            song["title"] = result.get("title") or wanted[tid]["title"]
            state_now = result.get("state")
            label = song["artist"] + " - " + song["title"]
            if state_now in ("installed", "owned"):
                song.update({"state": state_now, "rel": result.get("rel") or "", "last": now})
                song.pop("attempts", None)
                (installed if state_now == "installed" else owned).append(
                    {"song": label, "lists": member_of.get(tid, [])})
            elif state_now == "failed":
                song.update({"state": "failed", "last": now,
                             "attempts": song.get("attempts", 0) + 1})
                failed.append({"song": label, "lists": member_of.get(tid, [])})
            # "deferred": the batch was full. Left as it was, so the next
            # run picks it up.

    new_lists = {}
    for entry in lists:
        old = old_lists.get(entry["key"]) or {}
        new_lists[entry["key"]] = {
            "kind": entry["kind"], "id": entry["id"], "title": entry["title"],
            "tracks": [str(r["id"]) for r in entry["rows"]],
            "first_seen": old.get("first_seen", now), "file": old.get("file"),
        }

    if cfg.get("playlistFiles", True) and args.playlists:
        write_playlists(args, new_lists, old_lists, songs)

    # Songs no list names any more are forgotten, so the file does not grow
    # forever. The music itself stays: nothing here ever deletes a song.
    songs = {tid: s for tid, s in songs.items() if tid in wanted}
    waiting = sum(1 for tid in wanted if not song_here(args.artists, songs.get(tid) or {}))

    state.update({"user": {"id": user.get("id"), "name": user.get("name")},
                  "checked": now, "lists": new_lists, "tracks": songs})
    save_json(state_path, state)

    summary = {"lists": len(lists), "songs": len(wanted), "installed": installed,
               "owned": len(owned), "failed": failed, "waiting": waiting}
    if args.summary:
        save_json(args.summary, summary)
    if args.json:
        say(json.dumps(summary, ensure_ascii=False))
        return 0

    say(str(len(lists)) + " Deezer list(s), " + str(len(wanted)) + " song(s): "
        + str(len(installed)) + " installed now, " + str(waiting) + " still to come")
    for item in installed:
        say("  + " + item["song"] + "  (" + ", ".join(item["lists"]) + ")")
    for item in failed:
        say("  x " + item["song"] + "  could not be downloaded; tried again later")
    return 0


def status(args):
    state = load_json(os.path.join(args.state, "music-lists.json"), {})
    songs = state.get("tracks") or {}
    rows = []
    for entry in (state.get("lists") or {}).values():
        tracks = entry.get("tracks") or []
        here = sum(1 for t in tracks if song_here(args.artists, songs.get(t) or {}))
        failed = sum(1 for t in tracks if (songs.get(t) or {}).get("state") == "failed")
        rows.append({"title": entry.get("title"), "kind": entry.get("kind"),
                     "songs": len(tracks), "here": here, "failed": failed,
                     "file": entry.get("file") or ""})
    say(json.dumps({"user": (state.get("user") or {}).get("name") or "",
                    "checked": state.get("checked") or 0, "lists": rows},
                   ensure_ascii=False))
    return 0


def check_login(args):
    signal.signal(signal.SIGALRM, on_alarm)
    signal.alarm(120)
    try:
        dz, why = login(args.arl)
    except Deadline:
        warn("Deezer did not answer")
        return 1
    finally:
        signal.alarm(0)
    if dz is None:
        warn(why)
        return 2
    user = dz.current_user
    say("Deezer takes the login: " + str(user.get("name")) + " (lossless "
        + ("yes" if user.get("can_stream_lossless") else "no") + ", "
        + str(user.get("country") or "?") + ")")
    return 0


def main():
    parser = argparse.ArgumentParser(prog="sm music lists")
    parser.add_argument("command", choices=["login", "sync", "status"])
    parser.add_argument("--config", required=True)
    parser.add_argument("--sm", default="sm")
    parser.add_argument("--state", required=True)
    parser.add_argument("--arl", required=True)
    parser.add_argument("--artists", default="")
    parser.add_argument("--playlists", default="")
    parser.add_argument("--prefix", default="Artists")
    parser.add_argument("--summary", default="")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    with open(args.config, encoding="utf-8") as handle:
        cfg = json.load(handle)

    if args.command == "login":
        return check_login(args)
    if args.command == "status":
        return status(args)
    return sync(args, cfg)


if __name__ == "__main__":
    sys.exit(main())
''
