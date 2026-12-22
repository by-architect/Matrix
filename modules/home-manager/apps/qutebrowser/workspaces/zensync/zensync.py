#!/usr/bin/env python3
"""matrix-zen-sync: the qutebrowser workspaces' link to Zen's sync.

Zen keeps its spaces, folders, pinned tabs, Essentials and containers in
Mozilla's Firefox Sync, in the records of its Spaces engine (the "spaces"
collection; src/zen/sync in zen-browser). This program is the network half
of the workspaces' sync: it signs in to the Mozilla account and reads and
writes that collection, encrypted as every Firefox Sync client does. What the
records mean is the plugin's part (plugin/zen_sync.py, plugin/sync.py).

Signing in (no password ever reaches this program):
  1. login-start makes a one-time key pair and a PKCE secret, and gives the
     address of Mozilla's own sign-in page, the one Firefox for Android opens
     (its client id, 3c49430b43dfba77: a public client whose sign-in ends on
     a page of accounts.firefox.com). The plugin shows it in a private window.
  2. Mozilla's page asks what it asks (password, a code from the e-mail, a
     two-step code), then goes to accounts.firefox.com/oauth/success/<client>
     ?code=...: the plugin catches that address and gives the code to
     login-finish.
  3. login-finish trades the code for a refresh token and the account's sync
     key, which Mozilla sends encrypted to the one-time key (keys_jwe), and
     keeps both in <state dir>/account.json (readable by the user only).
Then, for each sync: an access token from the refresh token, the storage
server's address and credentials from the token server (with the sync key's
id), and every storage request signed with those (Hawk).

Commands (a JSON object on stdin, one JSON object on stdout; the exit status
is 0 unless the program itself broke):
  login-start   -> {ok, url, redirect}
  login-finish  {code, state} -> {ok, email}
  status        -> {ok, signedIn, email}
  fetch         {since} -> {ok, records: [{id, modified, cleartext} or
                {id, modified, deleted: true}], skipped, lastModified,
                syncID, engineVersion}
  upload        {records: [{id, cleartext} or {id, deleted: true}],
                ifUnmodifiedSince} -> {ok, success, failed, lastModified}
  logout        -> {ok}
A failure is {ok: false, error, message, backoff?} with error one of
signed-out, keys-changed, not-set-up, conflict, network, server, internal.

Mozilla's sign-in API (api.accounts.firefox.com/v1/account/login) turns away
programs (an anti-bot check answers 406), so signing in goes through the web
page; the token and storage servers answer programs as they answer Firefox.
"""

import argparse
import base64
import hashlib
import hmac
import json
import os
import secrets
import sys
import tempfile
import time
import traceback
import urllib.error
import urllib.parse
import urllib.request

from cryptography.hazmat.primitives import hashes, padding, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.concatkdf import ConcatKDFHash

AUTH_URL = "https://api.accounts.firefox.com"
CONTENT_URL = "https://accounts.firefox.com"
TOKEN_URL = "https://token.services.mozilla.com"
PROFILE_URL = "https://profile.accounts.firefox.com"
CLIENT_ID = "3c49430b43dfba77"            # Firefox for Android
SCOPE_SYNC = "https://identity.mozilla.com/apps/oldsync"
SCOPE_PROFILE = "profile"
COLLECTION = "spaces"                     # Zen's Spaces engine
ENGINE = "spaces"
ENGINE_VERSION = 3                        # ZenSpacesSyncEngine.version
STORAGE_VERSION = 5
USER_AGENT = "matrix-zen-sync/1 (qutebrowser workspaces; Zen Spaces sync)"
TIMEOUT = 30
PAGE = 1000                               # records per GET
MAX_POST_RECORDS = 100
MAX_POST_BYTES = 1_000_000
MAX_PAYLOAD_BYTES = 256 * 1024
SKEW_LIMIT = 30                           # seconds before Hawk times are fixed


