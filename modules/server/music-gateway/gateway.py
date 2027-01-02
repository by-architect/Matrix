"""OpenSubsonic front end. Only Navidrome authenticates people and serves audio."""

from concurrent.futures import CancelledError, ThreadPoolExecutor, TimeoutError
from functools import lru_cache
import http.client
import json
import logging
import os
from pathlib import Path
import re
import socket
import threading
import time
from urllib.error import HTTPError
from urllib.parse import parse_qsl, urlencode, urlsplit
from urllib.request import build_opener, HTTPRedirectHandler, Request as WebRequest
import xml.etree.ElementTree as ET

from catalog import Catalog, MBID, PREFIX, USER_AGENT, matches, virtual

LOG = logging.getLogger("music-gateway")
NS = "http://subsonic.org/restapi"
ET.register_namespace("", NS)
ENDPOINT = re.compile(r"/rest/([a-zA-Z0-9]+)(?:\.view)?")
AUTH = {"u", "p", "s", "t", "apiKey", "v", "c"}
SONG_PARAMS = {
    "createPlaylist": {"songId"}, "updatePlaylist": {"songIdToAdd"},
    "savePlayQueue": {"id", "current"}, "savePlayQueueByIndex": {"id"},
    "scrobble": {"id"}, "star": {"id"}, "unstar": {"id"}, "setRating": {"id"},
    "getLyricsBySongId": {"id"}, "createBookmark": {"id"}, "deleteBookmark": {"id"},
}
HEADERS = {"content-type", "content-length", "content-disposition", "content-range",
           "accept-ranges", "cache-control", "etag", "last-modified", "retry-after"}
RESPONSE = "subsonic-response"


class Unavailable(Exception):
    pass


class ArchiveRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        url = urlsplit(newurl)
        host = url.hostname or ""
        if url.scheme != "https" or not (host == "archive.org" or host.endswith(".archive.org")
                                         or host == "coverartarchive.org"):
            return None
        return super().redirect_request(req, fp, code, msg, headers, newurl)


@lru_cache(maxsize=128)
def thumbnail(kind, key):
    if not MBID.fullmatch(key):
        return None
    url = f"https://coverartarchive.org/{kind}/{key}/front-250"
    try:
        with build_opener(ArchiveRedirect()).open(
                WebRequest(url, headers={"User-Agent": USER_AGENT}), timeout=4) as response:
            data = response.read(512 * 1024 + 1)
            if len(data) <= 512 * 1024:
                if data.startswith(b"\xff\xd8\xff"):
                    return data, "image/jpeg"
                if data.startswith(b"\x89PNG\r\n\x1a\n"):
                    return data, "image/png"
    except HTTPError as error:
        error.close()
        if error.code != 404:
            raise
    return None


class Request:
    def __init__(self, env):
        self.method = env["REQUEST_METHOD"]
        self.path = env["PATH_INFO"]
        self.headers = {name: env["HTTP_" + name.upper().replace("-", "_")]
                        for name in ("Authorization", "Range", "If-Range", "If-None-Match",
                                     "If-Modified-Since", "User-Agent")
                        if "HTTP_" + name.upper().replace("-", "_") in env}
        self.params = parse_qsl(env["QUERY_STRING"], keep_blank_values=True, max_num_fields=4096)
        if self.method == "POST":
            length = int(env.get("CONTENT_LENGTH") or 0)
            if length < 0 or length > 1024**2:
                raise ValueError("Invalid form length")
            if length:
                if env.get("CONTENT_TYPE", "").split(";")[0].lower() != "application/x-www-form-urlencoded":
                    raise ValueError("Expected form")
                self.params += parse_qsl(env["wsgi.input"].read(length).decode(),
                                         keep_blank_values=True, max_num_fields=4096)
        self.values = dict(self.params)
        for key in AUTH | {"f", "query", "songCount", "songOffset"}:
            if sum(k == key for k, _ in self.params) > 1:
                raise ValueError("Duplicate parameter")
        self.json = self.values.get("f") == "json"

    def auth(self):
        return [(k, v) for k, v in self.params if k in AUTH] + [("f", "json")]


