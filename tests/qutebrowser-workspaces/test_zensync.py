"""Tests of matrix-zen-sync (workspaces/zensync/zensync.py), the network half
of the sync with Zen: its crypto against published test vectors, and every
command against fake_mozilla.py (sign-in, fetch, upload, a conflict, an
expired or turned-away sign-in, a wrong clock, Zen's engine missing).

Run: python3 -m unittest discover -s tests/qutebrowser-workspaces -p 'test_*.py'
It needs the cryptography package (the module's helper has it; so does the
user's python3).
"""

import base64
import hashlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import urllib.error
from unittest import mock
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import fake_mozilla  # noqa: E402
from fake_mozilla import zensync  # noqa: E402

SCRIPT = os.path.join(fake_mozilla.ZENSYNC, "zensync.py")


class Vectors(unittest.TestCase):

    def test_hawk_header_vector(self):
        # The example of the Hawk specification (hapijs/hawk README).
        header = zensync.hawk_header(
            "GET", "http://example.com:8000/resource/1?b=1&a=2",
            "dh37fgj492je", b"werxhqb98rpaxn39848xrunpaw3489ruxnpa98w4rxn",
            now=1353832234, nonce="j4h3g2", ext="some-app-ext-data")
        self.assertIn('mac="6R4rV5iE+NPoym+WwjeHzjAGXUtLNIxmo1vpMofpLAE="',
                      header)

    def test_hawk_payload_hash(self):
        header = zensync.hawk_header(
            "POST", "https://example.com/x", "id", b"key", body=b"{}",
            content_type="application/json; charset=utf-8")
        expected = base64.b64encode(hashlib.sha256(
            b"hawk.1.payload\napplication/json\n{}\n").digest()).decode()
        self.assertIn(f'hash="{expected}"', header)

    def test_concat_kdf_rfc7518(self):
        # RFC 7518, Appendix C: ECDH-ES, A128GCM, apu "Alice", apv "Bob".
        z = bytes([158, 86, 217, 29, 129, 113, 53, 211, 114, 131, 66, 131,
                   191, 132, 38, 156, 251, 49, 110, 163, 218, 128, 106, 72,
                   246, 218, 167, 121, 140, 254, 144, 196])
        key = zensync.concat_kdf(z, "A128GCM", b"Alice", b"Bob", 128)
        self.assertEqual(zensync.b64url(key), "VqqN6vgjbSBcIijNcacQGg")

    def test_record_round_trip_and_hmac(self):
        bundle = zensync.KeyBundle(os.urandom(32), os.urandom(32))
        clear = {"id": "x", "kind": "space", "data": {"name": "Ünïcode 🌙"}}
        payload = bundle.encrypt(clear)
        self.assertEqual(set(json.loads(payload)), {"ciphertext", "IV", "hmac"})
        self.assertEqual(bundle.decrypt(payload), clear)
        other = zensync.KeyBundle(bundle.enc, os.urandom(32))
        with self.assertRaises(ValueError):
            other.decrypt(payload)

    def test_jwe_round_trip(self):
        from cryptography.hazmat.primitives.asymmetric import ec
        key = ec.generate_private_key(ec.SECP256R1())
        jwe = fake_mozilla.jwe_encrypt(b'{"k": 1}', zensync.public_jwk(key))
        self.assertEqual(zensync.jwe_decrypt(jwe, key), b'{"k": 1}')
        with self.assertRaises(Exception):
            zensync.jwe_decrypt(jwe, ec.generate_private_key(ec.SECP256R1()))