class SyncError(Exception):

    """A failure the plugin shows; kind says what the user can do about it."""

    def __init__(self, kind, message, backoff=None):
        super().__init__(message)
        self.kind = kind
        self.backoff = backoff


# --- encodings and crypto ---------------------------------------------------------

def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def b64url_decode(text):
    text = text.encode("ascii") if isinstance(text, str) else text
    return base64.urlsafe_b64decode(text + b"=" * (-len(text) % 4))


def concat_kdf(secret, enc, apu=b"", apv=b"", bits=256):
    """RFC 7518 4.6.2: the content key of a JWE with alg ECDH-ES."""
    def part(data):
        return len(data).to_bytes(4, "big") + data
    other = (part(enc.encode("ascii")) + part(apu) + part(apv)
             + bits.to_bytes(4, "big"))
    return ConcatKDFHash(algorithm=hashes.SHA256(), length=bits // 8,
                         otherinfo=other).derive(secret)


def public_jwk(key):
    numbers = key.public_key().public_numbers()
    return {"crv": "P-256", "kty": "EC",
            "x": b64url(numbers.x.to_bytes(32, "big")),
            "y": b64url(numbers.y.to_bytes(32, "big"))}


def jwe_decrypt(jwe, private_key):
    """A compact JWE with alg ECDH-ES and enc A256GCM (FxA's keys_jwe)."""
    parts = jwe.split(".")
    if len(parts) != 5:
        raise SyncError("server", "Mozilla sent the sync key in an unknown form.")
    protected, encrypted_key, iv, ciphertext, tag = parts
    header = json.loads(b64url_decode(protected))
    if header.get("alg") != "ECDH-ES" or header.get("enc") != "A256GCM" \
            or encrypted_key:
        raise SyncError("server", "Mozilla sent the sync key in an unknown form.")
    epk = header["epk"]
    peer = ec.EllipticCurvePublicNumbers(
        int.from_bytes(b64url_decode(epk["x"]), "big"),
        int.from_bytes(b64url_decode(epk["y"]), "big"),
        ec.SECP256R1()).public_key()
    secret = private_key.exchange(ec.ECDH(), peer)
    key = concat_kdf(secret, "A256GCM", b64url_decode(header.get("apu", "")),
                     b64url_decode(header.get("apv", "")), 256)
    return AESGCM(key).decrypt(b64url_decode(iv),
                               b64url_decode(ciphertext) + b64url_decode(tag),
                               protected.encode("ascii"))


class KeyBundle:

    """An AES-256 key and an HMAC-SHA256 key (Firefox Sync's key bundle)."""

    def __init__(self, enc, mac):
        if len(enc) != 32 or len(mac) != 32:
            raise SyncError("keys-changed", "A sync key has the wrong size.")
        self.enc = enc
        self.mac = mac

    @classmethod
    def from_sync_key(cls, k):
        return cls(k[:32], k[32:64])

    def encrypt(self, cleartext):
        """The payload string of a record: {ciphertext, IV, hmac}."""
        data = json.dumps(cleartext, separators=(",", ":"),
                          ensure_ascii=False).encode("utf-8")
        padder = padding.PKCS7(128).padder()
        padded = padder.update(data) + padder.finalize()
        iv = os.urandom(16)
        encryptor = Cipher(algorithms.AES(self.enc), modes.CBC(iv)).encryptor()
        ciphertext = base64.b64encode(encryptor.update(padded)
                                      + encryptor.finalize()).decode("ascii")
        mac = hmac.new(self.mac, ciphertext.encode("ascii"),
                       hashlib.sha256).hexdigest()
        return json.dumps({"ciphertext": ciphertext,
                           "IV": base64.b64encode(iv).decode("ascii"),
                           "hmac": mac})

    def decrypt(self, payload):
        """The cleartext of a record's payload string; ValueError when it was
        not made with this key."""
        try:
            data = json.loads(payload)
            ciphertext = data["ciphertext"]
            iv = base64.b64decode(data["IV"])
            expected = data["hmac"]
        except (ValueError, KeyError, TypeError) as e:
            raise ValueError(f"not an encrypted record: {e}") from None
        mac = hmac.new(self.mac, ciphertext.encode("ascii"),
                       hashlib.sha256).hexdigest()
        if not hmac.compare_digest(mac, str(expected)):
            raise ValueError("HMAC mismatch")
        decryptor = Cipher(algorithms.AES(self.enc), modes.CBC(iv)).decryptor()
        padded = decryptor.update(base64.b64decode(ciphertext)) + \
            decryptor.finalize()
        unpadder = padding.PKCS7(128).unpadder()
        return json.loads((unpadder.update(padded)
                           + unpadder.finalize()).decode("utf-8"))


