"""Offline OpenSubsonic client, Navidrome server and provider fixtures."""

from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
from unittest.mock import patch
from urllib.error import HTTPError
from urllib.parse import urlencode, urlsplit, parse_qs
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "modules/server/music-gateway"))
import acquire
import catalog
import gateway
import playlists

ID = "12345678-1234-1234-1234-123456789abc"
ALBUM = "aaaaaaaa-1234-1234-1234-123456789abc"
ISRC = "USABC1234567"
OTHER = "22222222-1234-1234-1234-123456789abc"
SONG = {"id": ID, "length": 181000, "title": "Test & One", "isrcs": [ISRC],
        "artist-credit": [{"artist": {"name": "A", "id": OTHER}}],
        "releases": [{"title": "First", "id": ALBUM, "date": "2010-01-01"}]}
LOCAL = {"id": "owned", "title": "Test & One", "artist": "A", "album": "First", "duration": 181,
         "path": "Artists/A/First/Track.flac"}
VIRTUAL = "mb-" + ID
AUTH = {"u": "listener", "t": "fake-auth", "s": "salt", "v": "1.16.1", "c": "test"}


class Upstream(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        url = urlsplit(self.path)
        fields = parse_qs(url.query or self.rfile.read(int(self.headers.get("Content-Length", "0"))).decode())
        action = url.path.split("/")[-1].split(".")[0]
        self.server.calls.append((action, fields, self.headers))
        data = {"status": "ok", "version": "1.16.1"}
        status = 200
        if fields.get("t") != ["fake-auth"] and fields.get("apiKey") != ["test-key"]:
            data.update(status="failed", error={"code": 40})
        elif action in ("getUser", "getUsers"):
            user = {"username": fields.get("u", ["listener"])[0],
                    "streamRole": True, "downloadRole": self.server.download, "adminRole": self.server.admin}
            if action == "getUsers" and self.server.admin:
                data["users"] = {"user": [user]}
            elif action == "getUser" and fields.get("username") == [user["username"]]:
                data["user"] = user
            else:
                data.update(status="failed", error={"code": 50})
        elif action == "search3":
            self.server.searched.set()
            offset = int(fields.get("songOffset", [0])[0])
            count = int(fields.get("songCount", [20])[0])
            data["searchResult3"] = {"artist": [{"name": "A"}], "song": self.server.songs[offset:offset + count]}
        elif action == "getMusicFolders":
            data["musicFolders"] = {"musicFolder": [{"id": 1}]}
        elif action in ("stream", "download"):
            if fields.get("id") == ["owned"]:
                partial = self.headers.get("Range") == "bytes=1-3"
                self.send_response(206 if partial else 200)
                if partial:
                    self.send_header("Content-Range", "bytes 1-3/5")
                self.send_header("Content-Type", "audio/flac")
                self.end_headers()
                if self.command != "HEAD":
                    self.wfile.write(b"bcd" if partial else b"abcde")
                return
            data.update(status="failed", error={"code": 70})
        if fields.get("f") == ["json"]:
            result = json.dumps({gateway.RESPONSE: data}).encode()
            mime = "application/json"
        else:
            root = ET.Element(gateway.RESPONSE, xmlns=gateway.NS, status=data["status"])
            if "searchResult3" in data:
                container = ET.SubElement(root, "searchResult3")
                ET.SubElement(container, "artist", name="A")
                for song in data["searchResult3"]["song"]:
                    gateway.child(container, "song", song)
            result = ET.tostring(root)
            mime = "application/xml"
        self.send_response(status)
        self.send_header("Content-Type", mime)
        self.end_headers()
        self.wfile.write(result)

    do_POST = do_HEAD = do_GET


class ClientTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
        cls.server.searched = threading.Event()
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / "Artists").mkdir()
        self.server.calls, self.server.songs, self.server.download = [], [], True
        self.server.admin = True
        self.server.searched.clear()
        self.catalog = catalog.Catalog(self.root / "db", self.root)
        self.app = gateway.Gateway(gateway.Navidrome(self.server.server_port), self.catalog, ["listener"])
        self.app.index_ready.set()
        self.provider = patch.object(catalog, "fetch_json", side_effect=self.musicbrainz).start()
        self.worker = patch.object(gateway, "install", side_effect=self.publish).start()
        self.addCleanup(patch.stopall)
        self.addCleanup(self.app.fetch_pool.shutdown)
        self.addCleanup(self.app.search_pool.shutdown)

    def musicbrainz(self, url):
        self.assertNotIn("fake-auth", url)
        self.assertNotIn("listener", url)
        if "/recording/" in url:
            return SONG
        self.assertTrue(self.server.searched.wait(1))
        return {"recordings": [SONG, SONG, dict(SONG, id=OTHER, disambiguation="live", isrcs=[])]}

    def publish(self, track):
        self.assertEqual(track["id"], ID)
        self.server.songs = [dict(LOCAL, musicBrainzId=ID)]

    def request(self, action, method="GET", auth=AUTH, headers=None, **values):
        query = urlencode({"f": "json", **auth, **values}, doseq=True)
        body = query.encode() if method == "POST" else b""
        env = {"REQUEST_METHOD": method, "PATH_INFO": "/rest/" + action,
               "QUERY_STRING": "" if body else query, "CONTENT_LENGTH": str(len(body)),
               "CONTENT_TYPE": "application/x-www-form-urlencoded", "wsgi.input": io.BytesIO(body),
               **(headers or {})}
        status = []
        result = b"".join(self.app(env, lambda code, h: status.extend([code, dict(h)])))
        return status[0], status[1], result

    def api(self, action, **params):
        code, _, raw = self.request(action, **params)
        self.assertEqual(code, "200 OK")
        return json.loads(raw)[gateway.RESPONSE]

    def search(self, **fields):
        return self.api("search3.view", query="A test", **fields)["searchResult3"]["song"]

    def test_auth_first_no_query_or_worker_on_denial(self):
        self.assertEqual(self.api("search3", t="wrong", query="test")["error"]["code"], 40)
        self.assertEqual(self.api("stream", t="wrong", id=VIRTUAL)["error"]["code"], 40)
        self.assertEqual(self.search(u="other"), [])
        self.assertEqual(self.search(songCount=0), [])
        self.assertEqual(self.search(musicFolderId=2), [])
        self.api("search3", query='""')
        self.assertEqual(self.request("stream", id=[VIRTUAL, VIRTUAL])[0], "400 Bad Request")
        self.assertEqual(self.request("../app")[0], "404 Not Found")
        self.assertEqual(self.request("../auth/createAdmin", method="POST")[0], "404 Not Found")
        self.provider.assert_not_called()
        self.worker.assert_not_called()

    def test_only_the_verified_administrator_gets_the_extra_access(self):
        self.app.admin = "shared"
        self.assertEqual(self.search(u="different"), [])
        self.server.admin = False
        self.assertEqual(self.search(u="shared"), [])
        self.server.admin = True
        self.assertEqual(self.api("search3", query="A test", u="shared", t="wrong")["error"]["code"], 40)
        self.provider.assert_not_called()
        self.assertEqual(self.search(u="shared")[0]["id"], VIRTUAL)
        self.assertEqual(self.search()[0]["id"], VIRTUAL)

    def test_json_xml_form_api_key_pagination_and_cached_virtual_ids(self):
        self.server.songs = [dict(LOCAL, title="Unrelated")]
        rows = self.search(method="POST", songCount=2, auth={"apiKey": "test-key", "c": "test", "v": "1.16.1"})
        self.assertEqual([s["id"] for s in rows], ["owned", VIRTUAL])
        self.assertEqual(self.server.calls[0][0], "getUsers")
        self.assertEqual(self.search(songOffset=2, songCount=2)[0]["id"], "mb-" + OTHER)
        self.assertIn("live", self.search()[2]["title"])
        xml = ET.fromstring(self.request("search3", f="xml", query="A test", songOffset=1)[2])
        self.assertEqual(xml.find(".//{*}artist").get("name"), "A")
        self.assertEqual(xml.find(".//{*}song").get("id"), VIRTUAL)
        self.assertEqual(self.api("getSong.view", id=VIRTUAL)["song"]["artist"], "A")
        self.assertEqual(self.api("getSong", id="mb-invalid")["error"]["code"], 70)
        self.assertEqual(self.request("stream", method="HEAD", id=VIRTUAL)[0], "200 OK")
        self.assertEqual(self.search(musicFolderId="1")[1]["id"], VIRTUAL)
        self.provider.assert_called_once()
        self.worker.assert_not_called()

    def test_existing_deezer_file_matches_by_isrc_without_retagging(self):
        file = self.root / LOCAL["path"]
        file.parent.mkdir(parents=True)
        file.write_bytes(b"untouched")
        with patch.object(catalog, "read_tags", return_value=("", [ISRC], "Different title")) as tags:
            self.catalog.scan()
            self.catalog.scan()
            tags.assert_called_once()
        self.server.songs = [dict(LOCAL, title="Different title", artist="different tags")]
        self.assertEqual([s["id"] for s in self.search()], ["owned", "mb-" + OTHER])
        self.assertEqual(self.request("stream", id=VIRTUAL)[2], b"abcde")
        self.assertEqual(file.read_bytes(), b"untouched")
        self.worker.assert_not_called()
        self.provider.assert_called_once()

    def test_provider_failure_keeps_local_audio_and_forwards_range(self):
        self.provider.side_effect = OSError()
        self.server.songs = [LOCAL]
        self.assertEqual(self.search(), [LOCAL])
        status, headers, body = self.request("stream.view", id="owned", format="mp3",
            headers={"HTTP_RANGE": "bytes=1-3", "HTTP_REMOTE_USER": "spoof", "HTTP_X_FORWARDED_USER": "spoof"})
        self.assertEqual((status, body, headers["Content-Range"]), ("206 Partial Content", b"bcd", "bytes 1-3/5"))
        self.assertNotIn("Remote-User", self.server.calls[-1][2])
        self.assertNotIn("X-Forwarded-User", self.server.calls[-1][2])
        self.assertEqual(self.server.calls[-1][1]["format"], ["mp3"])
        self.api("updatePlaylist", method="POST", songIdToAdd=["a", "b"])
        self.assertEqual(self.server.calls[-1][1]["songIdToAdd"], ["a", "b"])

    def test_rufin_live_search_retries_busy_provider_without_logging_private_data(self):
        self.app.admin = "shared"
        self.provider.side_effect = [
            HTTPError("https://example.invalid/private", 503, "busy", {"Retry-After": "1"}, None),
            {"recordings": [SONG]},
        ]
        fields = dict(c="Rufin", u="shared", query="private query", musicFolderId=1,
                      songCount=100, artistCount=100, albumCount=100,
                      songOffset=0, artistOffset=0, albumOffset=0)
        with self.assertLogs(gateway.LOG, "INFO") as logs:
            result = self.api("search3.view", **fields)
            self.assertEqual(self.api("search3.view", **fields), result)
        self.assertEqual(result["searchResult3"]["song"][0]["id"], VIRTUAL)
        self.assertEqual(self.provider.call_count, 2)
        self.worker.assert_not_called()
        messages = " ".join(logs.output)
        self.assertIn("HTTP 503", messages)
        self.assertIn("added=1", messages)
        for private in ("private", "shared", "fake-auth"):
            self.assertNotIn(private, messages)

    def test_exact_recording_with_isrc_before_remixes_and_compilations(self):
        self.provider.return_value = {"recordings": [
            dict(SONG, id=OTHER, title="Test & One (Remix)"),
            dict(SONG, id=ALBUM, isrcs=[]), SONG]}
        self.provider.side_effect = None
        tracks = self.api("search3", query="A Test One")["searchResult3"]["song"]
        self.assertEqual(tracks[0]["id"], VIRTUAL)
        self.assertEqual(tracks[0]["coverArt"], VIRTUAL)
        self.assertEqual(len(tracks), 3)

    def test_cover_art_uses_only_known_ids_and_no_player_secrets(self):
        self.search()
        gateway.thumbnail.cache_clear()
        self.addCleanup(gateway.thumbnail.cache_clear)
        jpeg = b"\xff\xd8\xffexample"
        with patch.object(gateway, "build_opener") as build:
            opener = build.return_value
            self.api("getCoverArt", id=VIRTUAL, u="other")
            self.api("getCoverArt", id="mb-" + ALBUM)
            opener.open.assert_not_called()
            opener.open.return_value = io.BytesIO(jpeg)
            status, headers, body = self.request("getCoverArt.view", id=VIRTUAL)
            self.assertEqual((status, headers["Content-Type"], body), ("200 OK", "image/jpeg", jpeg))
            self.assertEqual(self.request("getCoverArt", id=VIRTUAL, method="HEAD")[2], b"")
            opener.open.assert_called_once()
            request = opener.open.call_args.args[0]
            self.assertEqual(request.full_url, f"https://coverartarchive.org/release/{ALBUM}/front-250")
            self.assertEqual(request.header_items(), [("User-agent", catalog.USER_AGENT)])
            opener.open.return_value = io.BytesIO(b"<html>error</html>")
            self.assertIsNone(gateway.thumbnail("release", OTHER))
        redirects = gateway.ArchiveRedirect()
        self.assertIsNone(redirects.redirect_request(None, None, 302, "", {}, "https://example.invalid/"))

    def test_musicbrainz_cooldown_keeps_local_and_cached_results_available(self):
        self.search()
        self.server.songs = [LOCAL]
        self.catalog.next_call = 0
        self.provider.side_effect = HTTPError("https://example.invalid", 429, "slow down",
                                              {"Retry-After": "30"}, None)
        with self.assertLogs(gateway.LOG, "WARNING") as logs:
            for term in ("different", "another"):
                self.assertEqual(self.api("search3", query=term)["searchResult3"]["song"], [LOCAL])
        self.assertIn("HTTP 429", logs.output[0])
        self.assertEqual(self.search()[1]["id"], "mb-" + OTHER)
        self.assertEqual(self.provider.call_count, 2)

    def test_busy_detail_lookup_needs_a_cached_recording_code(self):
        self.search()
        self.catalog.next_call = 0
        self.provider.side_effect = HTTPError("https://example.invalid", 503, "busy",
                                              {"Retry-After": "20"}, None)
        self.assertEqual(self.catalog.details(ID)["isrcs"], [ISRC])
        with self.assertRaises(TimeoutError):
            self.catalog.details(OTHER)
        self.catalog.next_call = 0
        self.provider.side_effect = HTTPError("https://example.invalid", 404, "missing", {}, None)
        with self.assertRaises(HTTPError):
            self.catalog.details(ID)

    def test_typing_replaces_a_search_before_it_retries(self):
        started = threading.Event()
        release = threading.Event()
        def busy(url):
            if "previous" in url:
                started.set()
                release.wait(2)
                raise HTTPError(url, 503, "busy", {"Retry-After": "1"}, None)
            return {"recordings": [SONG]}
        self.provider.side_effect = busy
        previous = self.app.search_async("previous")
        self.assertTrue(started.wait(1))
        latest = self.app.search_async("latest")
        release.set()
        with self.assertRaises(gateway.CancelledError):
            previous.result(timeout=2)
        self.assertEqual(latest.result(timeout=3)[0]["id"], ID)
        self.assertEqual(self.provider.call_count, 2)

    def test_publish_once_for_overlapping_streams_then_play_offline(self):
        self.search()
        self.catalog.next_call = 0
        self.server.download = False
        self.assertIn("error", self.api("download", id=VIRTUAL))
        self.worker.assert_not_called()
        self.server.download = True
        def slow(track):
            time.sleep(.1)
            self.publish(track)
        self.worker.side_effect = slow
        with ThreadPoolExecutor(max_workers=2) as pool:
            replies = list(pool.map(lambda action: self.request(action, id=VIRTUAL), ["stream", "download"]))
        self.assertEqual([r[2] for r in replies], [b"abcde", b"abcde"])
        self.worker.assert_called_once()
        self.assertEqual(self.provider.call_count, 2)
        self.provider.side_effect = OSError()
        self.assertEqual(self.request("download", id=VIRTUAL)[2], b"abcde")
        self.assertEqual(self.server.calls[-1][1]["id"], ["owned"])
        self.api("updatePlaylist", method="POST", songIdToAdd=[VIRTUAL, "another"])
        self.assertEqual(self.server.calls[-1][1]["songIdToAdd"], ["owned", "another"])
        self.worker.assert_called_once()

    def test_timeout_does_not_cancel_or_duplicate_the_worker(self):
        self.search()
        self.catalog.next_call = self.app.wait = 0
        done = threading.Event()
        self.worker.side_effect = lambda track: done.wait(2)
        try:
            for _ in range(2):
                code, headers, _ = self.request("stream", id=VIRTUAL)
                self.assertEqual((code, headers["Retry-After"]), ("503 Service Unavailable", "10"))
        finally:
            done.set()
        self.app.fetch_pool.shutdown()
        self.worker.assert_called_once()
        self.assertIsNone(self.app.enqueue(catalog.recording(SONG)))

    def test_no_install_while_library_or_backend_unavailable(self):
        self.search()
        self.app.index_ready.clear()
        self.assertTrue(self.request("stream", id=VIRTUAL)[0].startswith("503"))
        self.app.index_ready.set()
        self.provider.side_effect = OSError("offline")
        self.catalog.next_call = 0
        self.assertTrue(self.request("stream", id=VIRTUAL)[0].startswith("503"))
        self.worker.assert_not_called()


