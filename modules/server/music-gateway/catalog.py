"""MusicBrainz recordings, local file identities and a small persistent lookup cache."""

from contextlib import closing, contextmanager
import json
import os
from pathlib import Path
import re
import sqlite3
import threading
import time
import unicodedata
from urllib.parse import urlencode
from urllib.request import Request, urlopen

MBID = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")
ISRC = re.compile(r"[A-Z]{2}[A-Z0-9]{3}[0-9]{7}")
USER_AGENT = "MatrixMusicGateway/1.0 (https://github.com/by-architect/Matrix)"
AUDIO = {".flac", ".mp3", ".opus", ".ogg", ".m4a"}
PREFIX = "mb-"


def fetch_json(url):
    request = Request(url, headers={"User-Agent": USER_AGENT, "Accept": "application/json"})
    with urlopen(request, timeout=6) as response:
        return json.loads(response.read(4 * 1024 * 1024))


def normalize(value):
    return " ".join(re.findall(r"\w+", unicodedata.normalize("NFKC", value).casefold()))


def codes(values):
    if isinstance(values, str):
        values = re.split("[,; /]", values)
    return sorted({v.upper() for v in values or [] if ISRC.fullmatch(v.upper())})


def recording(row):
    """Pick a representative release without treating its ID as a recording ID."""
    credits = row.get("artist-credit") or []
    artist = "".join((c.get("name") or c["artist"]["name"]) + c.get("joinphrase", "")
                     for c in credits).strip()
    if not MBID.fullmatch(row["id"]) or not artist or not row["title"].strip():
        raise ValueError("Incomplete recording")
    releases = [r for r in row.get("releases", []) if r.get("status") in (None, "Official")
                and r.get("title") and MBID.fullmatch(r.get("id", ""))]
    release = min(releases, key=lambda r: (
        bool((r.get("release-group") or {}).get("secondary-types")),
        (r.get("release-group") or {}).get("primary-type") != "Album",
        r.get("date") or "9999", r["id"]), default={})
    return {
        "id": row["id"], "artist": artist, "title": row["title"],
        "first_artist": credits[0].get("name") or credits[0]["artist"]["name"],
        "artist_ids": [c["artist"]["id"] for c in credits if c.get("artist", {}).get("id")],
        "album": release.get("title", ""), "release": release.get("id", ""),
        "date": release.get("date") or "", "version": row.get("disambiguation") or "",
        "duration": round((row.get("length") or 0) / 1000), "isrcs": codes(row.get("isrcs")),
        "links": [r["url"]["resource"] for r in row.get("relations", [])
                  if r.get("url", {}).get("resource") and not r.get("ended")],
    }


def virtual(track):
    title = track["title"]
    if track["version"]:
        title += " (" + track["version"] + ")"
    return {"id": PREFIX + track["id"], "title": title, "artist": track["artist"],
            "album": track["album"], "duration": track["duration"],
            "isDir": False, "isVideo": False, "type": "music", "mediaType": "song",
            "musicBrainzId": track["id"]}


def identity(tags):
    return (next(iter(tags.get("musicbrainz_trackid", [])), "").lower(),
            codes(tags.get("isrc", [])))


def read_tags(path):
    from mutagen import File, MutagenError
    try:
        audio = File(path, easy=True)
        if audio is not None:
            return (*identity(audio), audio.get("title", [""])[0])
    except (OSError, MutagenError, ValueError, IndexError):
        pass
    return "", [], ""