class Navidrome:
    def __init__(self, port):
        self.port = port

    def open(self, req, params=None, endpoint=None):
        if endpoint:
            path, method = "/rest/" + endpoint + ".view", "GET"
            headers = {k: v for k, v in req.headers.items() if k in ("Authorization", "User-Agent")}
        else:
            path, method, headers = req.path, req.method, req.headers.copy()
        query = urlencode(req.params if params is None else params)
        body = None
        if method == "POST":
            headers["Content-Type"] = "application/x-www-form-urlencoded"
            body = query
        elif query:
            path += "?" + query
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        try:
            conn.request(method, path, body, headers)
            return conn, conn.getresponse()
        except Exception:
            conn.close()
            raise

    def call(self, req, endpoint, **fields):
        conn, response = self.open(req, req.auth() + list(fields.items()), endpoint)
        try:
            if response.status != 200:
                raise Unavailable()
            data = json.loads(response.read(8 * 1024**2))[RESPONSE]
            if data.get("status") != "ok":
                raise Unavailable()
            return data
        finally:
            response.close()
            conn.close()

    def proxy(self, req, start, params=None):
        conn, response = self.open(req, params)
        headers = [(k, v) for k, v in response.getheaders() if k.lower() in HEADERS]
        start(f"{response.status} {response.reason}", headers)

        def chunks():
            try:
                while block := response.read(65536):
                    yield block
            finally:
                response.close()
                conn.close()
        return chunks()


def send(start, body, mime, status="200 OK", extra=()):
    start(status, [("Content-Type", mime), ("Content-Length", str(len(body))),
                   ("Cache-Control", "no-store"), *extra])
    return [body]


def answer(req, start, song=None, error=None):
    base = {"status": "failed" if error else "ok", "version": "1.16.1"}
    key, value = ("error", {"code": 70, "message": error}) if error else ("song", song)
    if req.json:
        return send(start, json.dumps({RESPONSE: {**base, key: value}}).encode(), "application/json")
    root = ET.Element(RESPONSE, xmlns=NS, **base)
    child(root, key, value)
    return send(start, ET.tostring(root, encoding="utf-8"), "application/xml")


def child(parent, key, value):
    ET.SubElement(parent, key, {k: str(v).lower() if isinstance(v, bool) else str(v)
                               for k, v in value.items()})


def merge(raw, as_json, catalog, remote, offset, count):
    if as_json:
        doc = json.loads(raw)
        root = doc[RESPONSE]
        if root.get("searchResult3") is None:
            root["searchResult3"] = {}
        container = root["searchResult3"]
        if root.get("status") != "ok" or not isinstance(container, dict):
            return raw
        songs = container.get("song") or []
        local = songs
    else:
        root = ET.fromstring(raw)
        container = root.find("{*}searchResult3")
        if root.get("status") != "ok" or container is None:
            return raw
        songs = container.findall("{*}song")
        local = [s.attrib for s in songs]
    additions = []
    local = catalog.identities(local) if remote else local
    for item in remote:
        if len(songs) + len(additions) >= offset + count:
            break
        if not any(matches(item, song) for song in local):
            additions.append(virtual(item))
    first = max(0, offset - len(songs))
    LOG.info("search3: local=%d MusicBrainz=%d added=%d", len(songs[offset:offset + count]),
             len(remote), len(additions[first:]))
    if as_json:
        container["song"] = (songs + additions)[offset:offset + count]
        return json.dumps(doc).encode()
    for song in songs[:offset] + songs[offset + count:]:
        container.remove(song)
    for song in additions[first:]:
        child(container, "song", song)
    return ET.tostring(root, encoding="utf-8")


def install(item):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(450)
        sock.connect("/run/music-gateway-fetch.sock")
        sock.sendall(json.dumps(item, ensure_ascii=False).encode() + b"\n")
        with sock.makefile("rb") as reply:
            if reply.readline(32) != b"ok\n":
                raise Unavailable()


