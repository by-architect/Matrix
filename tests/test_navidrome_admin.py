"""Exercise the vault selector, Navidrome CLI prompts and a Subsonic client."""

import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import threading
import unittest
from urllib.parse import parse_qs


ROOT = Path(__file__).resolve().parents[1]
ADMIN = runpy.run_path(str(ROOT / "scripts/navidrome-admin.py"))
LOGIN = {"user": "shared", "password": "sëcret $ ' \" # !", "updated": "revision1"}
CLI = r'''
import getpass, json, os, pathlib, sys
path = pathlib.Path(sys.argv[1])
users = json.loads(path.read_text())
action = sys.argv[2:]
if action == ["user", "list", "--format", "json"]:
    print(json.dumps([{k: row[k] for k in ("username", "id", "admin")} for row in users]))
    sys.exit()
assert os.isatty(0)
if action[:3] == ["user", "create", "--admin"]:
    assert action[3].startswith("--username=")
    user = dict(username=action[3].split("=", 1)[1], id="created", admin=True)
    users.append(user)
else:
    assert action[:2] == ["user", "edit"] and action[3:] == ["--set-password"]
    user, = [row for row in users if "--user=" + row["username"] == action[2]]
first = getpass.getpass("Enter new password: ", stream=sys.stdout)
second = getpass.getpass("Confirm new password: ", stream=sys.stdout)
assert first == second and first and first not in str(sys.argv) and first not in str(os.environ)
user["secret"] = first
user["edits"] = user.get("edits", 0) + 1
path.write_text(json.dumps(users))
'''


class Server(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        self.send_response(200 if self.path == "/ping" else 404)
        self.end_headers()

    def do_POST(self):
        assert self.path == "/rest/getUser.view"
        fields = parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
        assert fields["username"] == fields["u"] and "p" not in fields
        result = {"status": "failed", "error": {"code": self.server.error or 40}}
        for user in json.loads(self.server.database.read_text()):
            token = hashlib.md5((user["secret"] + fields["s"][0]).encode(), usedforsecurity=False)
            if (not self.server.error and user["username"] == fields["u"][0]
                    and token.hexdigest() == fields["t"][0]):
                result = {"status": "ok", "user": {"username": user["username"],
                          "streamRole": True, "adminRole": user["admin"]}}
        self.send_response(200)
        self.end_headers()
        self.wfile.write(json.dumps({"subsonic-response": result}).encode())


class AdminTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name)
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Server)
        self.server.error = None
        self.db = self.server.database = self.work / "users"
        self.db.write_text("[]")
        self.cmd = [sys.executable, "-IB", "-c", CLI, str(self.db)]
        threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

    def apply(self, value=LOGIN):
        ADMIN["configure"](self.cmd, value, self.work, self.server.server_port)

    def test_extract_only_one_live_server_login(self):
        def select(items):
            return subprocess.run(["jq", "-ce", "-f", ROOT / "matrix/system/nx-vault/music-login.jq"],
                                  text=True, input=json.dumps({"items": items}), capture_output=True)

        item = dict(LOGIN, kind="login", notes="exclude", key="exclude")
        for name in ("login-server-admin", "matrix-server-admin", "server-admin"):
            selected = select({name: item, "other": item})
            self.assertEqual(json.loads(selected.stdout), LOGIN)
        for bad in ({}, dict(item, _archived=True), dict(item, _duplicates=2),
                    dict(item, password=""), dict(item, kind="note"), dict(item, user=None)):
            self.assertNotEqual(select({"login-server-admin": bad}).returncode, 0)
        self.assertNotEqual(select({"login-server-admin": item, "server-admin": item}).returncode, 0)

    def test_create_verify_rotate_and_reboot(self):
        with self.assertRaises(ADMIN["SetupError"]):
            self.apply(None)
        self.apply()
        self.apply()
        self.apply(None)
        self.assertEqual(json.loads(self.db.read_text())[0]["edits"], 1)
        saved = json.loads((self.work / "account").read_text())
        self.assertEqual(saved, {"id": "created", "username": "shared", "updated": "revision1"})
        self.apply(dict(LOGIN, password="new example", updated="revision2"))
        self.assertEqual(json.loads(self.db.read_text())[0]["edits"], 2)
        self.db.write_text("[]")
        with self.assertRaises(ADMIN["SetupError"]):
            self.apply(None)

    def test_existing_database_preserves_other_accounts_and_playlists(self):
        other = {"id": "original", "username": "previous", "admin": True, "secret": "original"}
        self.db.write_text(json.dumps([other]))
        self.apply()
        self.assertEqual(json.loads(self.db.read_text())[0], other)
        shared = dict(other, username="Shared", playlists=["favorites"])
        (self.work / "account").unlink()
        self.db.write_text(json.dumps([shared]))
        self.apply()
        self.assertEqual(json.loads(self.db.read_text()), [dict(shared, secret=LOGIN["password"], edits=1)])

    def test_conflicts_denials_and_prompt_failures(self):
        self.db.write_text(json.dumps([{"id": "listener", "username": "shared", "admin": False}]))
        with self.assertRaisesRegex(ADMIN["SetupError"], "promoted"):
            self.apply()
        self.db.write_text("[]")
        self.apply()
        self.server.error = 40
        with self.assertRaisesRegex(ADMIN["SetupError"], "rate limit"):
            self.apply()
        self.server.error = 50
        with self.assertRaises(ADMIN["SetupError"]):
            self.apply(dict(LOGIN, updated="revision2"))
        self.assertEqual(json.loads(self.db.read_text())[0]["edits"], 1)
        for bad in ("", "two\nlines", "control\x03", "x" * 4096):
            with self.assertRaises(ADMIN["SetupError"]):
                ADMIN["set_password"]([], bad)
        with self.assertRaisesRegex(ADMIN["SetupError"], "expected password prompt"):
            ADMIN["set_password"]([sys.executable, "-c", "print('unexpected')"], LOGIN["password"])


if __name__ == "__main__":
    unittest.main()