class Helper(unittest.TestCase):

    """The commands, run as the plugin runs them, against the fake servers."""

    def setUp(self):
        self.fake = fake_mozilla.FakeMozilla().start()
        self.dir = tempfile.mkdtemp(prefix="zensync-test-")

    def tearDown(self):
        self.fake.stop()
        shutil.rmtree(self.dir, ignore_errors=True)

    def run_helper(self, command, payload=None):
        url = self.fake.url
        proc = subprocess.run(
            [sys.executable, SCRIPT, "--state-dir", self.dir,
             "--auth-url", url, "--content-url", url, "--token-url", url,
             "--profile-url", url, command],
            input=json.dumps(payload or {}), capture_output=True, text=True,
            timeout=60, check=False)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return json.loads(proc.stdout)

    def sign_in(self):
        start = self.run_helper("login-start")
        self.assertTrue(start["ok"], start)
        query = urllib.parse.parse_qs(urllib.parse.urlsplit(start["url"]).query)
        for name in ("client_id", "scope", "code_challenge", "keys_jwk",
                     "state", "access_type"):
            self.assertIn(name, query)
        # The browser's part: the page sends it on to the success page.

        class NoRedirect(urllib.request.HTTPRedirectHandler):
            def redirect_request(self, *args):
                return None
        opener = urllib.request.build_opener(NoRedirect)
        with self.assertRaises(urllib.error.HTTPError) as caught:
            opener.open(start["url"])
        location = caught.exception.headers["Location"]
        self.assertTrue((self.fake.url + location).startswith(start["redirect"]))
        back = urllib.parse.parse_qs(urllib.parse.urlsplit(location).query)
        return self.run_helper("login-finish", {"code": back["code"][0],
                                                "state": back["state"][0]})

    def test_sign_in_fetch_upload(self):
        self.assertFalse(self.run_helper("status")["signedIn"])
        done = self.sign_in()
        self.assertTrue(done["ok"], done)
        self.assertEqual(done["email"], "user@example.com")
        status = self.run_helper("status")
        self.assertTrue(status["signedIn"])
        self.assertEqual(os.stat(os.path.join(self.dir, "account.json")).st_mode
                         & 0o077, 0, "the sign-in is readable by the user only")
        self.assertFalse(os.path.exists(os.path.join(self.dir, "pending.json")))

        zen = {"id": "{s1}", "kind": "space",
               "data": {"uuid": "{s1}", "name": "Zen", "icon": None,
                        "theme": None, "containerGuid": None, "children": []}}
        self.fake.zen_put([{"id": "{s1}", "cleartext": zen},
                           {"id": "gone", "deleted": True}])
        got = self.run_helper("fetch", {"since": 0})
        self.assertTrue(got["ok"], got)
        self.assertEqual(got["syncID"], "zenSpacesID1")
        by_id = {r["id"]: r for r in got["records"]}
        self.assertEqual(by_id["{s1}"]["cleartext"], dict(zen, id="{s1}"))
        self.assertTrue(by_id["gone"]["deleted"])
        since = got["lastModified"]
        self.assertGreater(since, 0)

        nothing = self.run_helper("fetch", {"since": since})
        self.assertEqual(nothing["records"], [])

        mine = {"id": "t1", "kind": "tab", "data": {"tabId": "t1",
                                                     "url": "https://a.example/"}}
        up = self.run_helper("upload", {"records": [
            {"id": "t1", "cleartext": mine}, {"id": "{s1}", "deleted": True}],
            "ifUnmodifiedSince": since})
        self.assertTrue(up["ok"], up)
        self.assertEqual(sorted(up["success"]), ["t1", "{s1}"])
        self.assertGreater(up["lastModified"], since)
        stored = self.fake.zen_records()
        self.assertEqual(stored["t1"], dict(mine, id="t1"))
        self.assertIsNone(stored["{s1}"])

        # Another device writes meanwhile: the upload is refused, not lost.
        self.fake.zen_put([{"id": "z2", "cleartext": zen}])
        conflict = self.run_helper("upload", {"records": [
            {"id": "t1", "cleartext": mine}],
            "ifUnmodifiedSince": up["lastModified"]})
        self.assertEqual(conflict["error"], "conflict")

    def run_inline(self, command, payload=None):
        """The same command in this process (so PAGE can be made small)."""
        url = self.fake.url
        out = io.StringIO()
        with mock.patch("sys.stdin", io.StringIO(json.dumps(payload or {}))), \
                mock.patch("sys.stdout", out):
            zensync.main(["--state-dir", self.dir, "--auth-url", url,
                          "--content-url", url, "--token-url", url,
                          "--profile-url", url, command])
        return json.loads(out.getvalue())

    def test_many_records_page_and_chunk(self):
        self.assertTrue(self.sign_in()["ok"])
        records = [{"id": f"t{i}", "cleartext": {"id": f"t{i}", "kind": "tab",
                                                 "data": {"n": i}}}
                   for i in range(250)]
        up = self.run_helper("upload", {"records": records,
                                        "ifUnmodifiedSince": 0})
        self.assertTrue(up["ok"], up)
        self.assertEqual(len(up["success"]), 250)
        posts = [r for r in self.fake.requests if r[0] == "POST"
                 and r[1].endswith("/storage/spaces")]
        self.assertEqual(len(posts), 3, "100 records per upload at most")
        before = len(self.fake.requests)
        with mock.patch.object(zensync, "PAGE", 100):
            got = self.run_inline("fetch", {"since": 0})
        self.assertTrue(got["ok"], got)
        self.assertEqual(len([r for r in got["records"]
                              if r["id"].startswith("t")]), 250)
        gets = [r for r in self.fake.requests[before:]
                if r[0] == "GET" and r[1].endswith("/storage/spaces")]
        self.assertEqual(len(gets), 3, "pages of 100 records")

    def test_expired_credentials_and_clock(self):
        self.assertTrue(self.sign_in()["ok"])
        self.assertTrue(self.run_helper("fetch", {"since": 0})["ok"])
        # The storage credentials lapse: new ones from the token server.
        self.fake.hawk.clear()
        self.assertTrue(self.run_helper("fetch", {"since": 0})["ok"])
        # The servers' clock is two minutes ahead: the signature follows it.
        self.fake.clock_offset = 120
        got = self.run_helper("fetch", {"since": 0})
        self.assertTrue(got["ok"], got)
        with open(os.path.join(self.dir, "session.json")) as f:
            session = json.load(f)
        self.assertGreater(session["skew"], 100)

    def test_turned_away(self):
        self.assertTrue(self.sign_in()["ok"])
        self.fake.revoke()
        account_path = os.path.join(self.dir, "account.json")
        with open(account_path) as f:
            account = json.load(f)
        account.pop("access", None)
        with open(account_path, "w") as f:
            json.dump(account, f)
        session = os.path.join(self.dir, "session.json")
        if os.path.exists(session):
            os.unlink(session)
        got = self.run_helper("fetch", {"since": 0})
        self.assertEqual(got["error"], "signed-out", got)

    def test_wrong_key_id_and_no_engine(self):
        self.assertTrue(self.sign_in()["ok"])
        self.fake.kid = "1800000000000-" + zensync.b64url(os.urandom(16))
        got = self.run_helper("fetch", {"since": 0})
        self.assertEqual(got["error"], "keys-changed", got)

        self.fake.stop()
        self.fake = fake_mozilla.FakeMozilla(engine=False).start()
        shutil.rmtree(self.dir, ignore_errors=True)
        self.assertTrue(self.sign_in()["ok"])
        got = self.run_helper("fetch", {"since": 0})
        self.assertEqual(got["error"], "not-set-up", got)
        self.assertIn("Spaces", got["message"])

    def test_state_mismatch_and_logout(self):
        start = self.run_helper("login-start")
        self.assertTrue(start["ok"])
        bad = self.run_helper("login-finish", {"code": "x", "state": "other"})
        self.assertEqual(bad["error"], "signed-out")
        self.assertTrue(self.sign_in()["ok"])
        self.assertTrue(self.run_helper("logout")["ok"])
        self.assertFalse(self.run_helper("status")["signedIn"])
        self.assertEqual(self.fake.refresh, set(), "the sign-in was revoked")
        self.assertEqual(os.listdir(self.dir), [])


if __name__ == "__main__":
    unittest.main()
