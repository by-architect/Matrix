"""Check the Matrix collector's Karakeep requests without a server or a vault."""

import json
from pathlib import Path
import subprocess
import sys
from types import ModuleType
import unittest
from unittest.mock import MagicMock, Mock, mock_open, patch


ROOT = Path(__file__).resolve().parents[1]


def load(path):
    source = subprocess.check_output([
        "nix-instantiate", "--store", "dummy://", "--eval", "--strict", "--json", "-E",
        f"import ./modules/server/{path}.nix {{ pkgs.writeText = _: text: text; }}",
    ], cwd=ROOT)
    module = ModuleType(path)
    exec(compile(json.loads(source), path, "exec"), module.__dict__)
    return module


with patch.dict(sys.modules, requests=Mock(), psycopg2=Mock()):
    sys.modules["karakeep_client"] = load("karakeep/karakeep-client-lib")
    collector = load("synapse/karakeep-links-script")


class PictureBookmarks(unittest.TestCase):
    def setUp(self):
        self.cfg = {
            "rooms": ["Photos"], "localServers": ["example.invalid"], "mediaStore": "/media",
            "fileInto": "both", "tagPrefix": "room: ", "listPrefix": "room: ",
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
        row = (1, event_id, "!room:example.invalid", "sender", json.dumps({"content": content}), room, None)
        with patch("os.path.exists", return_value=True), patch("builtins.open", mock_open(read_data=b"image")):
            collector.handle_event(self.cfg, self.conn, self.client, self.seen, row)
        return [call.kwargs["json"] for call in self.client.session.post.call_args_list
                if call.args[0].endswith("/bookmarks")]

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


if __name__ == "__main__":
    unittest.main()