class Gateway:
    def __init__(self, nav, catalog, users, wait=45, admin=None):
        self.nav, self.catalog, self.users, self.wait = nav, catalog, users, wait
        self.admin = admin
        self.search_pool = ThreadPoolExecutor(max_workers=1)
        self.fetch_pool = ThreadPoolExecutor(max_workers=1)
        self.cover_slots = threading.BoundedSemaphore(4)
        self.latest_search = None
        self.lock = threading.Lock()
        self.pending = {}
        self.index_ready = threading.Event()

    def index(self):
        while True:
            try:
                self.catalog.scan()
                self.index_ready.set()
            except Exception as error:
                self.index_ready.clear()
                LOG.warning("Index refresh failed (%s)", type(error).__name__)
            time.sleep(300)

    def user(self, req):
        # Navidrome requires username on getUser. For an API key getUsers
        # returns the single account authenticated by the key.
        try:
            if req.values.get("u"):
                user = self.nav.call(req, "getUser", username=req.values["u"])["user"]
            elif req.values.get("apiKey"):
                user, = self.nav.call(req, "getUsers")["users"]["user"]
            else:
                return None
            if user["username"] in self.users or (
                    self.admin and user["username"] == self.admin and user.get("adminRole") is True):
                return user
        except (Unavailable, KeyError, TypeError, ValueError):
            pass
        return None

    def search_async(self, query):
        # Keep the last keystroke when a player sends a burst of searches.
        with self.lock:
            if self.latest_search:
                previous, future, cancelled = self.latest_search
                if previous == query and not future.done():
                    return future
                cancelled.set()
                future.cancel()
            cancelled = threading.Event()
            future = self.search_pool.submit(self.catalog.search, query, cancelled)
            self.latest_search = query, future, cancelled
            return future

    def selected_library(self, req):
        selected = [v for k, v in req.params if k == "musicFolderId"]
        if not selected:
            return True
        try:
            folders = self.nav.call(req, "getMusicFolders")["musicFolders"]["musicFolder"]
            return len(folders) == 1 and str(folders[0]["id"]) in selected
        except (KeyError, TypeError, Unavailable):
            return False

    def search(self, req, start):
        query = req.values.get("query", "").strip()
        count = int(req.values.get("songCount", "20"))
        offset = int(req.values.get("songOffset", "0"))
        if not 2 <= len(query) <= 160 or query in ('""', "**"):
            return self.nav.proxy(req, start)
        if not 0 < count <= 100 or not 0 <= offset <= 400:
            LOG.info("search3: local only (song page outside limits)")
            return self.nav.proxy(req, start)
        if not self.user(req):
            LOG.info("search3: local only (account not authorized for requests)")
            return self.nav.proxy(req, start)
        if not self.selected_library(req):
            LOG.info("search3: local only (library selection)")
            return self.nav.proxy(req, start)
        future = self.search_async(query)
        # Count local rows before the requested page so virtual songs never
        # repeat at the beginning of each subsequent page.
        params = [(k, v) for k, v in req.params if k not in ("songCount", "songOffset")]
        params.append(("songCount", str(offset + count)))
        conn, response = self.nav.open(req, params)
        try:
            raw = response.read(8 * 1024**2)
            mime = response.getheader("Content-Type", "application/json" if req.json else "application/xml")
            if response.status != 200:
                return send(start, raw, mime, f"{response.status} {response.reason}")
        finally:
            response.close()
            conn.close()
        try:
            remote = future.result(timeout=7)
        except CancelledError:
            remote = []
        except HTTPError as error:
            LOG.warning("search3: local only (MusicBrainz HTTP %d)", error.code)
            remote = []
        except Exception as error:
            LOG.warning("search3: local only (MusicBrainz %s)", type(error).__name__)
            remote = []
        try:
            body = merge(raw, req.json, self.catalog, remote, offset, count)
        except (ValueError, KeyError, TypeError, ET.ParseError):
            LOG.warning("search3: local only (unexpected response format)")
            return self.nav.proxy(req, start)
        return send(start, body, mime)

    def local(self, req, item):
        owned = self.catalog.owned(item)
        titles = dict.fromkeys([item["title"], *owned.values()])
        for title in titles:
            if title:
                result = self.nav.call(req, "search3", query=title, artistCount=0, albumCount=0, songCount=200)
                songs = (result.get("searchResult3") or {}).get("song") or []
                for song in self.catalog.identities(songs):
                    if matches(item, song):
                        return song["id"]
        if owned:
            # Indexed file on disk, still waiting for Navidrome or inaccessible
            # to this account. Neither case should start another download.
            raise Unavailable()
        return None

    def fetch(self, item):
        state = "failed"
        try:
            install(item)
            state = "published"
        finally:
            with self.catalog.db() as db:
                db.execute("UPDATE jobs SET state=?,updated=? WHERE id=?", (state, time.time(), item["id"]))

    def enqueue(self, item):
        key = item["id"]
        with self.lock, self.catalog.db() as db:
            self.pending = {k: f for k, f in self.pending.items() if not f.done()}
            if key in self.pending:
                return self.pending[key]
            row = db.execute("SELECT state,updated FROM jobs WHERE id=?", (key,)).fetchone()
            if row and row[0] == "published" and time.time() - row[1] < 600:
                return None
            if len(self.pending) >= 8 or (row and row[0] == "failed" and time.time() - row[1] < 60):
                raise Unavailable()
            db.execute("INSERT OR REPLACE INTO jobs VALUES (?, 'requested', ?)", (key, time.time()))
            self.pending[key] = self.fetch_pool.submit(self.fetch, item)
            return self.pending[key]

    def playable(self, req, item, user):
        local = self.local(req, item)
        if local:
            return local
        if not self.index_ready.is_set():
            raise Unavailable()
        info = self.catalog.details(item["id"])
        local = self.local(req, info)
        if local:
            return local
        future = self.enqueue(info)
        if future:
            future.result(timeout=self.wait)
        if user.get("adminRole"):
            try:
                self.nav.call(req, "startScan")
            except Unavailable:
                pass  # The normal watcher also picks up new files.
        for _ in range(12):
            local = self.local(req, info)
            if local:
                return local
            time.sleep(1)
        raise Unavailable()

    def translated(self, req, action):
        fields = SONG_PARAMS[action]
        ids = {v for k, v in req.params if k in fields and v.startswith(PREFIX)}
        if not ids or len(ids) > 100 or not self.user(req):
            return req.params
        aliases = {}
        for song_id in ids:
            item = self.catalog.lookup(song_id[len(PREFIX):])
            if item:
                local = self.local(req, item)
                if local:
                    aliases[song_id] = local
        return [(k, aliases.get(v, v) if k in fields else v) for k, v in req.params]

    def dispatch(self, env, start):
        endpoint = ENDPOINT.fullmatch(env["PATH_INFO"])
        if not endpoint or env["REQUEST_METHOD"] not in ("GET", "HEAD", "POST"):
            return send(start, b"", "text/plain", "404 Not Found")
        req = Request(env)
        action = endpoint[1]
        if req.values.get("f", "xml") not in ("xml", "json"):
            return self.nav.proxy(req, start)
        if action == "search3" and req.method != "HEAD":
            return self.search(req, start)
        if action in SONG_PARAMS:
            return self.nav.proxy(req, start, self.translated(req, action))
        song_id = req.values.get("id", "")
        if action not in ("getSong", "getCoverArt", "stream", "download") or not song_id.startswith(PREFIX):
            return self.nav.proxy(req, start)
        if sum(k == "id" for k, _ in req.params) != 1:
            raise ValueError("Duplicate song")
        user = self.user(req)
        if not user:
            return self.nav.proxy(req, start)
        key = song_id[len(PREFIX):]
        item = self.catalog.lookup(key) if MBID.fullmatch(key) else None
        if not item:
            return answer(req, start, error="Unknown recording")
        if action == "getSong":
            return answer(req, start, song=virtual(item))
        if action == "getCoverArt":
            if not self.cover_slots.acquire(timeout=1):
                raise Unavailable()
            try:
                cover = (thumbnail("release-group", item.get("group") or "")
                         or thumbnail("release", item["release"]))
            finally:
                self.cover_slots.release()
            if not cover:
                return send(start, b"", "text/plain", "404 Not Found")
            data, mime = cover
            start("200 OK", [("Content-Type", mime), ("Content-Length", str(len(data))),
                             ("Cache-Control", "private, max-age=86400")])
            return [b"" if req.method == "HEAD" else data]
        if not user.get(action + "Role"):
            return answer(req, start, error="Playback unavailable")
        if req.method == "HEAD":
            local = self.local(req, item)
            if not local:
                start("200 OK", [("Cache-Control", "no-store"), ("Content-Type", "application/octet-stream")])
                return []
        else:
            local = self.playable(req, item, user)
        return self.nav.proxy(req, start, [(k, local if k == "id" else v) for k, v in req.params])

    def __call__(self, env, start):
        try:
            return self.dispatch(env, start)
        except ValueError:
            return send(start, b"", "text/plain", "400 Bad Request")
        except (Unavailable, TimeoutError, OSError, http.client.HTTPException):
            return send(start, b"", "text/plain", "503 Service Unavailable", [("Retry-After", "10")])


if __name__ == "__main__":
    from waitress import serve

    logging.basicConfig()
    LOG.setLevel(logging.INFO)
    catalog = Catalog("/var/lib/music-gateway/catalog.sqlite", os.environ["MUSIC_LIBRARY"])
    credentials = os.environ.get("CREDENTIALS_DIRECTORY")
    admin = json.loads((Path(credentials) / "admin-user").read_text())["username"] if credentials else None
    app = Gateway(Navidrome(4533), catalog, json.loads(os.environ["MUSIC_USERS"]), admin=admin)
    threading.Thread(target=app.index, daemon=True).start()
    serve(app, host="127.0.0.1", port=4534, threads=12, max_request_body_size=1024**2,
          expose_tracebacks=False)
