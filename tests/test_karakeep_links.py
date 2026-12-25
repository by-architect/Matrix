"""Check the Matrix collector's Karakeep requests without a server or a vault."""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
from types import ModuleType
import unittest
from unittest.mock import MagicMock, Mock, patch


ROOT = Path(__file__).resolve().parents[1]


def load(path):
    source = subprocess.check_output([
        "nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--json", "-E",
        f"import ./modules/server/{path}.nix {{ pkgs.writeText = _: text: text; }}",
    ], cwd=ROOT)
    module = ModuleType(path)
    exec(compile(json.loads(source), path, "exec"), module.__dict__)
    return module


with patch.dict(sys.modules, requests=Mock(), psycopg2=Mock()), patch.object(sys, "path", sys.path.copy()):
    sys.path.insert(0, str(ROOT / "modules/server/synapse"))
    sys.modules["karakeep_client"] = load("karakeep/karakeep-client-lib")
    sys.modules["message_log"] = message_log = load("synapse/message-log-script")
    import nextcloud_media
    collector = load("synapse/karakeep-links-script")


class CollectorTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.state_path = self.root / "state.db"
        self.db = collector.open_state(self.state_path)
        self.addCleanup(self.db.close)
        store = self.root / "store"
        for path in (store / "local_content/ab/cd/ef", store / "remote_content/remote.invalid/re/mo/teid"):
            path.parent.mkdir(parents=True)
            path.write_bytes(b"sample")
        self.cfg = {
            "rooms": ["Photos"], "localServers": ["example.invalid"], "mediaStore": str(store),
            "fileInto": "both", "tagPrefix": "room: ", "listPrefix": "room: ",
            "httpTimeout": 15, "intervalSeconds": 60, "nextcloudUrl": None,
        }
        self.conn = MagicMock()
        self.cursor = self.conn.cursor.return_value.__enter__.return_value
        self.cursor.fetchone.return_value = ("image/png", "lake.png")
        self.client = collector.Karakeep("https://keep.example.invalid", "", 10)
        self.client.lists["room: Photos"] = "photos"
        self.client.session = Mock()
        self.client.session.post.return_value.json.return_value = {"assetId": "upload", "id": "saved"}
        self.seen = set()

    def collect(self, room="Photos", event_id="$event", **fields):
        self.client.session.reset_mock()
        content = {"msgtype": "m.image", "url": "mxc://example.invalid/abcdef", **fields}
        self.row = (1, event_id, "!room:example.invalid", "sender", json.dumps({"content": content}),
                    room, None, 1_700_000_000_000)
        collector.handle_event(self.cfg, self.conn, self.client, self.seen, self.row, self.db)
        collector.kv_set(self.db, "stream_ordering", self.row[0])
        return [call.kwargs["json"] for call in self.client.session.post.call_args_list
                if call.args[0].endswith("/bookmarks")]


