"""A stand-in for Mozilla's servers in the sync tests.

One local HTTP server plays every part the workspaces' sync talks to:
  /authorization, /oauth/success/<client>   the sign-in page (accounts.firefox.com)
  /v1/oauth/token, /v1/oauth/destroy        OAuth (api.accounts.firefox.com)
  /v1/profile                               the profile server
  /1.0/sync/1.5                             the token server
  /1.5/<uid>/...                            a Firefox Sync 1.5 storage node
They check what the real ones check (PKCE, the key id, Hawk signatures and
their times, X-If-Unmodified-Since) and encrypt what the real ones encrypt
(the sync key to the sign-in's one-time key, crypto/keys with the sync key,
records with the collection key), so the sync helper (zensync.py) is tested
against the protocol, not against itself.

Test-only routes stand in for Zen on another device:
  POST /test/put      {"records": [{"id", "cleartext"} or {"id", "deleted"}]}
  GET  /test/records  every record of the spaces collection, decrypted
  POST /test/revoke   forget every refresh and access token
"""

import base64
import hashlib
import hmac
import http.server
import json
import os
import re
import secrets
import sys
import threading
import time
import urllib.parse

from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

HERE = os.path.dirname(os.path.abspath(__file__))
ZENSYNC = os.path.abspath(os.path.join(
    HERE, "..", "..", "modules", "home-manager", "apps", "qutebrowser",
    "workspaces", "zensync"))
if ZENSYNC not in sys.path:
    sys.path.insert(0, ZENSYNC)

import zensync  # noqa: E402

CLIENT_ID = zensync.CLIENT_ID
SCOPE_SYNC = zensync.SCOPE_SYNC
UID = "42"


def jwe_encrypt(plaintext, jwk):
    """keys_jwe as FxA makes it: ECDH-ES with A256GCM to the client's key."""
    peer = ec.EllipticCurvePublicNumbers(
        int.from_bytes(zensync.b64url_decode(jwk["x"]), "big"),
        int.from_bytes(zensync.b64url_decode(jwk["y"]), "big"),
        ec.SECP256R1()).public_key()
    ephemeral = ec.generate_private_key(ec.SECP256R1())
    key = zensync.concat_kdf(ephemeral.exchange(ec.ECDH(), peer), "A256GCM")
    header = {"alg": "ECDH-ES", "enc": "A256GCM",
              "epk": zensync.public_jwk(ephemeral)}
    protected = zensync.b64url(json.dumps(header).encode())
    iv = os.urandom(12)
    sealed = AESGCM(key).encrypt(iv, plaintext, protected.encode())
    return ".".join([protected, "", zensync.b64url(iv),
                     zensync.b64url(sealed[:-16]), zensync.b64url(sealed[-16:])])


def parse_hawk(header):
    if not header or not header.startswith("Hawk "):
        return None
    return dict(re.findall(r'(\w+)="([^"]*)"', header))