class Catalog:
    def __init__(self, database, library):
        self.database = database
        self.library = Path(library)
        self.lock = threading.Lock()
        self.next_call = 0
        with self.db() as db:
            db.executescript("""
                PRAGMA journal_mode=WAL;
                CREATE TABLE IF NOT EXISTS cache (key TEXT PRIMARY KEY, expires REAL, data TEXT);
                CREATE TABLE IF NOT EXISTS tracks (id TEXT PRIMARY KEY, data TEXT);
                CREATE TABLE IF NOT EXISTS files
                    (path TEXT PRIMARY KEY, stamp INTEGER, mbid TEXT, isrc TEXT, title TEXT);
                CREATE INDEX IF NOT EXISTS recording ON files(mbid);
                CREATE INDEX IF NOT EXISTS code ON files(isrc);
                CREATE TABLE IF NOT EXISTS jobs (id TEXT PRIMARY KEY, state TEXT, updated REAL);
                DELETE FROM cache WHERE expires < unixepoch();
            """)

    @contextmanager
    def db(self):
        with closing(sqlite3.connect(self.database)) as db, db:
            yield db

    def musicbrainz(self, path, params, ttl):
        key = path + "?" + urlencode({"fmt": "json", **params})
        with self.lock:
            with self.db() as db:
                row = db.execute("SELECT data FROM cache WHERE key=? AND expires>?",
                                 (key, time.time())).fetchone()
            if row:
                return json.loads(row[0])
            time.sleep(max(0, self.next_call - time.monotonic()))
            self.next_call = time.monotonic() + 1.1
            result = fetch_json("https://musicbrainz.org/ws/2/" + key)
            with self.db() as db:
                db.execute("DELETE FROM cache WHERE expires < ?", (time.time(),))
                db.execute("INSERT OR REPLACE INTO cache VALUES (?, ?, ?)",
                           (key, time.time() + ttl, json.dumps(result)))
            return result

    def search(self, query):
        # Treat a player's input as words, never as a Lucene expression.
        words = re.findall(r"\w+", query)[:16]
        if not words:
            return []
        # The default recording search field only looks at titles. Clients
        # put artist, album and title into the same search box.
        expression = " AND ".join(
            f'(recording:"{word}" OR artist:"{word}" OR release:"{word}")' for word in words)
        result = self.musicbrainz("recording", {"query": expression, "limit": 50}, 3600)
        tracks = {}
        for row in result.get("recordings", []):
            try:
                item = recording(row)
            except (KeyError, TypeError, ValueError):
                continue
            tracks[item["id"]] = item
        with self.db() as db:
            db.executemany("INSERT OR IGNORE INTO tracks VALUES (?, ?)",
                           [(k, json.dumps(t)) for k, t in tracks.items()])
        return list(tracks.values())

    def lookup(self, key):
        with self.db() as db:
            row = db.execute("SELECT data FROM tracks WHERE id=?", (key,)).fetchone()
        return json.loads(row[0]) if row else None

    def details(self, key):
        item = recording(self.musicbrainz("recording/" + key,
            {"inc": "artists+isrcs+url-rels+releases+release-groups"}, 86400))
        if item["id"] != key:
            raise ValueError("Recording changed")
        with self.db() as db:
            db.execute("INSERT OR REPLACE INTO tracks VALUES (?, ?)", (key, json.dumps(item)))
        return item

    def scan(self):
        """Keep Deezer ISRCs even when a client or server omits them from search3."""
        with self.db() as db:
            old = dict(db.execute("SELECT path, stamp FROM files"))
        def unreadable(error):
            raise error

        for directory, _, names in os.walk(self.library / "Artists", onerror=unreadable):
            changes = []
            for name in names:
                path = Path(directory, name)
                if path.suffix.lower() not in AUDIO or path.is_symlink():
                    continue
                rel = str(path.relative_to(self.library))
                try:
                    stamp = path.stat().st_mtime_ns
                except FileNotFoundError:
                    continue
                if old.pop(rel, None) != stamp:
                    mbid, isrcs, title = read_tags(path)
                    changes.append((rel, stamp, mbid, isrcs[0] if isrcs else "", title))
            if changes:
                with self.db() as db:
                    db.executemany("INSERT OR REPLACE INTO files VALUES (?,?,?,?,?)", changes)
        with self.db() as db:
            db.executemany("DELETE FROM files WHERE path=?", [(p,) for p in old])

    def owned(self, item):
        with self.db() as db:
            matches = list(db.execute("SELECT path,title FROM files WHERE mbid=?", (item["id"],)))
            for code in item["isrcs"]:
                matches.extend(db.execute("SELECT path,title FROM files WHERE isrc=? AND mbid=''", (code,)))
        return {path: title for path, title in matches if (self.library / path).is_file()}

    def identities(self, songs):
        """Use local tags for matching only. Keep the API response intact."""
        enriched = []
        with self.db() as db:
            for song in songs:
                row = db.execute("SELECT mbid,isrc FROM files WHERE path=?", (song.get("path"),)).fetchone()
                if row:
                    song = dict(song)
                    if row[0]:
                        song["musicBrainzRecordingId"] = row[0]
                    if row[1]:
                        song["isrc"] = [row[1]]
                enriched.append(song)
        return enriched


def matches(item, song):
    mbid = song.get("musicBrainzRecordingId") or song.get("musicBrainzId")
    if mbid:
        return mbid.lower() == item["id"]
    isrcs = codes(song.get("isrc") or song.get("isrcs"))
    if isrcs and item["isrcs"]:
        return bool(set(isrcs).intersection(item["isrcs"]))
    # Untagged rips need all four fields. Never collapse versions on title alone.
    return (not item["version"] and bool(item["album"]) and item["duration"] > 0
            and abs(int(song.get("duration") or 0) - item["duration"]) <= 2
            and all(normalize(item[k]) == normalize(song.get(k) or "")
                    for k in ("title", "artist", "album")))