def hawk_header(method, url, cred_id, key, body=None,
                content_type="application/json", now=None, nonce=None,
                ext=""):
    """The Authorization header of a Hawk-signed request (sha256)."""
    parts = urllib.parse.urlsplit(url)
    host = (parts.hostname or "").lower()
    port = parts.port or (443 if parts.scheme == "https" else 80)
    resource = parts.path or "/"
    if parts.query:
        resource += "?" + parts.query
    ts = str(int(time.time() if now is None else now))
    nonce = nonce or b64url(os.urandom(6))
    payload_hash = ""
    if body is not None:
        digest = hashlib.sha256(b"hawk.1.payload\n"
                                + content_type.split(";")[0].strip().lower()
                                .encode("ascii") + b"\n" + body + b"\n")
        payload_hash = base64.b64encode(digest.digest()).decode("ascii")
    normalized = (f"hawk.1.header\n{ts}\n{nonce}\n{method.upper()}\n"
                  f"{resource}\n{host}\n{port}\n{payload_hash}\n{ext}\n")
    mac = base64.b64encode(hmac.new(key, normalized.encode("utf-8"),
                                    hashlib.sha256).digest()).decode("ascii")
    header = f'Hawk id="{cred_id}", ts="{ts}", nonce="{nonce}"'
    if payload_hash:
        header += f', hash="{payload_hash}"'
    if ext:
        header += f', ext="{ext}"'
    return header + f', mac="{mac}"'


# --- files and HTTP -----------------------------------------------------------------

def default_state_dir():
    base = os.environ.get("XDG_DATA_HOME") or os.path.expanduser(
        "~/.local/share")
    return os.path.join(base, "qutebrowser", "zen-sync")