class FakeMozilla:

    """The servers' state; start() serves it on 127.0.0.1."""

    def __init__(self, sync_id="zenSpacesID1", engine=True):
        self.email = "user@example.com"
        self.sync_key = os.urandom(64)
        self.kid = "1700000000000-" + zensync.b64url(os.urandom(16))
        self.collection_key = zensync.KeyBundle(os.urandom(32), os.urandom(32))
        self.codes = {}
        self.refresh = set()
        self.access = {}
        self.hawk = {}               # id -> key
        self.clock_offset = 0.0      # the servers' clock against ours
        self.hawk_lifetime = 3600
        self.requests = []           # (method, path) of every request
        self.collections = {}        # name -> {id: bso}
        self.modified = {}           # name -> timestamp
        self._last = 0.0
        self.lock = threading.Lock()
        self.server = None
        engines = {"clients": {"version": 1, "syncID": "clientsID001"}}
        if engine:
            engines["spaces"] = {"version": 3, "syncID": sync_id}
        self.put_bso("meta", "global", json.dumps({
            "syncID": "globalSyncID", "storageVersion": 5,
            "engines": engines, "declined": []}))
        keys = zensync.KeyBundle.from_sync_key(self.sync_key)
        self.put_bso("crypto", "keys", keys.encrypt({
            "id": "keys", "collection": "crypto", "collections": {},
            "default": [base64.b64encode(k).decode()
                        for k in (self.collection_key.enc,
                                  self.collection_key.mac)]}))

    # --- time and storage ---------------------------------------------------------

    def clock(self):
        return time.time() + self.clock_offset

    def stamp(self):
        """A server timestamp, later than every one before (two decimals)."""
        now = round(self.clock(), 2)
        if now <= self._last:
            now = round(self._last + 0.01, 2)
        self._last = now
        return now

    def put_bso(self, collection, bso_id, payload, when=None):
        when = when if when is not None else self.stamp()
        self.collections.setdefault(collection, {})[bso_id] = {
            "id": bso_id, "payload": payload, "modified": when}
        self.modified[collection] = when
        return when

    def set_meta(self, meta):
        with self.lock:
            self.put_bso("meta", "global", json.dumps(meta))

    def meta(self):
        return json.loads(self.collections["meta"]["global"]["payload"])

    # --- Zen on another device -------------------------------------------------------

    def zen_put(self, records):
        """Write records as Zen does (one timestamp for the batch)."""
        with self.lock:
            when = self.stamp()
            for record in records:
                clear = ({"id": record["id"], "deleted": True}
                         if record.get("deleted")
                         else dict(record["cleartext"], id=record["id"]))
                self.put_bso("spaces", record["id"],
                             self.collection_key.encrypt(clear), when)
            return when

    def zen_records(self):
        """{id: cleartext, or None for a tombstone}."""
        with self.lock:
            out = {}
            for bso_id, bso in self.collections.get("spaces", {}).items():
                clear = self.collection_key.decrypt(bso["payload"])
                out[bso_id] = None if clear.get("deleted") else clear
            return out

    def revoke(self):
        with self.lock:
            self.refresh.clear()
            self.access.clear()
            self.hawk.clear()

    # --- serving ---------------------------------------------------------------------------

    def start(self):
        fake = self

        class Handler(_Handler):
            server_state = fake
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        return self

    @property
    def url(self):
        return f"http://127.0.0.1:{self.server.server_address[1]}"

    def stop(self):
        if self.server is not None:
            self.server.shutdown()
            self.server.server_close()