class PictureBookmarks(CollectorTest):
    def test_caption_and_links_stay_with_the_room(self):
        caption = "Sunrise 🌅\nhttps://example.invalid/trail"
        message = dict(filename="lake.png", body=caption, formatted_body="<b>Sunrise</b>")
        self.assertEqual(self.collect(**message), [
            {"type": "asset", "assetId": "upload", "assetType": "image",
             "fileName": "lake.png", "note": caption},
            {"type": "link", "url": "https://example.invalid/trail"},
        ])
        posts = self.client.session.post
        tags = [call.kwargs["json"] for call in posts.call_args_list if call.args[0].endswith("/tags")]
        self.assertEqual(tags, [{"tags": [{"tagName": "room: Photos"}]}] * 2)
        self.assertEqual(self.client.session.put.call_count, 2)
        self.collect(**message)
        posts.assert_not_called()

    def test_bridge_title_with_name_only_on_the_upload(self):
        picture, = self.collect(body="From the north shore")
        self.assertEqual(picture["note"], "From the north shore")

    def test_reposted_picture_gets_its_own_caption(self):
        first, = self.collect(event_id="$one", filename="lake.png", body="First visit")
        second, = self.collect(event_id="$two", filename="lake.png", body="Second visit")
        self.assertEqual([first["note"], second["note"]], ["First visit", "Second visit"])

    def test_filenames_and_empty_bodies_are_not_notes(self):
        cases = [{"body": "lake.png"}, {"filename": "lake.png", "body": "lake.png"},
                 {"filename": "lake.png", "body": " \n "}, {"filename": "lake.png", "body": None}]
        for index, fields in enumerate(cases):
            with self.subTest(fields=fields):
                picture, = self.collect(event_id=f"${index}", **fields)
                self.assertEqual(picture["assetType"], "image")
                self.assertNotIn("note", picture)

    def test_remote_picture_sent_as_file_without_an_upload_name(self):
        self.cursor.fetchone.return_value = ("image/png", None, "remoteid")
        picture, = self.collect(msgtype="m.file", url="mxc://remote.invalid/abcdef",
                                filename="Lake view.png", body="From the north shore")
        self.assertEqual(picture["fileName"], "Lake_view.png")
        self.assertEqual(picture["note"], "From the north shore")

    def test_long_caption_keeps_the_picture_and_does_not_split_an_emoji(self):
        prefix = "a" * 49_999
        with self.assertLogs("karakeep", level="WARNING"):
            picture, = self.collect(filename="lake.png", body=prefix + "🌅")
        self.assertEqual(picture["note"], prefix)

    def test_pdf_stays_unchanged(self):
        self.cursor.fetchone.return_value = ("application/pdf", "map.pdf")
        document, = self.collect(msgtype="m.file", filename="map.pdf", body="A map")
        self.assertEqual(document, {"type": "asset", "assetId": "upload",
                                    "assetType": "pdf", "fileName": "map.pdf"})

    def test_unselected_rooms_and_encrypted_pictures_are_skipped(self):
        self.collect(room="Elsewhere", filename="lake.png", body="A view")
        self.client.session.post.assert_not_called()
        self.collect(url=None, file={"url": "mxc://example.invalid/abcdef"}, filename="lake.png", body="A view")
        self.conn.cursor.assert_not_called()
        self.client.session.post.assert_not_called()