class WorkerTests(unittest.TestCase):
    def setUp(self):
        self.song = catalog.recording(SONG)
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / "Artists").mkdir()
        self.file = self.root / "a.flac"
        self.file.write_bytes(b"complete")

    def test_storage_manager_fetch_only_stages_one_provider_id(self):
        scripts = subprocess.check_output([
            "nix-instantiate", "--store", "dummy://", "--eval", "--raw", "-E",
            'let music = import ./matrix/home/storage-manager/music-script.nix { }; '
            'yt = import ./matrix/home/storage-manager/youtube-script.nix { }; in music + yt',
        ], cwd=ROOT, text=True)
        setup = """
            set -eu
            ensure_dir() { mkdir -p "$1"; }
            flock() { :; }
            fail() { return 1; }
            SM_STATE_DIR="$PWD/state"
            SM_DEEMIX_DIR="$SM_STATE_DIR/deemix"
            mkdir -p "$SM_DEEMIX_DIR"
            echo fixture > "$SM_DEEMIX_DIR/.arl"
            SM_BITRATE=flac
            SM_YT_CLIENTS=web
            SM_YT_FORMAT=opus
            SM_FIND_ARGS=( -name '*.opus' )
            deemix() {
              [ "$5" = 'https://www.deezer.com/track/123' ]
              echo complete > "$4/deezer.flac"
            }
            yt-dlp() {
              [[ "${!#}" = 'https://www.youtube.com/watch?v=AbCd12345_-' ]]
              echo complete > "$PWD/stage/youtube.opus"
            }
            music_dispatch fetch "$@"
        """
        stage = self.root / "stage"
        stage.mkdir()
        for provider, key, expected in (("deezer", "123", "deezer.flac"), ("youtube", "AbCd12345_-", "youtube.opus"),
                                         ("youtube", "https://example.invalid", None), ("deezer", "../1", None)):
            with self.subTest(provider=provider, key=key):
                proc = subprocess.run(["bash", "-c", scripts + setup, "sm", provider, key, str(stage)],
                                      cwd=self.root, capture_output=True, text=True)
                self.assertEqual(proc.returncode == 0, bool(expected), proc.stderr)
                if expected:
                    self.assertEqual((stage / expected).read_text(), "complete\n")
                    (stage / expected).unlink()
                    (stage / ".fetch.log").unlink()

    def test_match_and_resolve_never_follow_untrusted_links(self):
        self.assertFalse(catalog.matches(self.song, dict(LOCAL, musicBrainzId=OTHER)))
        self.assertFalse(catalog.matches(self.song, dict(LOCAL, isrc=["GBABC1234567"])))
        self.assertFalse(catalog.matches(self.song, dict(LOCAL, title="Test & One (live)")))
        self.song["links"] = ["https://example.invalid/track/123", "https://deezer.com@evil.test/track/1",
                              "https://www.deezer.com/en/track/42"]
        with patch.object(acquire, "fetch_json", return_value={"id": 42, "isrc": ISRC, "duration": 181}) as api:
            self.assertEqual(acquire.resolve(self.song), ("deezer", "42", ISRC))
            api.assert_called_once_with("https://api.deezer.com/track/42")
        with patch.object(acquire, "fetch_json", side_effect=OSError()), \
                patch.object(acquire, "youtube") as video, self.assertRaises(OSError):
            acquire.resolve(self.song)
        video.assert_not_called()

    def test_youtube_requires_clear_recording_match(self):
        data = {"id": "A_b-1234567", "channel": "A - Topic", "title": SONG["title"], "duration": 182}
        with patch.object(acquire, "fetch_json", return_value={"error": {"code": 800}}) as api, \
                patch.object(subprocess, "run") as run:
            run.return_value.stdout = json.dumps({"entries": [dict(data, title="Cover"), data]})
            self.assertEqual(acquire.resolve(self.song), ("youtube", data["id"], ""))
            api.assert_called_once_with("https://api.deezer.com/track/isrc:" + ISRC)
            run.return_value.stdout = json.dumps({"entries": [data, dict(data, id="aabbccddeef")]})
            with self.assertRaises(ValueError):
                acquire.resolve(self.song)
            self.song["version"] = "live"
            self.assertIsNone(acquire.youtube(self.song))

    def test_unlinked_recording_accepts_only_one_matching_deezer_isrc(self):
        song = dict(self.song, isrcs=[])
        row = dict(id=42, artist={"name": "A"}, title=song["title"], duration=181, isrc=ISRC)
        results = [dict(row, title="Test & One (Remix)"), dict(row, duration=190),
                   dict(row, artist={"name": "Cover"}), row, dict(row, id=43, album={"title": "First"})]
        with patch.object(acquire, "fetch_json", return_value={"data": results}) as api, \
                patch.object(acquire, "youtube", return_value=None) as video:
            self.assertEqual(acquire.resolve(song), ("deezer", "43", ISRC))
            self.assertIn("q=A+Test+%26+One", api.call_args.args[0])
            video.assert_not_called()
            results.append(dict(row, id=44, isrc="GBABC1234567"))
            with self.assertRaises(acquire.Rejected):
                acquire.resolve(song)
            self.assertIsNone(acquire.deezer_search(dict(song, version="live")))
            self.assertIsNone(acquire.deezer_search(dict(song, duration=0)))

    def test_private_playlist_view_preserves_mpd_files_and_refreshes_changes(self):
        source = self.root / "playlists"
        target = self.root / "view"
        source.mkdir()
        target.mkdir()
        data = (b"\xef\xbb\xbfArtists/A.flac\r\n#EXTINF:0,A\r\nArtists/A.flac\n"
                b"../Artists/B.opus\n/other/file.mp3\n")
        original = source / "test.m3u8"
        original.write_bytes(data)
        (source / "link.m3u").symlink_to(original)
        playlists.refresh(source, target)
        converted, = target.iterdir()
        self.assertEqual(original.read_bytes(), data)
        self.assertEqual(converted.read_bytes(), data.replace(b"Artists/A", b"../Artists/A"))
        before = converted.stat().st_ino
        playlists.refresh(source, target)
        self.assertEqual(converted.stat().st_ino, before)
        original.write_bytes(b"Artists/B.opus")
        playlists.refresh(source, target)
        self.assertEqual(converted.read_bytes(), b"../Artists/B.opus")
        original.unlink()
        playlists.refresh(source, target)
        self.assertFalse(converted.exists())

    def test_publish_never_overwrites_or_follows_symlinks(self):
        acquire.publish(self.file, self.root, self.song)
        target, = list((self.root / "Artists/A/First").iterdir())
        self.assertEqual(target.read_bytes(), b"complete")
        self.file.write_bytes(b"different")
        with self.assertRaises(FileExistsError):
            acquire.publish(self.file, self.root, self.song)
        self.assertEqual(target.read_bytes(), b"complete")
        self.assertEqual(list(target.parent.iterdir()), [target])
        (self.root / "Artists/B").symlink_to(self.root)
        with self.assertRaises(OSError):
            acquire.publish(self.file, self.root, dict(self.song, first_artist="B"))
        self.assertFalse((self.root / "First").exists())
        with self.assertRaises(ValueError):
            acquire.acquire(self.song, self.root, "/no/such/sm")

    def test_staging_tags_and_decode_before_publication(self):
        class Audio(dict):
            info = types.SimpleNamespace(length=181)
            tags = {}
            def save(self):
                self.update({k: [v] for k, v in self.items() if isinstance(v, str)})
        audio = Audio(isrc=[ISRC])
        calls = []
        def run(args, **kwargs):
            calls.append(args)
            if args[0] == "sm":
                Path(args[-1], "song.flac").write_bytes(b"test")
        with patch.dict(sys.modules, mutagen=types.SimpleNamespace(File=lambda *a, **kw: audio)), \
                patch.object(acquire, "resolve", return_value=("deezer", "42", ISRC)), \
                patch.object(os.path, "ismount", return_value=True), patch.object(subprocess, "run", run), \
                patch.object(acquire.shutil, "disk_usage", return_value=types.SimpleNamespace(free=3 * 1024**3)):
            acquire.acquire(self.song, self.root, "sm")
            self.assertEqual(audio["musicbrainz_trackid"], [ID])
            self.assertEqual(audio["musicbrainz_albumid"], [ALBUM])
            self.assertEqual(calls[0][:-1], ["sm", "music", "fetch", "deezer", "42"])
            self.assertFalse(Path(calls[0][-1]).exists())
            self.assertIn("-xerror", calls[1])
            self.assertEqual(len(list((self.root / "Artists").rglob("*.flac"))), 1)
            audio.info.length = 15
            with self.assertRaises(ValueError):
                acquire.acquire(self.song, self.root, "sm")


if __name__ == "__main__":
    unittest.main()