class _Handler(http.server.BaseHTTPRequestHandler):

    server_state = None

    def log_message(self, *args):
        pass

    # --- plumbing -----------------------------------------------------------------------

    def _body(self):
        length = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(length) if length else b""

    def _send(self, status, data=None, headers=None, raw=None):
        body = raw if raw is not None else (
            json.dumps(data).encode() if data is not None else b"")
        self.send_response(status)
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        if raw is None:
            self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):  # noqa: N802 - the http.server name
        self._route("GET", b"")

    def do_POST(self):  # noqa: N802 - the http.server name
        self._route("POST", self._body())

    def do_PUT(self):  # noqa: N802 - the http.server name
        self._route("PUT", self._body())

    def _route(self, method, body):
        fake = self.server_state
        parts = urllib.parse.urlsplit(self.path)
        path, query = parts.path, urllib.parse.parse_qs(parts.query)
        fake.requests.append((method, path))
        try:
            if path == "/authorization":
                return self._authorization(query)
            if path.startswith("/oauth/success/"):
                return self._send(200, raw=b"<title>Connected</title>",
                                  headers={"Content-Type": "text/html"})
            if path == "/v1/oauth/token" and method == "POST":
                return self._token(json.loads(body or b"{}"))
            if path == "/v1/oauth/destroy" and method == "POST":
                token = json.loads(body or b"{}").get("token")
                with fake.lock:
                    fake.refresh.discard(token)
                return self._send(200, {})
            if path == "/v1/profile":
                return self._profile()
            if path == "/1.0/sync/1.5":
                return self._tokenserver()
            if path.startswith(f"/1.5/{UID}/"):
                return self._storage(method, path[len(f"/1.5/{UID}"):],
                                     query, body)
            if path == "/test/put" and method == "POST":
                when = fake.zen_put(json.loads(body)["records"])
                return self._send(200, {"modified": when})
            if path == "/test/records":
                return self._send(200, fake.zen_records())
            if path == "/test/revoke" and method == "POST":
                fake.revoke()
                return self._send(200, {})
            return self._send(404, {"error": "not found"})
        except Exception as e:  # noqa: BLE001 - a test server says what broke
            return self._send(500, {"error": f"{type(e).__name__}: {e}"})

    # --- accounts --------------------------------------------------------------------

    def _authorization(self, query):
        fake = self.server_state
        one = {k: v[0] for k, v in query.items()}
        if one.get("client_id") != CLIENT_ID or one.get("response_type") != "code" \
                or one.get("code_challenge_method") != "S256" \
                or SCOPE_SYNC not in one.get("scope", "").split() \
                or not one.get("keys_jwk") or one.get("access_type") != "offline":
            return self._send(400, {"error": "bad authorization request",
                                    "query": one})
        code = secrets.token_hex(16)
        with fake.lock:
            fake.codes[code] = {
                "challenge": one["code_challenge"],
                "jwk": json.loads(zensync.b64url_decode(one["keys_jwk"]))}
        target = (f"/oauth/success/{CLIENT_ID}?code={code}"
                  f"&state={urllib.parse.quote(one.get('state', ''))}")
        return self._send(302, headers={"Location": target}, raw=b"")

    def _token(self, data):
        fake = self.server_state
        if data.get("client_id") != CLIENT_ID:
            return self._send(400, {"errno": 162, "message": "Unknown client"})
        grant = data.get("grant_type")
        with fake.lock:
            if grant == "authorization_code":
                info = fake.codes.pop(data.get("code"), None)
                verifier = data.get("code_verifier") or ""
                challenge = zensync.b64url(hashlib.sha256(
                    verifier.encode()).digest())
                if not info or challenge != info["challenge"]:
                    return self._send(400, {"errno": 105,
                                            "message": "Unknown code"})
                refresh = secrets.token_hex(32)
                fake.refresh.add(refresh)
                access = secrets.token_hex(32)
                fake.access[access] = time.time() + 3600
                keys = {SCOPE_SYNC: {"kid": fake.kid, "kty": "oct",
                                     "scope": SCOPE_SYNC,
                                     "k": zensync.b64url(fake.sync_key)}}
                return self._send(200, {
                    "access_token": access, "refresh_token": refresh,
                    "token_type": "bearer", "expires_in": 3600,
                    "scope": f"profile {SCOPE_SYNC}",
                    "keys_jwe": jwe_encrypt(json.dumps(keys).encode(),
                                            info["jwk"])})
            if grant == "refresh_token":
                if data.get("refresh_token") not in fake.refresh:
                    return self._send(401, {
                        "errno": 110, "message":
                        "Invalid authentication token in request signature"})
                access = secrets.token_hex(32)
                fake.access[access] = time.time() + 3600
                return self._send(200, {"access_token": access,
                                        "token_type": "bearer",
                                        "expires_in": 3600,
                                        "scope": data.get("scope")})
        return self._send(400, {"errno": 107, "message": "Invalid grant"})

    def _bearer(self):
        fake = self.server_state
        header = self.headers.get("Authorization") or ""
        token = header[7:] if header.startswith("Bearer ") else None
        with fake.lock:
            return token is not None and fake.access.get(token, 0) > time.time()

    def _profile(self):
        if not self._bearer():
            return self._send(401, {"errno": 110})
        return self._send(200, {"email": self.server_state.email, "uid": UID})

    def _tokenserver(self):
        fake = self.server_state
        stamp = {"X-Timestamp": str(int(fake.clock()))}
        if not self._bearer():
            return self._send(401, {"status": "invalid-credentials"},
                              headers=stamp)
        if self.headers.get("X-KeyID") != fake.kid:
            return self._send(401, {"status": "invalid-client-state"},
                              headers=stamp)
        cred_id = secrets.token_hex(12)
        key = secrets.token_urlsafe(24)
        with fake.lock:
            fake.hawk[cred_id] = (key, time.time() + fake.hawk_lifetime)
        host = self.headers.get("Host")
        return self._send(200, {
            "id": cred_id, "key": key, "uid": int(UID),
            "api_endpoint": f"http://{host}/1.5/{UID}",
            "duration": fake.hawk_lifetime, "hashalg": "sha256",
            "hashed_fxa_uid": "f" * 32, "node_type": "spanner"},
            headers=stamp)

    # --- storage -------------------------------------------------------------------------

    def _hawk_ok(self, method, body):
        fake = self.server_state
        attrs = parse_hawk(self.headers.get("Authorization"))
        if not attrs or "id" not in attrs:
            return False
        with fake.lock:
            known = fake.hawk.get(attrs["id"])
        if not known or known[1] < time.time():
            return False
        if abs(int(attrs.get("ts", 0)) - fake.clock()) > 60:
            return False
        url = f"http://{self.headers.get('Host')}{self.path}"
        expected = zensync.hawk_header(
            method, url, attrs["id"], known[0].encode(),
            body=body if "hash" in attrs else None,
            content_type=self.headers.get("Content-Type") or "",
            now=int(attrs["ts"]), nonce=attrs.get("nonce"),
            ext=attrs.get("ext", ""))
        return hmac.compare_digest(parse_hawk(expected)["mac"],
                                   attrs.get("mac", ""))

    def _storage(self, method, path, query, body):
        fake = self.server_state
        stamp = {"X-Weave-Timestamp": f"{fake.clock():.2f}"}
        if not self._hawk_ok(method, body if method in ("POST", "PUT") else None):
            return self._send(401, {"status": "invalid-hawk"}, headers=stamp)
        if path == "/info/collections" and method == "GET":
            with fake.lock:
                return self._send(200, dict(fake.modified), headers=stamp)
        match = re.fullmatch(r"/storage/([\w.-]+)(?:/([^/]+))?", path)
        if not match:
            return self._send(404, {}, headers=stamp)
        collection, bso_id = match.group(1), match.group(2)
        with fake.lock:
            records = fake.collections.get(collection, {})
            if method == "GET" and bso_id:
                bso = records.get(urllib.parse.unquote(bso_id))
                if bso is None:
                    return self._send(404, 0, headers=stamp)
                return self._send(200, bso, headers=dict(
                    stamp, **{"X-Last-Modified": f"{bso['modified']:.2f}"}))
            if method == "GET":
                newer = float((query.get("newer") or ["0"])[0])
                chosen = sorted((b for b in records.values()
                                 if b["modified"] > newer),
                                key=lambda b: (b["modified"], b["id"]))
                offset = int((query.get("offset") or ["0"])[0])
                limit = int((query.get("limit") or ["0"])[0]) or len(chosen)
                page = chosen[offset:offset + limit]
                headers = dict(stamp, **{"X-Last-Modified":
                                         f"{fake.modified.get(collection, 0):.2f}"})
                if offset + limit < len(chosen):
                    headers["X-Weave-Next-Offset"] = str(offset + limit)
                return self._send(200, page, headers=headers)
            if method == "POST" and not bso_id:
                since = self.headers.get("X-If-Unmodified-Since")
                if since is not None and fake.modified.get(collection, 0) \
                        > float(since):
                    return self._send(412, 0, headers=stamp)
                items = json.loads(body)
                when = fake.stamp()
                success = []
                for item in items:
                    fake.put_bso(collection, item["id"], item["payload"], when)
                    success.append(item["id"])
                return self._send(200, {"modified": when, "success": success,
                                        "failed": {}},
                                  headers=dict(stamp, **{
                                      "X-Last-Modified": f"{when:.2f}"}))
        return self._send(405, {}, headers=stamp)


if __name__ == "__main__":
    server = FakeMozilla().start()
    print(server.url)
    threading.Event().wait()