class NextcloudBookmarks(CollectorTest):
    def setUp(self):
        super().setUp()
        self.storage = self.root / "Cloud files"
        self.archive = self.storage / "Pictures" / "room media"
        self.cfg.update(nextcloudUrl="https://cloud.example.invalid:8001/",
                        mediaPath=str(self.archive), sources={"sms": "^@example_"})
        self.cursor.fetchall.return_value = []
        self.cursor.fetchone.return_value = ("image/png", 6, "lake.png")
        self.mounts = [{"Type": "bind", "Source": str(self.storage),
                        "Destination": "/var/www/html/data/sample/files"}]
        self.info = "lake.png\n  fileid: 421\n  mimetype: image/png\n"
        self.docker = self.enterContext(patch("subprocess.run", side_effect=self.run_docker))

    def run_docker(self, args, **kwargs):
        if args[1] == "inspect":
            return Mock(stdout=json.dumps(self.mounts))
        if "files:scan" in args:
            return Mock(stdout="")
        if "info:file" in args:
            return Mock(stdout=self.info)
        raise AssertionError(args)

    def assert_no_upload(self):
        for call in self.client.session.post.call_args_list:
            self.assertNotIn("files", call.kwargs)
            self.assertFalse(call.args[0].endswith("/assets"))

    def test_every_kind_of_attachment_is_a_private_link_with_its_caption(self):
        cases = [("m.image", "image/png", "lake.png"), ("m.video", "video/mp4", "walk.mp4"),
                 ("m.audio", "audio/ogg", "birds.ogg"), ("m.file", "application/pdf", "map.pdf"),
                 ("m.file", "application/octet-stream", "route.bin")]
        for number, (msgtype, mime, name) in enumerate(cases):
            with self.subTest(name=name):
                self.cursor.fetchone.return_value = (mime, 6, name)
                caption = "Trip 🌅\nhttps://example.invalid/trail"
                self.assertEqual(self.collect(event_id=f"$file{number}", msgtype=msgtype,
                                              filename=name, body=caption), [
                    {"type": "link", "url": "https://cloud.example.invalid:8001/index.php/f/421",
                     "title": name, "note": caption},
                    {"type": "link", "url": "https://example.invalid/trail"},
                ])
                self.assertEqual(self.client.session.put.call_count, 2)
                self.assertIn("matrix/Photos/", self.docker.call_args.args[0][-1])
                self.assert_no_upload()

    def test_existing_remote_archive_is_reused_and_only_that_file_is_scanned(self):
        self.cursor.fetchone.return_value = ("video/mp4", 6, "Lake walk.mp4", "remoteid")
        self.cursor.fetchall.return_value = [("!room:example.invalid",)]
        url = "mxc://remote.invalid/abcdef"
        content = {"msgtype": "m.video", "body": "Lake walk.mp4", "url": url}
        record = {"bridge": "sms", "room": "Photos", "event_id": "$event", "epoch": 1_700_000_000}
        path, *_ = message_log.save_media(self.cfg, self.conn, content, record)
        self.assertEqual(Path(path).read_bytes(), b"sample")
        with patch("shutil.copy2") as copy:
            bookmark, = self.collect(**content)
        copy.assert_not_called()
        self.assertNotIn("note", bookmark)
        self.assert_no_upload()
        target = "/sample/files/Pictures/room media/sms/Photos/" + Path(path).name
        commands = [call.args[0] for call in self.docker.call_args_list]
        self.assertEqual(commands[1][-3:], ["files:scan", "--path", target])
        self.assertEqual(commands[2][-2:], ["info:file", target])
        self.assertTrue(all("matrix-server-nextcloud" in command for command in commands))

    def test_unnamed_upload_gets_a_playable_extension_and_reuses_older_copies(self):
        self.cursor.fetchone.return_value = ("video/mp4", 6, None)
        self.collect(msgtype="m.video", body="walk.mp4")
        saved, = self.archive.rglob("*.mp4")
        self.assertTrue(self.docker.call_args.args[0][-1].endswith(saved.name))
        old = saved.with_suffix("")
        saved.rename(old)
        self.seen.clear()
        self.collect(msgtype="m.video", body="walk.mp4")
        self.assertTrue(self.docker.call_args.args[0][-1].endswith(old.name))
        self.assertFalse(saved.exists())

    def test_lookup_failure_survives_restart_without_reposting_caption_links(self):
        self.info = "no file id"
        with self.assertLogs("karakeep-links", level="WARNING"):
            links = self.collect(filename="lake.png", body="See https://example.invalid/trail")
        self.assertEqual(links, [{"type": "link", "url": "https://example.invalid/trail"}])
        self.assert_no_upload()
        self.db.close()
        self.db = collector.open_state(self.state_path)
        self.addCleanup(self.db.close)
        self.assertEqual(self.db.execute("SELECT ordering FROM pending_media").fetchall(), [(1,)])
        self.db.execute("UPDATE pending_media SET due=0")
        self.client.session.reset_mock()
        self.info = "  fileid: 101\n"
        self.cursor.fetchall.side_effect = [[self.row], []]
        collector.retry_media(self.cfg, self.db, self.conn, self.client, set())
        self.assertEqual(self.db.execute("SELECT * FROM pending_media").fetchall(), [])
        posts = [call.kwargs["json"] for call in self.client.session.post.call_args_list
                 if call.args[0].endswith("/bookmarks")]
        self.assertEqual(posts, [{"type": "link", "url": "https://cloud.example.invalid:8001/index.php/f/101",
                                  "title": "lake.png", "note": "See https://example.invalid/trail"}])
        self.assert_no_upload()

    def test_hidden_or_ambiguous_archives_never_produce_links(self):
        path = self.storage / "Pictures/hidden.png"
        path.parent.mkdir(parents=True)
        path.touch()
        hidden = {"Type": "bind", "Source": str(self.root / "empty"),
                  "Destination": "/var/www/html/data/sample/files/Pictures"}
        second = dict(self.mounts[0], Destination="/var/www/html/data/other/files")
        for mounts in ([], self.mounts + [hidden], self.mounts + [second]):
            with self.assertRaises(ValueError):
                nextcloud_media.files_path(path, mounts)

    def test_no_access_for_encrypted_or_unselected_files_and_wait_for_missing_media(self):
        self.collect(file={"url": "mxc://example.invalid/abcdef"}, body="Encrypted")
        self.collect(room="Private", body="Private")
        self.conn.cursor.assert_not_called()
        self.cursor.fetchone.return_value = None
        with self.assertLogs("karakeep-links", level="WARNING"):
            self.collect(body="Pending")
        self.assertEqual(self.db.execute("SELECT ordering FROM pending_media").fetchall(), [(1,)])
        self.docker.assert_not_called()
        self.client.session.post.assert_not_called()

    def test_plain_web_link_does_not_use_nextcloud(self):
        self.assertEqual(self.collect(msgtype="m.text", body="https://example.invalid/walk"),
                         [{"type": "link", "url": "https://example.invalid/walk"}])
        self.docker.assert_not_called()


if __name__ == "__main__":
    unittest.main()