class Files:

    """The state folder: account.json (refresh token, sync key), session.json
    (the storage server's credentials and keys, for an hour), pending.json
    (a sign-in under way). Readable by the user only."""

    def __init__(self, folder):
        self.folder = folder

    def path(self, name):
        return os.path.join(self.folder, name)

    def read(self, name):
        try:
            with open(self.path(name), encoding="utf-8") as f:
                data = json.load(f)
        except (OSError, ValueError):
            return None
        return data if isinstance(data, dict) else None

    def write(self, name, data):
        os.makedirs(self.folder, mode=0o700, exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=self.folder, prefix=f".{name}.")
        try:
            os.fchmod(fd, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(data, f, indent=1)
            os.replace(tmp, self.path(name))
        except BaseException:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise

    def remove(self, name):
        try:
            os.unlink(self.path(name))
        except FileNotFoundError:
            pass


class Response:

    def __init__(self, status, headers, body):
        self.status = status
        self.headers = {k.lower(): v for k, v in (headers or {}).items()}
        self.body = body or b""

    def json(self):
        try:
            return json.loads(self.body.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return None

    def header_float(self, name):
        try:
            return float(self.headers.get(name.lower()))
        except (TypeError, ValueError):
            return None


def http(method, url, headers=None, body=None):
    request = urllib.request.Request(url, data=body, method=method)
    request.add_header("User-Agent", USER_AGENT)
    request.add_header("Accept", "application/json")
    for name, value in (headers or {}).items():
        request.add_header(name, value)
    try:
        with urllib.request.urlopen(request, timeout=TIMEOUT) as r:
            return Response(r.status, dict(r.headers.items()), r.read())
    except urllib.error.HTTPError as e:
        return Response(e.code, dict(e.headers.items()) if e.headers else {},
                        e.read())
    except (urllib.error.URLError, OSError, ValueError) as e:
        host = urllib.parse.urlsplit(url).hostname
        raise SyncError("network", f"{host} can't be reached: "
                        f"{getattr(e, 'reason', e)}") from None


def backoff_of(response):
    for name in ("x-weave-backoff", "retry-after"):
        value = response.headers.get(name)
        if value:
            try:
                return max(0, int(float(value)))
            except ValueError:
                return 60
    return None


def server_failure(response, what):
    """A SyncError for an answer that isn't a success (5xx, 429, ...)."""
    wait = backoff_of(response)
    if response.status in (429, 503) or wait:
        return SyncError("server", f"{what} asks to wait"
                         + (f" {wait} s." if wait else "."), backoff=wait or 300)
    text = response.body[:200].decode("utf-8", "replace").strip()
    return SyncError("server", f"{what} answered {response.status}"
                     + (f": {text}" if text else "."))


# --- the account (OAuth) ---------------------------------------------------------------

class Context:

    def __init__(self, args):
        self.auth = args.auth_url.rstrip("/")
        self.content = args.content_url.rstrip("/")
        self.token = args.token_url.rstrip("/")
        self.profile = args.profile_url.rstrip("/")
        self.client_id = args.client_id
        self.files = Files(args.state_dir)

    def redirect(self):
        return f"{self.content}/oauth/success/{self.client_id}"

    def account(self):
        account = self.files.read("account.json")
        if not account or not account.get("refresh_token") or not account.get("k"):
            raise SyncError("signed-out", "Not signed in to Mozilla sync "
                            "(:ws-sync-login).")
        return account

    def oauth(self, body):
        response = http("POST", f"{self.auth}/v1/oauth/token",
                        {"Content-Type": "application/json"},
                        json.dumps(body).encode("utf-8"))
        data = response.json()
        if response.status == 200 and isinstance(data, dict):
            return data
        if response.status in (400, 401):
            why = data.get("message") if isinstance(data, dict) else None
            raise SyncError("signed-out", "Mozilla turned the sign-in away"
                            f" ({why or response.status}): sign in again "
                            "(:ws-sync-login).")
        raise server_failure(response, "Mozilla's account server")

    def access_token(self, account, force=False):
        cached = account.get("access") or {}
        if not force and cached.get("token") and \
                cached.get("expires_at", 0) - time.time() > 120:
            return cached["token"]
        data = self.oauth({"client_id": self.client_id,
                           "grant_type": "refresh_token",
                           "refresh_token": account["refresh_token"],
                           "scope": SCOPE_SYNC})
        token = data.get("access_token")
        if not token:
            raise SyncError("server", "Mozilla gave no access token.")
        account["access"] = {"token": token, "expires_at":
                             time.time() + int(data.get("expires_in") or 3600)}
        self.files.write("account.json", account)
        return token


def login_start(ctx, _args):
    verifier = b64url(secrets.token_bytes(32))
    challenge = b64url(hashlib.sha256(verifier.encode("ascii")).digest())
    state = b64url(secrets.token_bytes(16))
    key = ec.generate_private_key(ec.SECP256R1())
    jwk = json.dumps(public_jwk(key), separators=(",", ":")).encode("ascii")
    params = {"action": "email", "response_type": "code",
              "client_id": ctx.client_id,
              "scope": f"{SCOPE_PROFILE} {SCOPE_SYNC}",
              "state": state, "code_challenge_method": "S256",
              "code_challenge": challenge, "access_type": "offline",
              "keys_jwk": b64url(jwk)}
    pem = key.private_bytes(serialization.Encoding.PEM,
                            serialization.PrivateFormat.PKCS8,
                            serialization.NoEncryption()).decode("ascii")
    ctx.files.write("pending.json", {"state": state, "verifier": verifier,
                                     "key": pem, "made": time.time()})
    url = f"{ctx.content}/authorization?" + "&".join(
        f"{name}={urllib.parse.quote(str(value), safe='')}"
        for name, value in params.items())
    return {"ok": True, "url": url, "redirect": ctx.redirect()}


def login_finish(ctx, args):
    pending = ctx.files.read("pending.json")
    if not pending:
        raise SyncError("signed-out", "No sign-in is under way "
                        "(:ws-sync-login starts one).")
    if args.get("state") != pending.get("state"):
        raise SyncError("signed-out", "That sign-in page belonged to another "
                        "sign-in: start again (:ws-sync-login).")
    code = args.get("code")
    if not code:
        raise SyncError("signed-out", "Mozilla's page sent no code.")
    data = ctx.oauth({"client_id": ctx.client_id,
                      "grant_type": "authorization_code", "code": code,
                      "code_verifier": pending["verifier"]})
    if not data.get("refresh_token") or not data.get("keys_jwe"):
        raise SyncError("server", "Mozilla gave no lasting sign-in or no sync "
                        "key (refresh_token, keys_jwe).")
    key = serialization.load_pem_private_key(pending["key"].encode("ascii"),
                                             password=None)
    keys = json.loads(jwe_decrypt(data["keys_jwe"], key))
    scoped = keys.get(SCOPE_SYNC) if isinstance(keys, dict) else None
    if not isinstance(scoped, dict) or not scoped.get("k") \
            or not scoped.get("kid"):
        raise SyncError("server", "Mozilla's answer had no sync key.")
    sync_key = b64url_decode(scoped["k"])
    if len(sync_key) != 64:
        raise SyncError("server", "Mozilla's sync key has the wrong size.")
    account = {"refresh_token": data["refresh_token"], "kid": scoped["kid"],
               "k": scoped["k"], "email": None, "signedIn": time.time()}
    if data.get("access_token"):
        account["access"] = {"token": data["access_token"], "expires_at":
                             time.time() + int(data.get("expires_in") or 3600)}
        account["email"] = profile_email(ctx, data["access_token"])
    ctx.files.write("account.json", account)
    ctx.files.remove("pending.json")
    ctx.files.remove("session.json")
    return {"ok": True, "email": account["email"]}


def profile_email(ctx, token):
    try:
        response = http("GET", f"{ctx.profile}/v1/profile",
                        {"Authorization": f"Bearer {token}"})
    except SyncError:
        return None
    data = response.json() if response.status == 200 else None
    email = data.get("email") if isinstance(data, dict) else None
    return email if isinstance(email, str) else None


def status(ctx, _args):
    account = ctx.files.read("account.json")
    signed_in = bool(account and account.get("refresh_token") and account.get("k"))
    return {"ok": True, "signedIn": signed_in,
            "email": account.get("email") if signed_in else None,
            "pending": ctx.files.read("pending.json") is not None}


def logout(ctx, _args):
    account = ctx.files.read("account.json")
    if account and account.get("refresh_token"):
        try:
            http("POST", f"{ctx.auth}/v1/oauth/destroy",
                 {"Content-Type": "application/json"},
                 json.dumps({"client_id": ctx.client_id,
                             "token": account["refresh_token"]}).encode())
        except SyncError:
            pass   # it ends with the files gone either way
    for name in ("account.json", "session.json", "pending.json"):
        ctx.files.remove(name)
    return {"ok": True}


# --- the storage server --------------------------------------------------------------

class Storage:

    """The account's Firefox Sync storage (1.5), through the token server."""

    def __init__(self, ctx):
        self.ctx = ctx
        self.account = ctx.account()
        self.sync_key = KeyBundle.from_sync_key(b64url_decode(self.account["k"]))
        self.session = ctx.files.read("session.json") or {}
        self.backoff = None
        if not self._session_valid():
            self._new_session()

    def _session_valid(self):
        s = self.session
        return bool(s.get("id") and s.get("key") and s.get("endpoint")
                    and s.get("kid") == self.account["kid"]
                    and s.get("expires_at", 0) - time.time() > 60)

    def _save(self):
        self.ctx.files.write("session.json", self.session)

    def _new_session(self, retried=False):
        token = self.ctx.access_token(self.account, force=retried)
        response = http("GET", f"{self.ctx.token}/1.0/sync/1.5",
                        {"Authorization": f"Bearer {token}",
                         "X-KeyID": self.account["kid"]})
        data = response.json() or {}
        if response.status == 401:
            reason = data.get("status") if isinstance(data, dict) else None
            if reason in ("invalid-client-state", "invalid-keysChangedAt",
                          "invalid-generation"):
                raise SyncError("keys-changed", "The account's keys changed "
                                "(a password reset?): sign in again "
                                "(:ws-sync-login).")
            if not retried:
                return self._new_session(retried=True)
            raise SyncError("signed-out", "The token server turned the "
                            "sign-in away: sign in again (:ws-sync-login).")
        if response.status != 200 or not isinstance(data, dict):
            raise server_failure(response, "Mozilla's token server")
        if data.get("hashalg", "sha256") != "sha256" or not data.get("id") \
                or not data.get("key") or not data.get("api_endpoint"):
            raise SyncError("server", "The token server's answer is unusable.")
        endpoint = data["api_endpoint"].rstrip("/")
        same = self.session.get("endpoint") == endpoint
        self.session = {
            "id": data["id"], "key": data["key"], "endpoint": endpoint,
            "kid": self.account["kid"],
            "expires_at": time.time() + int(data.get("duration") or 3600),
            "skew": self.session.get("skew", 0),
            # The collection keys stay while the server does.
            "keys": self.session.get("keys") if same else None,
        }
        self._save()

    def request(self, method, path, query=None, body=None, headers=None,
                retried=False):
        url = self.session["endpoint"] + path
        if query:
            url += "?" + urllib.parse.urlencode(query)
        sent = dict(headers or {})
        if body is not None:
            sent["Content-Type"] = "application/json"
        sent["Authorization"] = hawk_header(
            method, url, self.session["id"],
            self.session["key"].encode("utf-8"), body=body,
            now=time.time() + self.session.get("skew", 0))
        response = http(method, url, sent, body)
        wait = backoff_of(response)
        if wait and response.status < 400:
            self.backoff = wait
        if response.status == 401 and not retried:
            server = response.header_float("x-weave-timestamp")
            if server and abs(server - time.time() - self.session.get(
                    "skew", 0)) > SKEW_LIMIT:
                self.session["skew"] = server - time.time()
            else:
                self._new_session(retried=True)
            self._save()
            return self.request(method, path, query, body, headers,
                                retried=True)
        if response.status == 401:
            raise SyncError("signed-out", "The storage server turned the "
                            "sign-in away: sign in again (:ws-sync-login).")
        return response

    def _json(self, response, what):
        if response.status != 200:
            raise server_failure(response, "Mozilla's sync server")
        data = response.json()
        if data is None:
            raise SyncError("server", f"The sync server sent unreadable {what}.")
        return data

    def info_collections(self):
        data = self._json(self.request("GET", "/info/collections"),
                          "collections")
        return data if isinstance(data, dict) else {}

    def meta(self):
        """meta/global, checked: the Spaces engine must be there (Zen turns
        it on), in a version this program writes, and not declined."""
        response = self.request("GET", "/storage/meta/global")
        if response.status == 404:
            raise SyncError("not-set-up", "The account has no Firefox Sync "
                            "data yet: sign in to sync in Zen first.")
        bso = self._json(response, "meta/global")
        try:
            meta = json.loads(bso["payload"])
        except (KeyError, TypeError, ValueError):
            raise SyncError("server", "meta/global is unreadable.") from None
        if meta.get("storageVersion") != STORAGE_VERSION:
            raise SyncError("not-set-up", "The account's sync storage is "
                            f"version {meta.get('storageVersion')}, not "
                            f"{STORAGE_VERSION}.")
        engine = (meta.get("engines") or {}).get(ENGINE)
        if ENGINE in (meta.get("declined") or []) or not isinstance(engine, dict):
            raise SyncError("not-set-up", "Zen's Spaces sync is off for this "
                            "account: turn on \"Spaces\" in Zen's sync settings "
                            "(and sync Zen once).")
        version = engine.get("version", 0)
        if not isinstance(version, int) or version > ENGINE_VERSION:
            raise SyncError("not-set-up", "Zen syncs its spaces in a newer "
                            f"format ({version}) than this one knows "
                            f"({ENGINE_VERSION}).")
        return engine.get("syncID"), version

    def collection_key(self, crypto_modified):
        keys = self.session.get("keys")
        if not keys or keys.get("modified") != crypto_modified:
            response = self.request("GET", "/storage/crypto/keys")
            if response.status == 404:
                raise SyncError("not-set-up", "The account has no sync keys "
                                "yet: sign in to sync in Zen first.")
            bso = self._json(response, "crypto/keys")
            try:
                data = self.sync_key.decrypt(bso["payload"])
            except (ValueError, KeyError, TypeError):
                raise SyncError("keys-changed", "The sync keys can't be "
                                "opened with this sign-in: sign in again "
                                "(:ws-sync-login).") from None
            pair = (data.get("collections") or {}).get(COLLECTION) \
                or data.get("default")
            if not isinstance(pair, list) or len(pair) != 2:
                raise SyncError("server", "crypto/keys has no key for the "
                                "spaces.")
            keys = {"modified": crypto_modified, "pair": pair}
            self.session["keys"] = keys
            self._save()
        enc, mac = (base64.b64decode(k) for k in keys["pair"])
        return KeyBundle(enc, mac)

    def records(self, newer):
        """The collection's records changed after newer, and its timestamp."""
        out = []
        offset = None
        last_modified = None
        while True:
            query = {"full": 1, "newer": f"{newer:.2f}", "limit": PAGE,
                     "sort": "oldest"}
            if offset:
                query["offset"] = offset
            response = self.request("GET", f"/storage/{COLLECTION}", query)
            if response.status == 404:
                return [], newer
            page = self._json(response, "records")
            if not isinstance(page, list):
                raise SyncError("server", "The sync server sent no record list.")
            out.extend(page)
            modified = response.header_float("x-last-modified")
            if modified is not None:
                last_modified = modified
            offset = response.headers.get("x-weave-next-offset")
            if not offset:
                break
        return out, last_modified

    def post(self, bsos, since):
        """Upload records in chunks: (ids written, {id: why not}, timestamp)."""
        success, failed = [], {}
        chunk, size = [], 0
        last = since
        chunks = []
        for bso in bsos:
            length = len(bso["payload"]) + len(bso["id"]) + 40
            if len(bso["payload"]) > MAX_PAYLOAD_BYTES:
                failed[bso["id"]] = "too big"
                continue
            if chunk and (len(chunk) >= MAX_POST_RECORDS
                          or size + length > MAX_POST_BYTES):
                chunks.append(chunk)
                chunk, size = [], 0
            chunk.append(bso)
            size += length
        if chunk:
            chunks.append(chunk)
        for part in chunks:
            body = json.dumps(part).encode("utf-8")
            response = self.request(
                "POST", f"/storage/{COLLECTION}", body=body,
                headers={"X-If-Unmodified-Since": f"{last:.2f}"})
            if response.status == 412:
                raise SyncError("conflict", "Another device changed the spaces "
                                "meanwhile.")
            data = self._json(response, "upload result")
            success.extend(data.get("success") or [])
            failed.update(data.get("failed") or {})
            modified = response.header_float("x-last-modified")
            if modified is None:
                modified = data.get("modified")
            if isinstance(modified, (int, float)):
                last = float(modified)
        return success, failed, last


def fetch(ctx, args):
    storage = Storage(ctx)
    since = float(args.get("since") or 0)
    info = storage.info_collections()
    sync_id, version = storage.meta()
    key = storage.collection_key(info.get("crypto"))
    records, skipped = [], []
    last_modified = info.get(COLLECTION, since) or since
    if info.get(COLLECTION, 0) > since:
        bsos, modified = storage.records(since)
        if modified is not None:
            last_modified = modified
        for bso in bsos:
            bso_id = bso.get("id")
            try:
                clear = key.decrypt(bso.get("payload") or "")
            except ValueError:
                skipped.append(bso_id)
                continue
            if not isinstance(clear, dict) or clear.get("id") != bso_id:
                skipped.append(bso_id)
                continue
            item = {"id": bso_id, "modified": bso.get("modified")}
            if clear.get("deleted"):
                item["deleted"] = True
            else:
                item["cleartext"] = clear
            records.append(item)
    out = {"ok": True, "records": records, "skipped": skipped,
           "lastModified": float(last_modified or 0), "syncID": sync_id,
           "engineVersion": version}
    if storage.backoff:
        out["backoff"] = storage.backoff
    return out


def upload(ctx, args):
    storage = Storage(ctx)
    info = storage.info_collections()
    storage.meta()
    key = storage.collection_key(info.get("crypto"))
    bsos = []
    for record in args.get("records") or []:
        record_id = record.get("id")
        if not isinstance(record_id, str) or not record_id:
            continue
        cleartext = {"id": record_id, "deleted": True} if record.get("deleted") \
            else dict(record.get("cleartext") or {}, id=record_id)
        bsos.append({"id": record_id, "payload": key.encrypt(cleartext)})
    since = float(args.get("ifUnmodifiedSince") or 0)
    success, failed, last = storage.post(bsos, since)
    out = {"ok": True, "success": success, "failed": failed,
           "lastModified": last}
    if storage.backoff:
        out["backoff"] = storage.backoff
    return out


COMMANDS = {"login-start": login_start, "login-finish": login_finish,
            "status": status, "fetch": fetch, "upload": upload,
            "logout": logout}


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="matrix-zen-sync", description=__doc__.split("\n\n")[0])
    parser.add_argument("--state-dir", default=default_state_dir())
    parser.add_argument("--auth-url", default=AUTH_URL)
    parser.add_argument("--content-url", default=CONTENT_URL)
    parser.add_argument("--token-url", default=TOKEN_URL)
    parser.add_argument("--profile-url", default=PROFILE_URL)
    parser.add_argument("--client-id", default=CLIENT_ID)
    parser.add_argument("command", choices=sorted(COMMANDS))
    args = parser.parse_args(argv)
    payload = {}
    if not sys.stdin.isatty():
        text = sys.stdin.read().strip()
        if text:
            try:
                payload = json.loads(text)
            except ValueError:
                payload = None
    if not isinstance(payload, dict):
        result = {"ok": False, "error": "internal",
                  "message": "The input is not a JSON object."}
    else:
        try:
            result = COMMANDS[args.command](Context(args), payload)
        except SyncError as e:
            result = {"ok": False, "error": e.kind, "message": str(e)}
            if e.backoff:
                result["backoff"] = e.backoff
        except Exception as e:  # noqa: BLE001 - reported, not raised
            traceback.print_exc(file=sys.stderr)
            result = {"ok": False, "error": "internal",
                      "message": f"{type(e).__name__}: {e}"}
    json.dump(result, sys.stdout)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
