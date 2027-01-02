# vault-script — nx-vault's program: the Bitwarden vault, for the builds.
#
# Returns the program text; default.nix runs it with a Python that has
# cryptography and argon2-cffi. How it works is told in its own comment
# below. Inside the string, '' is written ''' and ${ is written ''${.
#
# A checkout's own copy runs before its builds (matrix build and
# eval-hosts.sh: NX_VAULT_TOOL=<this file>, install.sh), so the vault copy
# has the form that checkout's vault.nix reads. Read the text out of it with
#   nix-instantiate --eval --strict --json -E 'import ./vault-script.nix { }' | jq -r .
{ namesOnly ? false, hostConfig ? false, ... }:
let
  # Exact Matrix item names. The build reader and CLI use this same table during the switch.
  # Never infer a rename from a website, a field value, or a prefix shared with personal items.
  names = {
    "matrix-system-accounts" = "config-accounts";
    "matrix-desktop-settings" = "config-desktop";
    "fingerprint-enrollments" = "config-fingerprint-enrollments";
    "matrix-system-fingerprint-enrollments" = "config-fingerprint-enrollments";
    "mail-server" = "config-server-mail";
    "matrix-mail-server" = "config-server-mail";
    "matrix-rsshub-settings" = "config-server-rsshub";
    "rsshub" = "config-server-rsshub";
    "matrix-simplelogin-settings" = "config-server-simplelogin";
    "simplelogin" = "config-server-simplelogin";
    "matrix-vaultwarden-admin" = "config-server-vaultwarden-admin";
    "vaultwarden-admin" = "config-server-vaultwarden-admin";
    "matrix-system-services" = "config-services";
    "matrix-system-sudo-rules" = "config-sudo_rules";
    "sudo-rules" = "config-sudo_rules";
    "matrix-system-wifi" = "config-wifi";
    "wifi" = "config-wifi";
    "claude-api" = "key-claude-api";
    "claude_api" = "key-claude-api";
    "matrix-key-claude_api" = "key-claude-api";
    "claude-oauth" = "key-claude-oauth";
    "matrix-key-claude_oauth" = "key-claude-oauth";
    "fingerprint-psk" = "key-fingerprint-psk";
    "matrix-key-fingerprint_psk" = "key-fingerprint-psk";
    "Github repo token" = "key-github-repo";
    "anythingllm-api" = "key-server-anythingllm-api";
    "matrix-key-anythingllm_api" = "key-server-anythingllm-api";
    "anythingllm-jwt" = "key-server-anythingllm-jwt";
    "matrix-key-anythingllm_jwt" = "key-server-anythingllm-jwt";
    "anythingllm-sig-key" = "key-server-anythingllm-sig_key";
    "matrix-key-anythingllm_sig_key" = "key-server-anythingllm-sig_key";
    "anythingllm-sig-salt" = "key-server-anythingllm-sig_salt";
    "matrix-key-anythingllm_sig_salt" = "key-server-anythingllm-sig_salt";
    "cliproxyapi" = "key-server-cliproxyapi";
    "matrix-key-cliproxyapi" = "key-server-cliproxyapi";
    "cliproxyapi-management" = "key-server-cliproxyapi-management";
    "matrix-key-cliproxyapi_management" = "key-server-cliproxyapi-management";
    "focalboard-token" = "key-server-focalboard";
    "karakeep-api" = "key-server-karakeep-api";
    "matrix-key-karakeep_api" = "key-server-karakeep-api";
    "karakeep-meili" = "key-server-karakeep-meili";
    "matrix-key-karakeep_meili" = "key-server-karakeep-meili";
    "karakeep-nextauth" = "key-server-karakeep-nextauth";
    "matrix-key-karakeep_nextauth" = "key-server-karakeep-nextauth";
    "logs-token" = "key-server-logs";
    "matrix-nextcloud-agent" = "key-server-nextcloud-agent";
    "nextcloud-agent" = "key-server-nextcloud-agent";
    "nocodb-jwt" = "key-server-nocodb-jwt";
    "matrix-oracle" = "key-server-oracle";
    "rsshub access key" = "key-server-rsshub";
    "matrix-key-rsshub_youtube" = "key-server-rsshub-youtube";
    "rsshub-youtube" = "key-server-rsshub-youtube";
    "matrix-key-synapse_form" = "key-server-synapse-form";
    "synapse-form" = "key-server-synapse-form";
    "matrix-key-synapse_macaroon" = "key-server-synapse-macaroon";
    "synapse-macaroon" = "key-server-synapse-macaroon";
    "matrix-key-synapse_registration" = "key-server-synapse-registration";
    "synapse-registration" = "key-server-synapse-registration";
    "matrix-key-t3code_pairing" = "key-server-t3code-pairing";
    "t3code" = "key-server-t3code-pairing";
    "taiga-secret" = "key-server-taiga";
    "matrix-key-tailscale" = "key-tailscale";
    "tailscale" = "key-tailscale";
    "matrix-key-tailscale-samsung" = "key-tailscale-samsung";
    "tailscale-samsung" = "key-tailscale-samsung";
    "wireguard-proton-main-free" = "key-wireguard-proton-main_free";
    "wireguard-proton-mjolnir" = "key-wireguard-proton-mjolnir";
    "matrix-server-admin" = "login-server-admin";
    "server-admin" = "login-server-admin";
    "matrix-postgres-nextcloud" = "login-server-nextcloud-postgres";
    "postgres-nextcloud" = "login-server-nextcloud-postgres";
    "postgres-nocodb" = "login-server-nocodb-postgres";
    "matrix-simplelogin-users" = "login-server-simplelogin-users";
    "simpleloginUsers" = "login-server-simplelogin-users";
    "matrix-postgres-synapse" = "login-server-synapse-postgres";
    "postgres-synapse" = "login-server-synapse-postgres";
    "postgres-taiga" = "login-server-taiga-postgres";
    "matrix-vaultwarden-bitwarden" = "login-server-vaultwarden-bitwarden";
    "vaultwardenBitwarden" = "login-server-vaultwarden-bitwarden";
    "matrix-vaultwarden-users" = "login-server-vaultwarden-users";
    "vaultwardenUsers" = "login-server-vaultwarden-users";
    "matrix-logs" = "server-synapse-bot-logs";
    "matrix-music" = "server-synapse-bot-music";
    "matrix-rss" = "server-synapse-bot-rss";
    "matrix-aimodels" = "server-synapse-bridge-aimodels";
    "matrix-github" = "server-synapse-bridge-github";
    "appservice-google-classroom" = "server-synapse-bridge-google_classroom";
    "google-classroom-oauth" = "server-synapse-bridge-google_classroom-oauth";
    "matrix-bridge" = "server-synapse-bridge-matrix";
    "matrix-postmoogle" = "server-synapse-bridge-postmoogle";
    "matrix-key-postmoogle_data" = "server-synapse-bridge-postmoogle-data";
    "postmoogle-data" = "server-synapse-bridge-postmoogle-data";
    "matrix-sms" = "server-synapse-bridge-sms";
    "appservice-sms-kdeconnect" = "server-synapse-bridge-sms_kdeconnect";
    "matrix-key-appservice_sms_kdeconnect" = "server-synapse-bridge-sms_kdeconnect";
    "backup-logos" = "service-backup-logos";
    "matrix-backup-logos" = "service-backup-logos";
    "kdeconnect-mjolnir" = "service-kdeconnect-mjolnir";
    "kdeconnect-nebuchadnezzar" = "service-kdeconnect-nebuchadnezzar";
    "matrix-kdeconnect-nebuchadnezzar" = "service-kdeconnect-nebuchadnezzar";
    "matrix-room-analyzer" = "service-room-analyzer";
    "matrix-syncthing-logos" = "service-syncthing-logos";
    "syncthing-logos" = "service-syncthing-logos";
    "matrix-syncthing-mjolnir" = "service-syncthing-mjolnir";
    "syncthing-mjolnir" = "service-syncthing-mjolnir";
    "matrix-syncthing-nebuchadnezzar" = "service-syncthing-nebuchadnezzar";
    "syncthing-nebuchadnezzar" = "service-syncthing-nebuchadnezzar";
    "matrix-syncthing-osiris" = "service-syncthing-osiris";
    "syncthing-osiris" = "service-syncthing-osiris";
    "matrix-ssh-agent" = "ssh-agent";
    "matrix-ssh-host-samsung" = "ssh-host-samsung";
    "known-hosts" = "ssh-known_hosts";
    "matrix-ssh-known-hosts" = "ssh-known_hosts";
    "matrix-ssh-main" = "ssh-main";
    "matrix-ssh-samsung" = "ssh-samsung";
  };
in
if namesOnly then names else
''
#!/usr/bin/env python3
# nx-vault — the Bitwarden vault, for the builds: every item is fetched before each build, so no secret has to
# live in the repository. matrix/helpers/vault.nix reads what it fetches, as vault.<item>.<field>.
#
# How it works:
#   1. The first time (setup; the first build asks for it by itself): the vault's address, the account's email and
#      its master password. It logs in the way a Bitwarden app does and keeps two things in
#      /var/lib/matrix-vault/access.json, which only you can read: the account's API key (made when it has none;
#      it does not expire) and the key that opens the items. The master password is kept nowhere. A new master
#      password changes neither; only rotating the account's encryption key makes setup needed again.
#   2. Before every build (matrix build, matrix update, install.sh and eval-hosts.sh run pull), logs in with that API key,
#      fetches every item, opens it, and writes them all to /run/matrix-vault/vault.json, which is in memory
#      only: gone at the next reboot, replaced at the next build.
#   3. The vaults are tried in order, those in /etc/matrix-vault/servers.json first (Vaultwarden on mjolnir, then
#      bitwarden.com, which keeps a copy of it), then any other one set up here. The first one that answers is
#      used. When none does, the copy fetched earlier since the last reboot is used, and the build is told so.
#   4. A vault in that list with no access here yet is set up from the vault itself, from its login item: the item
#      whose address is that vault (its user and password, and its API key as the fields id and key, when it has
#      them). So the bitwarden.com copy is ready before mjolnir is ever away, and a machine set up from
#      bitwarden.com (a new one, not on the tailnet yet) takes up mjolnir's vault once it can reach it.
#   5. Every item gets the same field names, whatever it calls them itself: user, mail, password, key, pub, id,
#      host, port, url, expire, generate, totp, notes (COMMON below says which names count as which). A card has
#      cardholder, brand, number, expMonth, expYear and code too. Its other
#      fields keep their own names, in camelCase. Several items with one name (six logins called mega.nz), or
#      called <name>1, <name>2, …, are one block, blocks.<name>: accounts used together, like the Mega
#      accounts of one cloud disk. A value too long for one field (bitwarden.com takes 5000 encrypted characters)
#      is kept in fields <name>#1, <name>#2, … and read back as one: the fingerprint enrollments.
#   6. renew: an item whose expire date is near or past (or one named) gets a new value, made the way its generate
#      field says: a link is opened in the browser and the new value typed in, a kind (hex:64, password:32,
#      ed25519, wireguard, …) is made here. It goes into the first vault of the list (Vaultwarden), never into the
#      bitwarden.com copy, which is overwritten from it.
#   7. login: makes or changes a login, from a JSON request on stdin (what a browser saves: its user, password,
#      addresses, one-time code secret, passkey), in the first vault of the list; the copy is fetched again after.
#      Each item of the copy has its id as _id, which a change names. A login's passkeys, opened, are its
#      passkeys: a list, each with its key as the apps keep it (keyValue, PKCS#8 in base64url).
#   8. check-password: whether the master password on stdin opens the account key kept here, as a Bitwarden app
#      checks a person before a passkey signs in with user verification; --from-vault takes the password of the
#      vault's own login item instead, so nothing is typed.
#   9. put: makes or changes whole items, by name, from a JSON request on stdin; what `matrix vault create-key`
#      stores a new key with, asking nothing.
#  10. organize: names start with what an item is (host- login- ssh- server- service- key- config-). Previews, then
#      on Vaultwarden renames the older names in the Matrix folder, moves a generated secret from a login's password
#      to its key, puts a machine's login into its host-<name>, and gives a website login's API key an item of its
#      own. What it takes away (that key, a machine's old login, to the trash) goes last, once its copy is verified.
#  11. import-settings: check the three private settings notes on stdin. With --apply, create missing notes only.
#  12. manage.py handles key, item and create-key using this same reader and writer.
#
# Commands:   nx-vault pull | setup [server] | status | list | renew [item…] | set <item> <field> (value on stdin)
#             | login (a JSON request on stdin) | put (a JSON request on stdin)
#             | check-password (the master password on stdin) | organize [--apply CODE]
# `matrix vault` (matrix/system/nx-vault/matrix-vault-script.nix) is how a person uses it.
# Answers given beforehand (scripts, tests): NX_VAULT_SERVER, NX_VAULT_EMAIL, NX_VAULT_PASSWORD, NX_VAULT_CODE
# (a two-step login or new-device code), NX_VAULT_YES=1 (renew asks nothing).
# MATRIX_VAULT_ACCESS, MATRIX_VAULT_FILE and MATRIX_VAULT_SERVERS move access.json, vault.json and servers.json.
# Never prints a secret: names, kinds, dates and field names only.
import argparse
import base64
import datetime
import getpass
import hashlib
import hmac
import json
import os
import re
import secrets
import shutil
import socket
import ssl
import string
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import uuid
import warnings

from cryptography.hazmat.primitives import hashes, padding, serialization
from cryptography.hazmat.primitives.asymmetric import ed25519, rsa, x25519
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.kdf.hkdf import HKDFExpand

ACCESS_FILE = os.environ.get("MATRIX_VAULT_ACCESS") or "/var/lib/matrix-vault/access.json"
COPY_FILE = os.environ.get("MATRIX_VAULT_FILE") or "/run/matrix-vault/vault.json"
SERVERS_FILE = os.environ.get("MATRIX_VAULT_SERVERS") or "/etc/matrix-vault/servers.json"
BITWARDEN_US = "https://vault.bitwarden.com"
BITWARDEN_EU = "https://vault.bitwarden.eu"
MATRIX_NAMES = ${builtins.toJSON names}

# What it tells the server it is: the Bitwarden command-line app on Linux, of a version that is given SSH key items
# (an older one is not sent them).
DEVICE_TYPE = "25"
CLIENT_VERSION = "2025.12.0"

# A field's own name, simplified (lower case, letters and digits only) -> its common name. The item's own
# username, password, TOTP, address and SSH keys come first; a field only takes a common name still free.
COMMON = {
    "user": "user", "username": "user", "login": "user", "account": "user", "accountname": "user",
    "kullanıcı": "user", "kullanıcıadı": "user",
    "mail": "mail", "email": "mail", "emailaddress": "mail", "eposta": "mail",
    "password": "password", "pass": "password", "passwd": "password", "passphrase": "password", "pwd": "password",
    "şifre": "password", "parola": "password",
    "key": "key", "apikey": "key", "secret": "key", "secretkey": "key", "token": "key", "apitoken": "key",
    "accesstoken": "key", "authtoken": "key", "clientsecret": "key", "privatekey": "key", "apppassword": "key",
    "anahtar": "key",
    "pub": "pub", "pubkey": "pub", "publickey": "pub",
    "id": "id", "clientid": "id", "appid": "id", "accountid": "id", "deviceid": "id", "keyid": "id", "userid": "id",
    "host": "host", "hostname": "host", "server": "host", "sunucu": "host",
    "port": "port",
    "url": "url", "uri": "url", "link": "url", "website": "url", "site": "url",
    "expire": "expire", "expires": "expire", "expiry": "expire", "expiration": "expire", "expirationdate": "expire",
    "expirydate": "expire", "expiresat": "expire", "expireson": "expire", "validuntil": "expire",
    "sonkullanma": "expire", "sonkullanmatarihi": "expire", "bitiş": "expire",
    "generate": "generate", "regenerate": "generate", "renew": "generate", "rotate": "generate",
    "generator": "generate", "yenile": "generate",
    "totp": "totp", "otp": "totp", "2fa": "totp",
    "notes": "notes", "note": "notes",
}
# A field holds at most 5000 encrypted characters on bitwarden.com, which keeps the vault's copy. A longer value goes
# into fields <name>#1, <name>#2, … of at most this many bytes each (encrypted, about 4700), joined again when read.
CHUNK = 3500
CHUNKED = re.compile(r"^(.+)#(\d+)$")
KINDS = {1: "login", 2: "note", 3: "card", 4: "identity", 5: "ssh"}
RESERVED = {"name", "kind", "folder", "urls", "fingerprint", "updated", "passkeys"}
# A passkey's values, as a Bitwarden app keeps them in a login (all locked but creationDate).
PASSKEY_FIELDS = ("credentialId", "keyType", "keyAlgorithm", "keyCurve", "keyValue", "rpId", "rpName", "userHandle",
                  "userName", "userDisplayName", "counter", "discoverable")


class Failure(Exception):
    """Something that stops the command; the message says what to do."""


class Unreachable(Failure):
    """The server did not answer: try the next one."""


class BadKey(Failure):
    """A value did not open: the key is not the one it was locked with."""


def say(text):
    print(text, file=sys.stderr, flush=True)


def b64(data):
    return base64.b64encode(data).decode()


def unb64(text):
    return base64.b64decode(text + "=" * (-len(text) % 4))


def now_utc():
    return datetime.datetime.now(datetime.timezone.utc)


def lower_keys(value):
    """The server's answer with every key in camelCase: Vaultwarden and bitwarden.com have both sent PascalCase."""
    if isinstance(value, dict):
        return {(k[:1].lower() + k[1:] if isinstance(k, str) else k): lower_keys(v) for k, v in value.items()}
    if isinstance(value, list):
        return [lower_keys(v) for v in value]
    return value


# ---------------------------------------------------------------- questions

def ask(question, env=None, secret=False, default=""):
    """An answer given beforehand (env), else typed in; with no terminal to ask on, a Failure that names the env."""
    if env and env in os.environ:
        return os.environ[env].strip()
    if not sys.stdin.isatty():
        raise Failure(f"There is no terminal to ask on: {question}" + (f" (give it as {env}=…)" if env else ""))
    prompt = f"{question}{f' [{default}]' if default else '''}: "
    if secret:
        answer = getpass.getpass(prompt)
    else:
        print(prompt, end="", file=sys.stderr, flush=True)
        answer = sys.stdin.readline()
        if not answer:
            raise Failure(f"No answer: {question}")
    return answer.strip() or default


def ask_yes(question, default=False):
    if os.environ.get("NX_VAULT_YES") == "1":
        return True
    answer = ask(f"{question} {'[Y/n]' if default else '[y/N]'}").lower()
    return default if not answer else answer in ("y", "yes", "e", "evet")


def ask_code(question):
    """A one-time code (two-step login, a new device's email): typed, or NX_VAULT_CODE once."""
    code = os.environ.pop("NX_VAULT_CODE", None)
    if code is not None:
        return code.strip()
    return ask(question).replace(" ", "")


# ---------------------------------------------------------------- files

def read_json(path, default):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except FileNotFoundError:
        return default
    except PermissionError:
        raise Failure(f"{path} is there, but you cannot read it: it belongs to another user "
                      f"(sudo chown {os.getuid()}:{os.getgid()} {path})") from None
    except ValueError as error:
        raise Failure(f"{path} is not valid JSON ({error})") from None


def ensure_dir(path):
    """The folder of access.json or vault.json: yours, only yours. Made with sudo once when it is not there yet
    (the nx-vault module makes both at every boot; this is for a machine that has not been built with it)."""
    if os.path.isdir(path) and os.access(path, os.W_OK):
        return
    try:
        os.makedirs(path, mode=0o700, exist_ok=True)
        if os.access(path, os.W_OK):
            return
    except PermissionError:
        pass
    say(f"nx-vault: making {path} for {getpass.getuser()} (once, with sudo)")
    done = subprocess.run(["sudo", "install", "-d", "-m", "0700", "-o", str(os.getuid()), "-g", str(os.getgid()),
                           path])
    if done.returncode != 0 or not os.access(path, os.W_OK):
        raise Failure(f"Could not make {path}, which nx-vault keeps its files in.")


def write_private(path, data, *, raw=False):
    """Written whole (a reader never sees half of it), readable by its owner only."""
    if path == COPY_FILE:
        write_host_modules(data)
    folder = os.path.dirname(path) or "."
    ensure_dir(folder)
    handle, temp = tempfile.mkstemp(dir=folder, prefix=".nx-vault-")
    try:
        with os.fdopen(handle, "w", encoding="utf-8") as out:
            if raw:
                out.write(data)
            else:
                json.dump(data, out, indent=1, ensure_ascii=False, sort_keys=True)
                out.write("\n")
            out.flush()
            os.fsync(out.fileno())
        os.chmod(temp, 0o600)
        os.replace(temp, path)
    except BaseException:
        if os.path.exists(temp):
            os.unlink(temp)
        raise


def listed_servers():
    """The vaults the builds use, in order: /etc/matrix-vault/servers.json (programs.nx-vault.servers)."""
    data = read_json(SERVERS_FILE, [])
    servers = data.get("servers", []) if isinstance(data, dict) else data
    return [server_url(s) for s in servers if isinstance(s, str) and s.strip()]


# ---------------------------------------------------------------- addresses

def server_url(text):
    """A vault's address as typed (bitwarden.com, eu, mjolnir.tail1234.ts.net/vault, a link to its login page)
    -> its base address, https://host[:port][/path]."""
    text = text.strip()
    low = text.lower()
    if low in ("us", "bitwarden", "bitwarden.com"):
        return BITWARDEN_US
    if low in ("eu", "bitwarden.eu"):
        return BITWARDEN_EU
    if "://" not in text:
        text = "https://" + text
    parts = urllib.parse.urlsplit(text)
    host = (parts.hostname or "").lower()
    if host == "bitwarden.com" or host.endswith(".bitwarden.com"):
        return BITWARDEN_US
    if host == "bitwarden.eu" or host.endswith(".bitwarden.eu"):
        return BITWARDEN_EU
    path = parts.path.rstrip("/")
    for tail in ("/#", "/login", "/admin"):
        if path.endswith(tail):
            path = path[: -len(tail)]
    netloc = host + (f":{parts.port}" if parts.port else "")
    return f"{parts.scheme.lower()}://{netloc}{path}"


def endpoints(server):
    """(api, identity) of a vault: bitwarden.com's live on servers of their own, a self-hosted one's under it."""
    if server == BITWARDEN_US:
        return "https://api.bitwarden.com", "https://identity.bitwarden.com"
    if server == BITWARDEN_EU:
        return "https://api.bitwarden.eu", "https://identity.bitwarden.eu"
    return server + "/api", server + "/identity"


def is_bitwarden(server):
    return server in (BITWARDEN_US, BITWARDEN_EU)


def label(server):
    parts = urllib.parse.urlsplit(server)
    return (parts.hostname or server) + (f":{parts.port}" if parts.port else "")


# ---------------------------------------------------------------- the server

def request(method, url, json_body=None, form=None, token=None, headers=None, timeout=8):
    """(status, answer) of one call; Unreachable when the server does not answer at all. A short wait: a vault
    that is away (mjolnir off) holds up every build until the next one is tried."""
    head = {"Accept": "application/json", "User-Agent": f"nx-vault/{CLIENT_VERSION}", "Device-Type": DEVICE_TYPE,
            "Bitwarden-Client-Name": "cli", "Bitwarden-Client-Version": CLIENT_VERSION}
    body = None
    if json_body is not None:
        body = json.dumps(json_body).encode()
        head["Content-Type"] = "application/json; charset=utf-8"
    elif form is not None:
        body = urllib.parse.urlencode(form).encode()
        head["Content-Type"] = "application/x-www-form-urlencoded; charset=utf-8"
    if token:
        head["Authorization"] = "Bearer " + token
    head.update(headers or {})
    req = urllib.request.Request(url, data=body, method=method, headers=head)
    try:
        with urllib.request.urlopen(req, timeout=timeout, context=ssl.create_default_context()) as response:
            status, text = response.status, response.read()
    except urllib.error.HTTPError as error:
        status, text = error.code, error.read()
    except (urllib.error.URLError, socket.timeout, ConnectionError, ssl.SSLError, OSError) as error:
        why = getattr(error, "reason", None) or error
        raise Unreachable(f"{label(url)} does not answer ({why})") from None
    try:
        return status, lower_keys(json.loads(text)) if text else None
    except ValueError:
        return status, text.decode(errors="replace")


def error_text(status, answer):
    if isinstance(answer, dict):
        model = answer.get("errorModel") or {}
        for value in (answer.get("message"), model.get("message"), answer.get("error_description"),
                      answer.get("error")):
            if value:
                return str(value)
    if status == 429:
        return "too many logins in a short time; wait a minute and try again"
    return f"HTTP {status}" + (f": {answer.strip()[:160]}" if isinstance(answer, str) and answer.strip() else "")


def token_sub(token):
    """The account's id: the "sub" of its access token."""
    payload = token.split(".")[1]
    return json.loads(unb64(payload.replace("-", "+").replace("_", "/")))["sub"]


# ---------------------------------------------------------------- keys

class SymKey:
    """A key that locks values: 32 bytes for AES-256-CBC, 32 for their HMAC-SHA256."""

    def __init__(self, raw):
        if len(raw) != 64:
            raise BadKey("a key of the wrong length")
        self.raw, self.enc, self.mac = raw, raw[:32], raw[32:]


def stretch(master):
    return SymKey(HKDFExpand(hashes.SHA256(), 32, b"enc").derive(master)
                  + HKDFExpand(hashes.SHA256(), 32, b"mac").derive(master))


def aes_open(key, iv, body):
    decryptor = Cipher(algorithms.AES(key), modes.CBC(iv)).decryptor()
    plain = decryptor.update(body) + decryptor.finalize()
    unpadder = padding.PKCS7(128).unpadder()
    return unpadder.update(plain) + unpadder.finalize()


def decrypt(text, key):
    """A Bitwarden value, "2.iv|data|mac" (AES-256-CBC with HMAC-SHA256), opened with key."""
    kind, _, rest = text.partition(".")
    parts = rest.split("|")
    if kind != "2" or len(parts) != 3:
        raise Failure(f"a value locked the way {kind}, which nx-vault cannot open")
    iv, body, tag = (unb64(p) for p in parts)
    if not hmac.compare_digest(hmac.new(key.mac, iv + body, hashlib.sha256).digest(), tag):
        raise BadKey("the key does not open it")
    return aes_open(key.enc, iv, body)


def encrypt(data, key):
    if isinstance(data, str):
        data = data.encode()
    iv = os.urandom(16)
    padder = padding.PKCS7(128).padder()
    plain = padder.update(data) + padder.finalize()
    encryptor = Cipher(algorithms.AES(key.enc), modes.CBC(iv)).encryptor()
    body = encryptor.update(plain) + encryptor.finalize()
    tag = hmac.new(key.mac, iv + body, hashlib.sha256).digest()
    return f"2.{b64(iv)}|{b64(body)}|{b64(tag)}"


def kdf_of(answer):
    """The account's key settings from prelogin: (type, iterations, memory MiB, parallelism)."""
    settings = answer.get("kdfSettings") or {}
    kind = answer.get("kdf", settings.get("kdfType", 0)) or 0
    iterations = answer.get("kdfIterations") or settings.get("iterations")
    memory = answer.get("kdfMemory") or settings.get("memory")
    parallelism = answer.get("kdfParallelism") or settings.get("parallelism")
    return int(kind), int(iterations or 600000), int(memory or 64), int(parallelism or 4)


def master_key(password, salt, kdf):
    kind, iterations, memory, parallelism = kdf
    if kind == 0:
        return hashlib.pbkdf2_hmac("sha256", password.encode(), salt.encode(), iterations, 32)
    if kind == 1:
        try:
            from argon2.low_level import Type, hash_secret_raw
        except ImportError:
            raise Failure("The account's key is made with Argon2id, and this Python has no argon2 module "
                          "(python3Packages.argon2-cffi).") from None
        return hash_secret_raw(password.encode(), hashlib.sha256(salt.encode()).digest(), time_cost=iterations,
                               memory_cost=memory * 1024, parallelism=parallelism, hash_len=32, type=Type.ID)
    raise Failure(f"The account's key is made a way nx-vault does not know (KDF {kind}).")


def password_hash(master, password):
    return b64(hashlib.pbkdf2_hmac("sha256", master, password.encode(), 1, 32))


def open_user_key(protected, master):
    """The account's key, from its copy locked with the master key."""
    if not protected:
        raise Failure("The server gave no account key: this account cannot be opened with a master password.")
    if protected.startswith("0."):
        # The oldest accounts: locked with the master key itself, without a MAC.
        iv, body = (unb64(p) for p in protected[2:].split("|"))
        return SymKey(aes_open(master, iv, body))
    try:
        return SymKey(decrypt(protected, stretch(master)))
    except BadKey:
        raise Failure("The master password is wrong.") from None


def protected_key(answer):
    """The account key's locked copy in a login answer, where the server puts it (older and newer servers)."""
    options = answer.get("userDecryptionOptions") or {}
    unlock = options.get("masterPasswordUnlock") or {}
    return answer.get("key") or unlock.get("masterKeyEncryptedUserKey")


# ---------------------------------------------------------------- logging in

class Device:
    """This machine as the vault sees it: one id for good, so each login is the same known device (bitwarden.com
    mails about every new one)."""

    def __init__(self, access):
        device = access.setdefault("device", {})
        self.new = "id" not in device
        device.setdefault("id", str(uuid.uuid4()))
        device.setdefault("name", f"nx-vault on {socket.gethostname()}")
        self.id, self.name = device["id"], device["name"]

    def form(self):
        return {"deviceType": DEVICE_TYPE, "deviceIdentifier": self.id, "deviceName": self.name}


def prelogin(server, email):
    api, identity = endpoints(server)
    status, answer = request("POST", identity + "/accounts/prelogin", json_body={"email": email})
    if status == 404:
        status, answer = request("POST", api + "/accounts/prelogin", json_body={"email": email})
    if status != 200 or not isinstance(answer, dict):
        raise Failure(f"{label(server)}: could not ask how the account's key is made: {error_text(status, answer)}")
    return kdf_of(answer), (answer.get("salt") or email.strip().lower())


def unlock(server, email, password):
    kdf, salt = prelogin(server, email)
    master = master_key(password, salt, kdf)
    return master, password_hash(master, password)


def two_step(server, answer, form, email, hashed, interactive):
    """The code of a two-step login, added to form. Authenticator apps, YubiKey OTP and email are the ones a person
    can type; for the others (Duo, a passkey) the account's API key is the way in."""
    providers = answer.get("twoFactorProviders") or list((answer.get("twoFactorProviders2") or {}).keys())
    providers = [str(p) for p in providers]
    if not interactive:
        raise Failure(f"{label(server)} asks for a two-step login code, and nobody is here to type it.")
    api, _ = endpoints(server)
    for provider, what in (("0", "the code from your authenticator app"), ("3", "a touch of your YubiKey"),
                           ("1", "the code it sent by email")):
        if provider not in providers:
            continue
        if provider == "1":
            status, reply = request("POST", api + "/two-factor/send-email-login", json_body={
                "email": email, "masterPasswordHash": hashed, "deviceIdentifier": form["deviceIdentifier"]})
            if status not in (200, 204):
                raise Failure(f"{label(server)}: could not send the code by email: {error_text(status, reply)}")
        form.update(twoFactorToken=ask_code(f"Two-step login: {what}"), twoFactorProvider=provider,
                    twoFactorRemember="0")
        return
    raise Failure(f"{label(server)} wants a two-step login nx-vault cannot type (Duo, a passkey). Give the account's "
                  f"API key instead: nx-vault setup --api-key (web vault: Settings > Security > Keys).")


def password_login(server, email, password, device, interactive):
    """Email and master password -> (access token, answer, master key, password hash). Asks for a two-step or
    new-device code when the server wants one and a person is here."""
    master, hashed = unlock(server, email, password)
    _, identity = endpoints(server)
    form = {"grant_type": "password", "username": email, "password": hashed, "scope": "api offline_access",
            "client_id": "cli", **device.form()}
    # bitwarden.com wants the email in this header too (base64url, unpadded).
    headers = {"Auth-Email": base64.urlsafe_b64encode(email.encode()).decode().rstrip("=")}
    for _ in range(4):
        status, answer = request("POST", identity + "/connect/token", form=form, headers=headers)
        if status == 200 and isinstance(answer, dict) and answer.get("access_token"):
            return answer["access_token"], answer, master, hashed
        answer = answer if isinstance(answer, dict) else {}
        if (answer.get("twoFactorProviders") or answer.get("twoFactorProviders2")) and "twoFactorToken" not in form:
            two_step(server, answer, form, email, hashed, interactive)
            continue
        message = error_text(status, answer)
        if "new device" in message.lower() and "newDeviceOtp" not in form:
            # bitwarden.com, for an account without two-step login: a code by email for each new device.
            if not interactive:
                raise Failure(f"{label(server)} wants the code it sent to {email} for a new device, and nobody is "
                              f"here to type it.")
            form["newDeviceOtp"] = ask_code(f"{label(server)} sent a code to {email} for this new device. The code")
            continue
        raise Failure(f"{label(server)} refused the login: {message}")
    raise Failure(f"{label(server)} refused the login after the codes.")


def api_login(server, entry, device):
    """The kept API key -> (access token, answer). Unreachable when the server does not answer."""
    _, identity = endpoints(server)
    form = {"grant_type": "client_credentials", "client_id": entry["clientId"], "client_secret":
            entry["clientSecret"], "scope": "api", **device.form()}
    status, answer = request("POST", identity + "/connect/token", form=form)
    if status == 200 and isinstance(answer, dict) and answer.get("access_token"):
        return answer["access_token"], answer
    message = error_text(status, answer)
    if status == 429 or "too many login requests" in message.lower():
        raise Failure(f"Too many login requests to {label(server)}. Wait for the rate limit to clear and try again.")
    if status in (400, 401) and "invalid_client" in str(answer).lower() + message.lower():
        message += " (the API key was changed or deleted: nx-vault setup sets it up again)"
    raise Failure(f"{label(server)} refused the API key: {message}")


def new_access(server, email, password, device, interactive, client_id=None, client_secret=None):
    """Logs in once with the master password and returns what pull needs from then on: the API key and the
    account key. With client_id and client_secret (an API key given), no two-step or new-device code is asked."""
    if client_id and client_secret:
        entry = {"clientId": client_id, "clientSecret": client_secret}
        token, answer = api_login(server, entry, device)
        master, _ = unlock(server, email, password)
        user_key = open_user_key(protected_key(answer), master)
        user_id = token_sub(token)
    else:
        token, answer, master, hashed = password_login(server, email, password, device, interactive)
        user_key = open_user_key(protected_key(answer), master)
        user_id = token_sub(token)
        api, _ = endpoints(server)
        # The account's API key: the one it has (it is not changed), or a new one when it has none.
        status, reply = request("POST", api + "/accounts/api-key", json_body={"masterPasswordHash": hashed},
                                token=token)
        if status != 200 or not isinstance(reply, dict) or not reply.get("apiKey"):
            raise Failure(f"{label(server)} gave no API key: {error_text(status, reply)}")
        client_id, client_secret = f"user.{user_id}", reply["apiKey"]
    return {"url": server, "email": email, "userId": user_id, "clientId": client_id, "clientSecret": client_secret,
            "userKey": b64(user_key.raw), "added": now_utc().date().isoformat()}


# ---------------------------------------------------------------- items

def simple(name):
    return "".join(ch for ch in name.lower() if ch.isalnum())


def camel(name):
    words = re.findall(r"[^\W_]+", name)
    if not words:
        return ""
    head = words[0][:1].lower() + words[0][1:]
    return head + "".join(w[:1].upper() + w[1:] for w in words[1:])


def expire_value(text):
    """A date as YYYY-MM-DD, never, or unknown; what cannot be read stays as written (the health check fails it)."""
    raw = text.strip()
    low = raw.lower()
    if low in ("never", "none", "no", "-", "hiç", "yok", "süresiz", "asla"):
        return "never"
    if low in ("", "unknown", "?", "bilinmiyor"):
        return "unknown"
    for fmt in ("%Y-%m-%d", "%d.%m.%Y", "%d/%m/%Y", "%Y/%m/%d", "%Y.%m.%d", "%d-%m-%Y"):
        try:
            return datetime.datetime.strptime(raw[:10], fmt).date().isoformat()
        except ValueError:
            pass
    return raw


def open_items(sync, user_key):
    """Every item of the account, opened: [(id, item)]. Items in the trash and organizations' items are left out."""
    try:
        decrypt((sync.get("profile") or {}).get("privateKey") or "", user_key)
    except BadKey:
        raise BadKey("The key kept for this vault no longer opens it: the account's encryption key was changed. "
                     "Set it up again: nx-vault setup") from None
    except Failure:
        pass   # an account without a key pair: its items show whether the key fits

    folders = {}
    for folder in sync.get("folders") or []:
        try:
            folders[folder["id"]] = decrypt(folder["name"], user_key).decode()
        except (Failure, KeyError, ValueError):
            pass
    opened, left, broken = [], {"trash": 0, "organization": 0, "unreadable": 0}, []
    for cipher in sync.get("ciphers") or []:
        if cipher.get("deletedDate"):
            left["trash"] += 1
            continue
        if cipher.get("organizationId"):
            left["organization"] += 1
            continue
        try:
            opened.append((cipher.get("id"), open_item(cipher, user_key, folders)))
        except (Failure, ValueError, UnicodeDecodeError):
            # One item that does not open (locked for another account by a broken app) is left out, not the vault.
            left["unreadable"] += 1
            broken.append(cipher.get("id") or "?")
    if broken and not opened:
        raise BadKey("The key kept for this vault opens none of its items: the account's encryption key was "
                     "changed. Set it up again: nx-vault setup")
    if broken:
        say(f"nx-vault: {len(broken)} item(s) did not open and are left out (id {', '.join(broken)})")
    return opened, left


def item_key(cipher, user_key):
    """The key of one item: its own (newer apps give each item one, locked with the account key), else the
    account key."""
    own = cipher.get("key")
    return SymKey(decrypt(own, user_key)) if own else user_key


def chunks(value):
    """A value as the pieces its fields hold: itself when it fits one field, else pieces of CHUNK bytes, never
    cutting a character in two."""
    data = value.encode()
    if len(data) <= CHUNK:
        return [value]
    parts, start = [], 0
    while start < len(data):
        end = min(start + CHUNK, len(data))
        while end < len(data) and (data[end] & 0xC0) == 0x80:
            end -= 1
        parts.append(data[start:end].decode())
        start = end
    return parts


def field_entries(name, value, hidden, key):
    """The field (or fields, for a long value) that hold name = value, locked with key. True and False are a
    boolean field."""
    if isinstance(value, bool):
        return [{"type": 2, "name": encrypt(name, key), "value": encrypt("true" if value else "false", key),
                 "linkedId": None}]
    parts = chunks(str(value))
    names = [name] if len(parts) == 1 else [f"{name}#{i}" for i in range(1, len(parts) + 1)]
    return [{"type": 1 if hidden else 0, "name": encrypt(n, key), "value": encrypt(p, key), "linkedId": None}
            for n, p in zip(names, parts)]


def joined_fields(fields, text):
    """An item's fields as (name, type, value, linkedId), the pieces of a long value (name#1, name#2, …) joined
    back into one."""
    out, pieces = [], {}
    for field in fields:
        name = (text(field.get("name")) or "").strip()
        value = text(field.get("value")) if field.get("type") != 3 else None
        match = CHUNKED.match(name)
        if match and field.get("type") != 3:
            if match.group(1) not in pieces:
                pieces[match.group(1)] = []
                out.append([match.group(1), field.get("type"), None, None])
            pieces[match.group(1)].append((int(match.group(2)), value or ""))
            continue
        out.append([name, field.get("type"), value, field.get("linkedId")])
    for entry in out:
        if entry[0] in pieces and entry[2] is None:
            entry[2] = "".join(v for _, v in sorted(pieces[entry[0]]))
    return out


def open_item(cipher, user_key, folders):
    key = item_key(cipher, user_key)

    def text(value):
        if not value:
            return None
        return decrypt(value, key).decode()

    kind = KINDS.get(cipher.get("type"), "other")
    item = {"name": (text(cipher.get("name")) or "").strip(), "kind": kind}
    if cipher.get("id"):
        item["_id"] = cipher["id"]
    if cipher.get("folderId") in folders:
        item["folder"] = folders[cipher["folderId"]]
    if cipher.get("revisionDate"):
        item["updated"] = cipher["revisionDate"]
    if cipher.get("archivedDate"):
        item["_archived"] = True

    def put(name, value):
        if value is not None and value != "" and name not in item:
            item[name] = value
            return True
        return False

    login = cipher.get("login") or {}
    put("user", text(login.get("username")))
    put("password", text(login.get("password")))
    put("totp", text(login.get("totp")))
    urls = [u for u in (text(entry.get("uri")) for entry in login.get("uris") or []) if u]
    if urls:
        item["urls"] = urls
        item["url"] = urls[0]
    passkeys = []
    for credential in login.get("fido2Credentials") or []:
        opened_key = {name: text(credential.get(name)) for name in PASSKEY_FIELDS}
        opened_key["creationDate"] = credential.get("creationDate")
        passkeys.append({k: v for k, v in opened_key.items() if v not in (None, "")})
    if passkeys:
        item["passkeys"] = passkeys
    ssh = cipher.get("sshKey") or {}
    put("key", text(ssh.get("privateKey")))
    put("pub", text(ssh.get("publicKey")))
    put("fingerprint", text(ssh.get("keyFingerprint")))
    identity = cipher.get("identity") or {}
    put("user", text(identity.get("username")))
    put("mail", text(identity.get("email")))
    card = cipher.get("card") or {}
    month, year = text(card.get("expMonth")), text(card.get("expYear"))
    # A card's own fields, for a browser to fill a payment form with (qutebrowser's matrix-bitwarden).
    put("cardholder", text(card.get("cardholderName")))
    put("brand", text(card.get("brand")))
    put("number", text(card.get("number")))
    put("expMonth", month)
    put("expYear", year)
    put("code", text(card.get("code")))
    put("notes", text(cipher.get("notes")))
    linked = {100: item.get("user"), 101: item.get("password")}

    for name, kind_of_field, value, linked_id in joined_fields(cipher.get("fields") or [], text):
        if not name:
            continue
        if kind_of_field == 3:
            value = linked.get(linked_id)
        elif kind_of_field == 2:
            value = (value or "").lower() == "true"
        common = COMMON.get(simple(name))
        if common == "expire" and isinstance(value, str):
            value = expire_value(value)
        # A port is a number: port, "IMAP port", "smtp port".
        if simple(name).endswith("port") and isinstance(value, str) and value.strip().isdigit():
            value = int(value.strip())
        if common and put(common, value):
            continue
        own = camel(name)
        if own and own not in RESERVED:
            put(own, value)

    if "expire" not in item and year and year.isdigit() and month and month.isdigit() and 1 <= int(month) <= 12:
        # A card says when it expires: the last day of its month.
        first_of_next = datetime.date(int(year) + int(month) // 12, int(month) % 12 + 1, 1)
        item["expire"] = (first_of_next - datetime.timedelta(days=1)).isoformat()
    if "mail" not in item and "@" in (item.get("user") or ""):
        item["mail"] = item["user"]
    return item


# A numbered name: a word, then its number (mega1, mega-2, "Mega 3"). An address is none: 100.64.0.12, host:1003.
BLOCK = re.compile(r"^(.*[^\W\d_])[\s_-]?(\d+)$")


def copy_of(opened, server, left):
    """vault.json: items by name, blocks, and the expiry list (names and dates only).

    A block is several items used together: the items with one name (six logins called mega.nz, in the order of
    their user), and the numbered ones (mega1, mega2, …, in their order). One item alone is no block."""
    by_name, host_jsonc = {}, {}
    for item_id, item in opened:
        if item["name"]:
            # Keep the editor source separate from the strict JSON used by
            # Nix and shell helpers, even when an offline build updates it.
            if item["name"].startswith(("host-", "matrix-host-")) and "settings" in item:
                if item_id:
                    host_jsonc[item_id] = item["settings"]
                item = host_copy(item)
            by_name.setdefault(item["name"], []).append(item)
    items, blocks = {}, {}
    for name, found in sorted(by_name.items()):
        if len(found) == 1:
            items[name] = found[0]
        else:
            items[name] = {"name": name, "_duplicates": len(found)}
            blocks.setdefault(name, []).extend(
                (0, i) for i in sorted(found, key=lambda i: (i.get("user") or i.get("mail") or "", i.get("updated", ""))))
            # One of them by its user too: "github.com/example-user".
            users = [i.get("user") or i.get("mail") for i in found]
            for item, user in zip(found, users):
                if user and users.count(user) == 1:
                    items[f"{name}/{user}"] = item
        match = BLOCK.match(name)
        if match and len(found) == 1:
            blocks.setdefault(match.group(1), []).append((int(match.group(2)), found[0]))
    expiries = [{"name": name, "expire": item["expire"], **({"generate": item["generate"]} if "generate" in item
                                                            else {})}
                for name, item in items.items() if isinstance(item.get("expire"), str)]
    return {
        "version": 3,   # 3: long values joined from their pieces (vault.nix refuses an older copy)
        "fetched": now_utc().replace(microsecond=0).isoformat().replace("+00:00", "Z"),
        "server": server,
        "items": items,
        "hostJSONC": host_jsonc,
        "blocks": {base: [i for _, i in sorted(members, key=lambda m: m[0])]
                   for base, members in sorted(blocks.items()) if len(members) > 1},
        "expiries": expiries,
        "left": left,
    }


# ---------------------------------------------------------------- pull

def fetch(server, entry, device, *, token=None):
    """One vault's items, opened: (opened [(id, item)], left, token, user key)."""
    if token is None:
        token, _ = api_login(server, entry, device)
    api, _ = endpoints(server)
    status, sync = request("GET", api + "/sync?excludeDomains=true", token=token, timeout=90)
    if status != 200 or not isinstance(sync, dict):
        raise Failure(f"{label(server)}: could not fetch the vault: {error_text(status, sync)}")
    user_key = SymKey(unb64(entry["userKey"]))
    opened, left = open_items(sync, user_key)
    return opened, left, token, user_key


def order(access):
    """The vaults to try: the listed ones first, in their order, then the others set up here."""
    known = {e["url"]: e for e in access.get("servers", [])}
    listed = listed_servers()
    ordered = [s for s in listed if s in known] + [s for s in known if s not in listed]
    return [(s, known[s]) for s in ordered]


def set_entry(access, entry):
    servers = [e for e in access.get("servers", []) if e.get("url") != entry["url"]]
    servers.append(entry)
    access["servers"] = servers


def discover(access, opened, device):
    """Sets up each listed vault with no access here yet, from its login item in the vault (4. above)."""
    known = {e["url"] for e in access.get("servers", [])}
    added = False
    interactive = sys.stdin.isatty()
    for server in listed_servers():
        if server in known:
            continue
        item = login_item(server, [item for _, item in opened])
        if item is None:
            say(f"nx-vault: {label(server)} is not set up here, and the vault has no login item for it "
                f"(an item with its address, user and password): nx-vault setup {server}")
            continue
        email = item.get("user") or item.get("mail")
        client_id = item.get("id") if str(item.get("id", "")).startswith("user.") else None
        if is_bitwarden(server) and not client_id and not interactive:
            # Each password login there mails a new-device code: only when someone is here to type it.
            say(f"nx-vault: {label(server)} is set up at the next build in a terminal (it mails a code), or at once "
                f"with its API key in the item \"{item['name']}\" as the fields id and key.")
            continue
        try:
            entry = new_access(server, email, item["password"], device, interactive, client_id, item.get("key")
                               if client_id else None)
        except Unreachable as error:
            say(f"nx-vault: {label(server)} is not set up yet: {error}; next time.")
            continue
        except Exception as error:   # the copy is written: setting up another vault never stops the build
            say(f"nx-vault: could not set up {label(server)} from the item \"{item['name']}\": {error}")
            continue
        set_entry(access, entry)
        known.add(server)
        added = True
        say(f"nx-vault: {label(server)} is set up too (from the item \"{item['name']}\").")
    if added:
        write_private(ACCESS_FILE, access)


def login_item(server, items):
    """The item that logs in to that vault: one of its addresses is the vault's, and it has a password."""
    for item in items:
        if item.get("_duplicates") or not item.get("password") or not (item.get("user") or item.get("mail")):
            continue
        for url in item.get("urls") or []:
            try:
                if server_url(url) == server:
                    return item
            except ValueError:
                pass   # an address that is no URL (an app's id, a bad port)
    return None


def pull(interactive_setup=True, build_host=None):
    access = read_json(ACCESS_FILE, {})
    if not access.get("servers"):
        if not (interactive_setup and (sys.stdin.isatty() or "NX_VAULT_PASSWORD" in os.environ)):
            raise Failure(f"This machine has no access to the vault yet ({ACCESS_FILE}). Run nx-vault setup once: "
                          f"it asks for the vault's address, email and master password.")
        say("nx-vault: this machine has no access to the vault yet; setting it up (once).")
        return setup(None)
    device = Device(access)
    if device.new:
        write_private(ACCESS_FILE, access)
    failures = []
    for server, entry in order(access):
        try:
            opened, left, token, user_key = fetch(server, entry, device)
        except Failure as error:
            failures.append(f"{label(server)}: {error}")
            continue
        if build_host and sync_host_config(build_host, server, entry, device, opened, left, token, user_key):
            # The verified copy contains the new revision. Do not overwrite
            # it with the original pull, or retry a failed write on a backup.
            discover(access, opened, device)
            return 0
        copy = copy_of(opened, server, left)
        write_private(COPY_FILE, copy)
        note = ""
        if failures:
            note = " (" + "; ".join(failures) + ")"
        say(f"nx-vault: {len(copy['items'])} items from {label(server)}{note}")
        discover(access, opened, device)
        return 0
    old = read_json(COPY_FILE, None)
    for line in failures:
        say(f"nx-vault: {line}")
    if old and old.get("items") is not None:
        if build_host:
            reconcile_copy(build_host, old)
        say(f"nx-vault: no vault could be read; the build uses the copy fetched at {old.get('fetched')} "
            f"from {label(old.get('server') or '?')}.")
        return 0
    raise Failure("No vault could be read, and there is no copy since the last reboot to build with.")


# ---------------------------------------------------------------- setup

def choose_server(given):
    if given:
        return server_url(given)
    if "NX_VAULT_SERVER" in os.environ:
        return server_url(os.environ["NX_VAULT_SERVER"])
    choices = listed_servers()
    for extra in (BITWARDEN_US, BITWARDEN_EU):
        if extra not in choices:
            choices.append(extra)
    say("Which vault? (a new machine is not on the tailnet yet: bitwarden.com, which keeps a copy, answers anyway)")
    for number, server in enumerate(choices, 1):
        say(f"  {number}) {server}")
    say(f"  or type another address")
    answer = ask("Number or address", default="1")
    if answer.isdigit() and 1 <= int(answer) <= len(choices):
        return choices[int(answer) - 1]
    return server_url(answer)


def setup(given, api_key=False):
    server = choose_server(given)
    email = ask(f"The account's email on {label(server)}", "NX_VAULT_EMAIL").lower()
    if "@" not in email:
        raise Failure(f"\"{email}\" is not an email address.")
    password = ask("Its master password (kept nowhere)", "NX_VAULT_PASSWORD", secret=True)
    if not password:
        raise Failure("No master password.")
    client_id = client_secret = None
    if api_key:
        say("The API key: web vault, Settings > Security > Keys > View API key.")
        client_id = ask("Its client_id (user.…)", "NX_VAULT_CLIENT_ID")
        client_secret = ask("Its client_secret", "NX_VAULT_CLIENT_SECRET", secret=True)
    access = read_json(ACCESS_FILE, {})
    device = Device(access)
    entry = new_access(server, email, password, device, True, client_id, client_secret)
    # Proven before it is kept: the API key logs in and the account key opens the items.
    opened, left, _, _ = fetch(server, entry, device)
    set_entry(access, entry)
    write_private(ACCESS_FILE, access)
    say(f"nx-vault: {label(server)} is set up; {ACCESS_FILE} has its API key and account key, readable by you only.")
    copy = copy_of(opened, server, left)
    write_private(COPY_FILE, copy)
    say(f"nx-vault: {len(copy['items'])} items from {label(server)}")
    discover(access, opened, device)
    return 0


# ---------------------------------------------------------------- status, list

def status():
    access = read_json(ACCESS_FILE, {})
    have = {e["url"]: e for e in access.get("servers", [])}
    print(f"access:  {ACCESS_FILE}" + ("" if have else "  (none yet: nx-vault setup)"))
    for server in listed_servers() + [s for s in have if s not in listed_servers()]:
        entry = have.get(server)
        state = f"set up {entry.get('added', ''')} for {entry.get('email', '?')}" if entry else "not set up here"
        print(f"  {server}   {state}")
    copy = read_json(COPY_FILE, None)
    if copy:
        print(f"copy:    {COPY_FILE}  {len(copy.get('items', {}))} items, fetched {copy.get('fetched')} from "
              f"{label(copy.get('server') or '?')}")
    else:
        print(f"copy:    {COPY_FILE}  (none since the last reboot: nx-vault pull)")
    return 0


def list_items():
    copy = read_json(COPY_FILE, None)
    if not copy:
        raise Failure("No copy of the vault since the last reboot: nx-vault pull")
    names = copy.get("items", {})
    width = min(max((len(n) for n in names), default=4), 32)
    for name, item in names.items():
        if item.get("_duplicates"):
            print(f"{name:<{width}}  {item['_duplicates']} items have this name: rename all but one")
            continue
        fields = [k for k in item if k not in ("name", "kind", "folder", "updated", "expire", "generate", "_id")]
        line = f"{name:<{width}}  {item.get('kind', '''):<8} {' '.join(fields)}"
        if "expire" in item:
            line += f"   expire {item['expire']}"
        if "generate" in item:
            line += f"   generate {generator_label(item['generate'])}"
        print(line)
    for base, members in copy.get("blocks", {}).items():
        print(f"block {base}: {len(members)} items" + "".join(
            f", {m.get('user') or m.get('mail') or m['name']}" if m["name"] == base else f", {m['name']}"
            for m in members))
    return 0


# ---------------------------------------------------------------- renew

def make_value(spec):
    """A new value as the generate field says: {field: value} (key, and pub for a key pair)."""
    spec = spec.strip()
    low = spec.lower()
    kind, _, size = low.partition(":")
    size = int(size) if size.isdigit() else None
    if kind in ("sha1", "sha256", "sha512"):
        kind, size = "hex", {"sha1": 40, "sha256": 64, "sha512": 128}[kind]
    if kind == "hex":
        return {"key": secrets.token_hex(((size or 64) + 1) // 2)[: size or 64]}
    if kind in ("base64", "base64url"):
        size = size or 44
        raw = secrets.token_bytes(size)
        text = base64.urlsafe_b64encode(raw) if kind == "base64url" else base64.b64encode(raw)
        return {"key": text.decode().rstrip("=")[:size]}
    if kind in ("alnum", "password"):
        alphabet = string.ascii_letters + string.digits + ("!@#$%^&*-_=+" if kind == "password" else "")
        return {"key": "".join(secrets.choice(alphabet) for _ in range(size or 32))}
    if kind == "uuid":
        return {"key": str(uuid.uuid4())}
    if kind == "wireguard":
        private = x25519.X25519PrivateKey.generate()
        raw = serialization.Encoding.Raw
        return {"key": b64(private.private_bytes(raw, serialization.PrivateFormat.Raw, serialization.NoEncryption())),
                "pub": b64(private.public_key().public_bytes(raw, serialization.PublicFormat.Raw))}
    if kind in ("ed25519", "rsa"):
        private = ed25519.Ed25519PrivateKey.generate() if kind == "ed25519" else \
            rsa.generate_private_key(public_exponent=65537, key_size=size or 4096)
        pem = private.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.OpenSSH,
                                    serialization.NoEncryption()).decode()
        public = private.public_key().public_bytes(serialization.Encoding.OpenSSH,
                                                   serialization.PublicFormat.OpenSSH).decode()
        return {"key": pem, "pub": public, "fingerprint": ssh_fingerprint(public)}
    raise Failure(f"generate \"{spec}\" is neither a link nor a kind nx-vault can make "
                  f"(hex:<n>, base64:<n>, base64url:<n>, alnum:<n>, password:<n>, uuid, sha256, ed25519, "
                  f"rsa:<bits>, wireguard).")


def due(item, days=30):
    expire = item.get("expire")
    if not isinstance(expire, str) or expire in ("never", "unknown"):
        return False
    try:
        return datetime.date.fromisoformat(expire) - datetime.date.today() <= datetime.timedelta(days=days)
    except ValueError:
        return True   # an unreadable date is as good as expired: it checks nothing


def field_for(cipher, key, common):
    """The custom field of an item whose name counts as common (key, pub, expire), or None."""
    for field in cipher.get("fields") or []:
        try:
            name = decrypt(field["name"], key).decode() if field.get("name") else ""
        except Failure:
            continue
        if COMMON.get(simple(name)) == common or simple(name) == common:
            return field
    return None


def check_revision(cipher, key, item_id, item):
    if (not item.get("updated") or cipher.get("id") != item_id or cipher.get("deletedDate")
            or cipher.get("organizationId") or cipher.get("archivedDate")
            or cipher.get("revisionDate") != item["updated"]
            or decrypt(cipher["name"], key).decode() != item["name"]):
        raise Failure(f"{item['name']} changed since the preview. Read the item again before retrying.")


def trash_item(server, token, user_key, item_id, item):
    """Use Bitwarden's recoverable trash after checking the item again."""
    api, _ = endpoints(server)
    status, cipher = request("GET", f"{api}/ciphers/{item_id}", token=token)
    if status != 200 or not isinstance(cipher, dict):
        raise Failure(f"Could not read {item['name']} again.")
    check_revision(cipher, item_key(cipher, user_key), item_id, item)
    status, reply = request("PUT", f"{api}/ciphers/{item_id}/delete", token=token)
    if status not in (200, 204):
        raise Failure(f"{label(server)} did not move {item['name']} to the trash: {error_text(status, reply)}")


def edit_item(server, entry, token, user_key, item_id, name, change, *, expected=None):
    """Reads the item again, lets change(cipher, key, set_field) change it, and writes it back whole: everything
    else in it stays, and the vault refuses it when the item changed elsewhere since it was read.
    set_field(field name, value, hidden) sets the field that name counts as (an "API Key" field for "key"), or
    adds one called so."""
    api, _ = endpoints(server)
    status, cipher = request("GET", f"{api}/ciphers/{item_id}", token=token)
    if status != 200 or not isinstance(cipher, dict):
        raise Failure(f"could not read {name} again: {error_text(status, cipher)}")
    key = item_key(cipher, user_key)
    if expected is not None:
        check_revision(cipher, key, item_id, expected)
    fields = cipher.get("fields") or []

    def set_field(field_name, value, hidden):
        cipher["fields"] = fields
        # The field that name counts as (an "API Key" field for "key"), with the pieces of a long one, is replaced
        # at its place; none: a new one called field_name, at the end.
        wanted = COMMON.get(simple(field_name)) or simple(field_name)
        titles = []
        for field in fields:
            try:
                titles.append(decrypt(field["name"], key).decode() if field.get("name") else "")
            except Failure:
                titles.append(None)
        bases = [(CHUNKED.match(t).group(1) if t and CHUNKED.match(t) else t) for t in titles]
        found = [i for i, b in enumerate(bases) if b is not None and (COMMON.get(simple(b)) == wanted or simple(b) == wanted)]
        title, at = (bases[found[0]], found[0]) if found else (field_name, len(fields))
        fields[:] = [f for f, b in zip(fields, bases) if b != title]
        at = min(at, len(fields))
        fields[at:at] = field_entries(title, value, hidden, key)

    change(cipher, key, set_field)
    cipher["lastKnownRevisionDate"] = cipher.get("revisionDate")
    cipher["encryptedFor"] = entry.get("userId")
    sent = {k: v for k, v in cipher.items() if k not in ("object", "edit", "viewPassword", "permissions",
                                                            "collectionIds", "attachments", "creationDate",
                                                            "deletedDate", "archivedDate", "revisionDate",
                                                            "organizationUseTotp", "data")}
    status, reply = request("PUT", f"{api}/ciphers/{item_id}", json_body=sent, token=token)
    if status != 200:
        raise Failure(f"{label(server)} did not take the changed {name}: {error_text(status, reply)}")


def renew_one(server, entry, device, token, user_key, item_id, item, values, expire):
    """Writes the new values into the item: an SSH key item's own key pair, else its key field, or a login's
    password (with the old one in its history, as the apps keep it) when it has no key field."""

    def change(cipher, key, set_field):
        if cipher.get("type") == 5 and "pub" in values:
            ssh = cipher.get("sshKey") or {}
            cipher["sshKey"] = ssh
            ssh["privateKey"] = encrypt(values["key"], key)
            ssh["publicKey"] = encrypt(values["pub"], key)
            ssh["keyFingerprint"] = encrypt(values.get("fingerprint", ""), key)
        else:
            login = cipher.get("login") or {}
            if "key" in values:
                if "key" not in item and cipher.get("type") == 1:
                    if login.get("password"):
                        history = cipher.get("passwordHistory") or []
                        history.insert(0, {"password": login["password"], "lastUsedDate": now_utc().isoformat()})
                        cipher["passwordHistory"] = history[:5]
                    login["password"] = encrypt(values["key"], key)
                    login["passwordRevisionDate"] = now_utc().isoformat()
                    cipher["login"] = login
                else:
                    set_field("key", values["key"], True)
            if "pub" in values:
                set_field("pub", values["pub"], False)
        set_field("expiry", expire, False)   # the item's expiry field, whatever its title; a new one is "expiry"

    edit_item(server, entry, token, user_key, item_id, item["name"], change, expected=item)


def put_fields(server, entry, token, user_key, item_id, name, fields, username=None):
    """Sets fields of an item, [(field name, value, hidden)], and its login's username when it has none."""

    def change(cipher, key, set_field):
        for field_name, value, hidden in fields:
            set_field(field_name, value, hidden)
        if username and cipher.get("type") == 1:
            login = cipher.get("login") or {}
            if not login.get("username"):
                login["username"] = encrypt(username, key)
                cipher["login"] = login

    edit_item(server, entry, token, user_key, item_id, name, change)


def folder_id(server, entry, token, user_key, name):
    """The id of the folder with that name, made when there is none."""
    api, _ = endpoints(server)
    status, folders = request("GET", api + "/folders", token=token)
    if status != 200 or not isinstance(folders, dict):
        raise Failure(f"{label(server)}: could not read the folders: {error_text(status, folders)}")
    for folder in folders.get("data") or []:
        try:
            if decrypt(folder["name"], user_key).decode() == name:
                return folder["id"]
        except (Failure, KeyError, ValueError):
            pass
    status, made = request("POST", api + "/folders", json_body={"name": encrypt(name, user_key)}, token=token)
    if status != 200 or not isinstance(made, dict):
        raise Failure(f"{label(server)}: could not make the folder {name}: {error_text(status, made)}")
    return made["id"]


def passkey_cipher(passkey, key):
    """A passkey as a login keeps it: every value locked with key, but its creation date."""
    locked = {name: encrypt(str(passkey[name]), key) if passkey.get(name) not in (None, "") else None
              for name in PASSKEY_FIELDS}
    locked["creationDate"] = passkey.get("creationDate") or now_utc().strftime("%Y-%m-%dT%H:%M:%S.000Z")
    return locked


def create_item(server, entry, token, user_key, item, folder=None):
    """A new item, as the apps make one. item: name, kind (login, note, ssh), and what it holds: user, password,
    totp, urls, passkeys (a login's), key, pub, fingerprint (an SSH key item's own key pair), notes, and fields
    [(name, value, hidden)]. Its id."""
    api, _ = endpoints(server)

    def enc(value):
        return encrypt(value, user_key) if value not in (None, "") else None

    kind = item.get("kind", "note")
    cipher = {"type": {"login": 1, "note": 2, "ssh": 5}[kind], "name": enc(item["name"]), "notes": enc(item.get("notes")),
              "folderId": folder, "favorite": False, "reprompt": 0, "encryptedFor": entry.get("userId"),
              "fields": [entry for name, value, hidden in item.get("fields", []) if value not in (None, "")
                         for entry in field_entries(name, value, hidden, user_key)]}
    if kind == "login":
        cipher["login"] = {"username": enc(item.get("user")), "password": enc(item.get("password")),
                           "totp": enc(item.get("totp")),
                           "uris": [{"uri": enc(u), "match": None} for u in item.get("urls", [])] or None,
                           "fido2Credentials": [passkey_cipher(p, user_key) for p in item.get("passkeys", [])] or None}
    elif kind == "ssh":
        cipher["sshKey"] = {"privateKey": enc(item["key"]), "publicKey": enc(item["pub"]),
                            "keyFingerprint": enc(item.get("fingerprint") or ssh_fingerprint(item["pub"]))}
    else:
        cipher["secureNote"] = {"type": 0}
    status, made = request("POST", api + "/ciphers", json_body=cipher, token=token)
    if status != 200 or not isinstance(made, dict):
        raise Failure(f"{label(server)} did not take the new item {item['name']}: {error_text(status, made)}")
    return made["id"]


def ssh_fingerprint(public):
    """"SHA256:…" of an OpenSSH public key line, as ssh-keygen -l prints it."""
    return "SHA256:" + b64(hashlib.sha256(unb64(public.split()[1])).digest()).rstrip("=")


def primary(what, *, refresh_copy=False):
    """The vault that is written into: the first of the list (Vaultwarden), never the bitwarden.com copy, which is
    overwritten from it. (server, entry, device, opened, token, user key)."""
    access = read_json(ACCESS_FILE, {})
    listed = order(access)
    if not listed:
        raise Failure("This machine has no access to the vault yet: nx-vault setup")
    server, entry = listed[0]
    configured = listed_servers()
    strict = what in ("organize", "import-settings", "config", "key", "item", "create-key", "renew")
    if strict and (not configured or server != configured[0] or is_bitwarden(server)):
        raise Failure(f"{what} needs access to the configured primary Vaultwarden. No backup will be used.")
    if is_bitwarden(server) and any(not is_bitwarden(s) for s in configured):
        raise Failure(f"{what} writes into {label(configured[0])}, which is not set up here; bitwarden.com only "
                      f"keeps a copy of it, overwritten from it.")
    device = Device(access)
    try:
        opened, left, token, user_key = fetch(server, entry, device)
        if strict and left["unreadable"]:
            raise Failure("Some items could not be read. Resolve them before checking for name conflicts.")
    except Unreachable as error:
        raise Failure(f"{what} writes into {label(server)}, which does not answer ({error}); bitwarden.com only "
                      f"keeps a copy of it.") from None
    if refresh_copy:
        write_private(COPY_FILE, copy_of(opened, server, left))
    return server, entry, device, opened, token, user_key


def in_matrix_folder(item):
    return item.get("folder", "").split("/")[0] == "Matrix"


class Names:
    """The name an item has now, for any older spelling (matrix/helpers/vault.nix does the same for the builds)."""

    def __init__(self, given):
        self.given = given

    def get(self, name, default=None):
        name = self.given.get(name, name)
        name = MATRIX_NAMES.get(name, name)
        part = re.fullmatch(r"matrix-(host|server|mail)-(.+)", name)
        if not part:
            return name
        return ("host-" if part[1] == "host" else f"login-{part[1]}-") + part[2]


def accounts_note(opened):
    """The note config-accounts (its id and item) and its settings; nothing when there is not exactly one."""
    found = [(i, item) for i, item in opened if MATRIX_NAMES.get(item["name"], item["name"]) == "config-accounts"]
    if len(found) != 1 or found[0][1].get("kind") != "note" or not in_matrix_folder(found[0][1]):
        return None, {}
    try:
        settings = json.loads(found[0][1]["settings"])
        if not isinstance(settings, dict) or not isinstance(settings.get("legacyNames", {}), dict):
            raise ValueError
    except (ValueError, KeyError, TypeError):
        raise Failure("Check the settings field in config-accounts.") from None
    return found[0], settings


def matrix_names(opened):
    """The user-specific mail and server aliases live with their login selectors."""
    _, settings = accounts_note(opened)
    return Names({old: new for old, new in settings.get("legacyNames", {}).items()
                  if re.fullmatch(r"(mail|server)-[A-Za-z0-9_-]+", old) and isinstance(new, str)
                  and re.fullmatch(r"(matrix|login)-(mail|server)-[a-z0-9_-]+", new)
                  and old not in MATRIX_NAMES and new not in MATRIX_NAMES})


def named_items(opened, name, *, include_website_keys=False):
    """Resolve a Matrix name against the live vault. Only a genuinely new item gets a new name."""
    names = matrix_names(opened)
    target = names.get(name, name)
    found = [(i, it) for i, it in opened if names.get(it["name"], it["name"]) == target]
    if len(found) > 1:
        raise Failure(f"Multiple items match {target}. Resolve duplicate or conflicting names in the vault first.")
    if found and found[0][1]["name"] != name and not in_matrix_folder(found[0][1]):
        raise Failure(f"Cannot use an alias for {target} outside the Matrix folder. Check the original item.")
    if include_website_keys and target in OWN_KEYS:
        found.extend(pair for key, pair in website_keys(opened) if key == target)
        if len(found) > 1:
            raise Failure(f"Multiple items provide {target}. Resolve duplicates in Vaultwarden first.")
    return (found[0][1]["name"] if found else target), found


# What an item's name starts with says what it is. A secret made for a server, a service or an app is its key field.
PREFIXES = re.compile(r"(host|login|ssh|server|service|key|config)-.+")
KEYED = re.compile(r"(key|server|service)-.+")
# Several accounts can share one of these names on purpose: never split or merged.
ACCOUNT_LISTS = {"login-server-vaultwarden-users", "login-server-simplelogin-users"}
# Notes from outside the Matrix folder that belong in it.
LOOSE_NOTES = {"Github repo token", "rsshub access key"}
# Keys that were a field of a website's login, and get an item of their own.
OWN_KEYS = {"key-github": "github.com", "key-gitlab": "gitlab.com", "key-openrouter": "openrouter.ai",
            "key-artificialanalysis": "artificialanalysis.ai", "key-deezer": "deezer.android.app"}


def organize_plan(opened):
    """What organize would do, as (edits, new items, removals). Checks the entire vault for conflicts.
    An edit or a removal: {id, item, want (the item after it), sets [(field, value, hidden)], drops, and for a
    removal trash}. A removal only takes away what an edit or a new item has a verified copy of."""
    names, conflicts = matrix_names(opened), set()
    edits, new_items, removals = [], [], []
    groups = {}
    for item_id, item in opened:
        groups.setdefault(names.get(item["name"]), []).append((item_id, item))

    def usable(item_id, item):
        if item["kind"] not in ("login", "note", "ssh") or item.get("_archived"):
            return False
        if not item_id or not item.get("updated"):
            raise Failure(f"Missing id or revision for {item['name']}. No items changed.")
        return True

    note, settings = accounts_note(opened)
    for new, found in sorted(groups.items()):
        renamed = any(item["name"] != new for _, item in found)
        if not any(in_matrix_folder(item) or item["name"] in LOOSE_NOTES for _, item in found):
            if renamed:
                say(f"  Skipped {found[0][1]['name']} (outside the Matrix folder).")
            continue
        if len(found) > 1:
            if new in ACCOUNT_LISTS and len({item["name"] for _, item in found}) == 1:
                say(f"  Kept {found[0][1]['name']} ({len(found)} accounts share this name).")
            elif renamed or PREFIXES.fullmatch(new):
                conflicts.add(new)
            continue
        item_id, item = found[0]
        if not usable(item_id, item):
            if renamed:
                say(f"  Skipped {item['name']} (archived or unsupported item type).")
            continue
        want, sets, drops = {**item, "name": new}, [], set()

        def put(field, value, hidden=True, title=None):
            want[field] = value
            sets.append((title or field, value, hidden))

        if KEYED.fullmatch(new) and "key" not in item:
            if item["kind"] == "login" and item.get("password"):
                put("key", want.pop("password"))
                drops.add("password")
            elif item["name"] in LOOSE_NOTES and re.fullmatch(r"\S+", item.get("notes", "").strip()):
                put("key", want.pop("notes").strip())
                drops.add("notes")
            else:
                say(f"  {new} has no key to move: check it by hand.")
        if KEYED.fullmatch(new) and "expire" not in item:
            put("expire", "unknown", False, "expiry")
        if not in_matrix_folder(item):
            want["folder"] = "Matrix"

        machine = re.fullmatch(r"host-(.+)", new)
        if machine:
            logins = [(i, it) for i, it in opened if in_matrix_folder(it)
                      and it["name"] in (f"login-{machine[1]}", f"matrix-login-{machine[1]}")]
            if len(logins) > 1:
                conflicts.add(new)
            elif logins and usable(*logins[0]):
                login_id, login = logins[0]
                for field in ("user", "password", "hashedPassword"):
                    if field in login and field not in item:
                        put(field, login[field], field != "user")
                    elif field in login and item[field] != login[field]:
                        conflicts.add(f"{new} ({field})")
                removals.append({"id": login_id, "item": login, "want": None, "sets": [], "drops": set(),
                                 "trash": True, "says": f"{login['name']} -> trash, once {new} has its login"})

        if note and item_id == note[0]:
            matrix_items = {it["name"] for _, it in opened if in_matrix_folder(it)}

            def current(value):
                if isinstance(value, dict):
                    return {k: current(v) for k, v in value.items()}
                if isinstance(value, list):
                    return [current(v) for v in value]
                return names.get(value) if value in matrix_items else value

            changed = {**settings, **{k: current(settings[k]) for k in (
                "mailboxes", "inactiveMailboxes", "cloudItems", "gitItem", "gitMailItem", "playItem",
                "primaryItem", "secondaryItem", "legacyNames") if k in settings}}
            if changed != settings:
                put("settings", json.dumps(changed, ensure_ascii=False, separators=(",", ":")))

        if want != item:
            says = f"{item['name']} -> {new}" if item["name"] != new else new
            detail = [f"{'password' if 'password' in drops else 'notes'} moves to key"] if drops else []
            detail += [f"sets {', '.join(t for t, _, _ in sets)}"] if sets and not drops else []
            edits.append({"id": item_id, "item": item, "want": want, "sets": sets, "drops": drops, "trash": False,
                          "says": says + (f"  ({', '.join(detail)})" if detail else "")})

    for name, site in OWN_KEYS.items():
        if name == "key-github":
            site = settings.get("gitItem") or site
        logins = [(i, it) for i, it in opened if site in (it["name"], f"{it['name']}/{it.get('user') or it.get('mail')}")
                  and it["kind"] == "login" and it.get("key")]
        if not logins:
            continue
        if len(logins) > 1:
            conflicts.add(f"{name} (several logins called {site} have a key)")
            continue
        login_id, login = logins[0]
        if not usable(login_id, login):
            continue
        have = groups.get(name, [])
        if len(have) > 1 or (have and have[0][1].get("key") != login["key"]):
            conflicts.add(name)
            continue
        kept = {field: login[field] for field in ("key", "host", "expire", "generate") if field in login}
        kept.setdefault("expire", "unknown")
        if not have:
            new_items.append({"name": name, "fields": kept, "from": login_id, "updated": login["updated"],
                              "says": f"{name}  (new item, the key of {site})"})
        want = {k: v for k, v in login.items() if k not in ("key", "generate")}
        want["expire"] = "never"
        removals.append({"id": login_id, "item": login, "want": want, "sets": [("expiry", "never", False)],
                         "drops": {"key", "generate"}, "trash": False,
                         "says": f"{site}  (its key is taken out, once {name} has it)"})
    if conflicts:
        raise Failure("Resolve duplicate sources or occupied destinations first. No items changed. "
                      + ", ".join(sorted(conflicts)))
    return edits, new_items, removals


def organize(apply=None, plan_id=False):
    """Preview by default. An approval is valid only for these exact ids, names and revisions on this account."""
    server, entry, device, opened, token, user_key = primary("organize")
    say(f"Matrix folder on {label(server)}")
    edits, new_items, removals = organize_plan(opened)
    steps = new_items + edits + removals
    if not steps:
        say("No eligible items to rename.")
        return 0
    preview = json.dumps([server, entry["userId"], [
        [step.get("id") or step["from"], step["says"], step.get("updated") or step["item"]["updated"]]
        for step in steps]]).encode()
    code = hashlib.sha256(preview).hexdigest()[:16]
    if apply is None:
        for step in steps:
            say(f"  {step['says']}")
        say(f"{len(steps)} proposed change(s): {len(edits)} edited, {len(new_items)} new, "
            f"{len(removals)} cleaned up after. Nothing changed.")
        if plan_id:
            print(code)
        else:
            say(f"To apply this preview, run matrix vault organize --apply {code}")
        return 0
    if apply != code:
        raise Failure("The preview has changed or the code is incorrect. Preview again. No items changed.")

    folder = None

    def refresh():
        latest, left, _, _ = fetch(server, entry, device)
        if left["unreadable"]:
            raise Failure("Some items could not be read after the update.")
        write_private(COPY_FILE, copy_of(latest, server, left))
        return dict(latest)

    def write(step):
        def change(cipher, key, set_field):
            want, drops = step["want"], step["drops"]
            if want["name"] != step["item"]["name"]:
                cipher["name"] = encrypt(want["name"], key)
            if want.get("folder") != step["item"].get("folder"):
                cipher["folderId"] = folder
            for field, value, hidden in step["sets"]:
                set_field(field, value, hidden)
            if "password" in drops:
                cipher["login"]["password"] = None
            if "notes" in drops:
                cipher["notes"] = None
            for common in drops - {"password", "notes"}:
                while (field := field_for(cipher, key, common)) is not None:
                    cipher["fields"].remove(field)

        edit_item(server, entry, token, user_key, step["id"], step["item"]["name"], change, expected=step["item"])

    def check(latest, step):
        found = latest.get(step["id"])
        if step["trash"]:
            if found is not None:
                raise Failure(f"{step['item']['name']} is not in the trash. Check Vaultwarden.")
        elif found != {**step["want"], "updated": (found or {}).get("updated")}:
            raise Failure(f"The contents of {step['want']['name']} changed during the rename. Check Vaultwarden.")

    saved = 0
    made = {}
    try:
        if new_items or any(s["want"].get("folder") != s["item"].get("folder") for s in edits):
            folder = folder_id(server, entry, token, user_key, "Matrix")
        for step in new_items:
            fields = step["fields"]
            made[step["name"]] = create_item(server, entry, token, user_key, {
                "name": step["name"], "kind": "note",
                "fields": [({"expire": "expiry"}.get(f, f), fields[f], f == "key") for f in
                           ("key", "host", "expire", "generate") if f in fields]}, folder)
            saved += 1
        for step in edits:
            write(step)
            saved += 1
        # Nothing is taken away before its new place is read back from the server.
        latest = refresh()
        for step in edits:
            check(latest, step)
            say(f"  Verified {step['want']['name']}")
        for step in new_items:
            found = latest.get(made[step["name"]]) or {}
            if found.get("name") != step["name"] or any(found.get(k) != v for k, v in step["fields"].items()):
                raise Failure(f"Could not verify the new item {step['name']}. Check Vaultwarden.")
            say(f"  Verified {step['name']}")
        for step in removals:
            if step["trash"]:
                trash_item(server, token, user_key, step["id"], step["item"])
            else:
                write(step)
            saved += 1
        if removals:
            latest = refresh()
            for step in removals:
                check(latest, step)
                say(f"  Verified {step['says']}")
    except (Failure, OSError, KeyboardInterrupt):
        say(f"Stopped after {saved} confirmed write(s). Preview again before retrying.")
        try:
            refresh()
        except (Failure, OSError):
            say("Could not refresh the local copy. Run matrix vault pull when Vaultwarden is available.")
        raise
    say(f"Verified {saved} change(s) and refreshed the local copy.")
    return 0


def set_value(name, field, text=False, expire="unknown"):
    """One field of an item, its value from stdin (typed unseen at a terminal), as scripts store what they make
    (qute-duck's token). An item not there yet is made, a note in the folder Matrix."""
    if sys.stdin.isatty():
        value = getpass.getpass(f"{name} {field}: ")
    else:
        value = sys.stdin.read().rstrip("\n")
    if not value:
        raise Failure("No value given; nothing changed.")
    server, entry, _, opened, token, user_key = primary("set")
    name, found = named_items(opened, name)
    if found:
        put_fields(server, entry, token, user_key, found[0][0], name, [(field, value, not text)])
        say(f"nx-vault: {field} of {name} written into {label(server)}.")
    else:
        folder = folder_id(server, entry, token, user_key, "Matrix")
        create_item(server, entry, token, user_key, {"name": name, "kind": "note",
                                                       "fields": [(field, value, not text), ("expiry", expire, False)]},
                    folder)
        say(f"nx-vault: {name} made in {label(server)} (folder Matrix), with {field}.")
    return pull(interactive_setup=False)


def save_login(text):
    """Makes or changes a login (7. above), from a JSON request:
         {"id": the _id of a login to change (none: a new one), "name" (a new one's), "user", "password",
          "urls": [addresses], "totp", "notes", "passkey": {credentialId, keyValue, rpId, … as PASSKEY_FIELDS}}
    What a change leaves out stays as it is. A new password keeps the old one in the item's history, as the apps
    do; an address the login has already is not added again; a passkey replaces the login's passkeys, as the apps
    keep one per login. Prints {"id": …} of the login, then fetches the copy again."""
    try:
        wanted = json.loads(text)
    except ValueError as error:
        raise Failure(f"login: the request on stdin is not JSON ({error})") from None
    if not isinstance(wanted, dict):
        raise Failure("login: the request on stdin is not a JSON object")
    for field in ("id", "name", "user", "password", "totp", "notes"):
        if wanted.get(field) is not None and not isinstance(wanted[field], str):
            raise Failure(f"login: {field} is not text")
    urls = wanted.get("urls") or []
    if not isinstance(urls, list) or not all(isinstance(u, str) and u for u in urls):
        raise Failure("login: urls is not a list of addresses")
    passkey = wanted.get("passkey")
    if passkey is not None and (not isinstance(passkey, dict)
                                or not all(passkey.get(k) for k in ("credentialId", "keyValue", "rpId"))):
        raise Failure("login: a passkey needs at least credentialId, keyValue and rpId")

    server, entry, _, opened, token, user_key = primary("login")
    item_id = wanted.get("id")
    if not item_id:
        if not wanted.get("name"):
            raise Failure("login: a new login needs a name")
        item_id = create_item(server, entry, token, user_key, {
            "name": wanted["name"], "kind": "login", "user": wanted.get("user"), "password": wanted.get("password"),
            "totp": wanted.get("totp"), "urls": urls, "notes": wanted.get("notes"),
            "passkeys": [passkey] if passkey else []})
        say(f"nx-vault: {wanted['name']} made in {label(server)}.")
    else:
        found = [item for i, item in opened if i == item_id]
        if not found:
            raise Failure(f"login: the vault has no item {item_id}")
        if found[0].get("kind") != "login":
            raise Failure(f"login: {found[0]['name']} is not a login")
        name = found[0]["name"]

        def change(cipher, key, set_field):
            login = cipher.get("login") or {}
            cipher["login"] = login
            if wanted.get("user") is not None:
                login["username"] = encrypt(wanted["user"], key) if wanted["user"] else None
            if wanted.get("password") is not None:
                old = decrypt(login["password"], key).decode() if login.get("password") else None
                if old != wanted["password"]:
                    if login.get("password"):
                        history = cipher.get("passwordHistory") or []
                        history.insert(0, {"password": login["password"], "lastUsedDate": now_utc().isoformat()})
                        cipher["passwordHistory"] = history[:5]
                    login["password"] = encrypt(wanted["password"], key) if wanted["password"] else None
                    login["passwordRevisionDate"] = now_utc().isoformat()
            if wanted.get("totp") is not None:
                login["totp"] = encrypt(wanted["totp"], key) if wanted["totp"] else None
            if wanted.get("notes") is not None:
                cipher["notes"] = encrypt(wanted["notes"], key) if wanted["notes"] else None
            if urls:
                uris = login.get("uris") or []
                have = set()
                for uri in uris:
                    try:
                        have.add(decrypt(uri["uri"], key).decode())
                    except (Failure, KeyError, TypeError, ValueError):
                        pass
                uris.extend({"uri": encrypt(url, key), "match": None} for url in dict.fromkeys(urls) if url not in have)
                login["uris"] = uris
            if passkey is not None:
                login["fido2Credentials"] = [passkey_cipher(passkey, key)]

        edit_item(server, entry, token, user_key, item_id, name, change)
        say(f"nx-vault: {name} changed in {label(server)}.")
    print(json.dumps({"id": item_id}), flush=True)
    return pull(interactive_setup=False)


def own_password():
    """The master password, from the vault's own login item in the copy: the item whose address is the first vault
    of the list (the one discover sets up the others from)."""
    copy = read_json(COPY_FILE, None)
    if not copy:
        raise Failure("No copy of the vault since the last reboot: nx-vault pull")
    access = read_json(ACCESS_FILE, {})
    for server, _ in order(access):
        item = login_item(server, list(copy.get("items", {}).values())
                          + [m for ms in copy.get("blocks", {}).values() for m in ms])
        if item:
            return item["password"], server
    raise Failure("The vault has no login item for itself (an item with its address, user and password).")


def check_password(password, only=None):
    """Whether password is the account's master password (8. above): the account key the server keeps, locked
    with the master key made from it, must open to the account key kept here. The vaults are asked in order (only
    that one, when given: the vault whose login item the password came from)."""
    if not password:
        raise Failure("No master password given.")
    access = read_json(ACCESS_FILE, {})
    listed = [(s, e) for s, e in order(access) if only is None or s == only]
    if not listed:
        raise Failure("This machine has no access to the vault yet: nx-vault setup")
    device = Device(access)
    failures = []
    for server, entry in listed:
        try:
            _, answer = api_login(server, entry, device)
            kdf, salt = prelogin(server, entry["email"])
        except (Failure, KeyError) as error:
            failures.append(f"{label(server)}: {error}")
            continue
        try:
            opened = open_user_key(protected_key(answer), master_key(password, salt, kdf))
        except (Failure, ValueError):
            raise Failure("The master password is wrong.") from None
        if not hmac.compare_digest(opened.raw, unb64(entry["userKey"])):
            raise Failure("The master password is wrong.")
        say("nx-vault: the master password is right.")
        return 0
    raise Failure("No vault answered to check the master password: " + "; ".join(failures))


def renew(names):
    server, entry, device, opened, token, user_key = primary("renew")
    aliases = matrix_names(opened)
    website_names = {item_id: name for name, (item_id, _) in website_keys(opened)}
    if not names:
        by_name = {}
        for item_id, item in opened:
            by_name.setdefault(website_names.get(item_id, item["name"]), []).append(item)
        names = [name for name, found in by_name.items() if len(found) == 1 and due(found[0])]
        if not names:
            say("nx-vault: nothing expires in the next 30 days.")
            return 0
    chosen = {}
    for name in names:
        _, found = named_items(opened, name, include_website_keys=True)
        if not found:
            raise Failure(f'The vault has no item called "{name}".')
        item_id, item = found[0]
        chosen[item_id] = item
    changed = 0
    for item_id, item in chosen.items():
        target = website_names.get(item_id, aliases.get(item["name"]))
        spec = generation_rule(target, item)
        say(f"\n{item['name']}: expire {item.get('expire', 'not set')}, generate {generator_label(spec)}")
        if not item.get("generate") and not target.startswith("key-"):
            say("  It has no generate field (a link to renew it at, or a kind like hex:64): renew it by hand.")
            continue
        kind, value = generator(spec)
        if kind == "maker":
            # A key a command makes and stores itself (a sign-in, a pairing): that command renews it.
            say(f"  Made by its own command; renew it with: {spec}")
            continue
        if not ask_yes(f"Renew {item['name']}?"):
            continue
        if kind == "website" and shutil.which("xdg-open") and (
                os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY")):
            subprocess.Popen(["xdg-open", value], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        values = new_values(target, kind, value)
        expire = expire_value(ask("  When it expires (YYYY-MM-DD, never)", "NX_VAULT_NEW_EXPIRE",
                                  default="never" if kind == "automatic" else "unknown"))
        renew_one(server, entry, device, token, user_key, item_id, item, values, expire)
        changed += 1
        say(f"  {item['name']} renewed in {label(server)}.")
    if changed:
        say("The next build uses the new values. A service that keeps the old one itself (a database's own "
            "password) still needs it changed there.")
        return pull(interactive_setup=False)
    return 0


def put_items(text, *, maker=False):
    """Makes or changes items by name (9. above), from a JSON request:
         {"items": [{"name", "kind": "login" or "note" (a new item's; note when left out), "user", "password",
                     "urls": [addresses], "notes", "fields": {field: value}, "shown": [fields not hidden]}]}
    A name no item has is made, in the folder Matrix; the one item that has it is changed: what the request leaves
    out stays, its password and addresses are replaced (the old password kept in the item's history, as the apps
    keep it). Two items with the name stop it. Fields are hidden but for expiry, generate and those in shown.
    Fetches the copy again after."""
    try:
        wanted = json.loads(text)
    except ValueError as error:
        raise Failure(f"put: the request on stdin is not JSON ({error})") from None
    items = wanted.get("items") if isinstance(wanted, dict) else None
    if not isinstance(items, list):
        raise Failure("put: the request has no list of items")
    for item in items:
        if not isinstance(item, dict) or not isinstance(item.get("name"), str) or not item["name"].strip():
            raise Failure("put: every item needs a name")
        if item.get("kind", "note") not in ("login", "note"):
            raise Failure(f"put: {item['name']}: kind is login or note")
        for field in ("user", "password", "notes"):
            if item.get(field) is not None and not isinstance(item[field], str):
                raise Failure(f"put: {item['name']}: {field} is not text")
        urls = item.get("urls")
        if urls is not None and (not isinstance(urls, list) or not all(isinstance(u, str) and u for u in urls)):
            raise Failure(f"put: {item['name']}: urls is not a list of addresses")
        fields = item.get("fields") or {}
        if not isinstance(fields, dict) or not all(isinstance(v, (str, bool)) for v in fields.values()):
            raise Failure(f"put: {item['name']}: fields is not an object of texts")
    if not items:
        return pull(interactive_setup=False)

    server, entry, device, opened, token, user_key = primary("create-key" if maker else "put")
    names = matrix_names(opened)
    targets = [names.get(item["name"], item["name"]) for item in items]
    if len(set(targets)) != len(targets):
        raise Failure("put: the request contains multiple changes to the same item.")
    resolved = [named_items(opened, item["name"]) for item in items]
    folder = None
    changes = []
    for item, (name, found) in zip(items, resolved):
        shown = {"expiry", "generate"} | set(item.get("shown") or [])
        fields = [(field, value, field not in shown) for field, value in (item.get("fields") or {}).items()]
        if found:
            item_id, current = found[0]
            if item.get("kind") and current.get("kind") != item["kind"]:
                raise Failure(f"put: {name} is a {current.get('kind')} in the vault, not a {item['kind']}.")

            def change(cipher, key, set_field, item=item, fields=fields):
                for field, value, hidden in fields:
                    set_field(field, value, hidden)
                if item.get("notes") is not None:
                    cipher["notes"] = encrypt(item["notes"], key) if item["notes"] else None
                if cipher.get("type") != 1:
                    return
                login = cipher.get("login") or {}
                cipher["login"] = login
                if item.get("user") is not None:
                    login["username"] = encrypt(item["user"], key) if item["user"] else None
                if item.get("password") is not None:
                    old = decrypt(login["password"], key).decode() if login.get("password") else None
                    if old != item["password"]:
                        if login.get("password"):
                            history = cipher.get("passwordHistory") or []
                            history.insert(0, {"password": login["password"], "lastUsedDate": now_utc().isoformat()})
                            cipher["passwordHistory"] = history[:5]
                        login["password"] = encrypt(item["password"], key) if item["password"] else None
                        login["passwordRevisionDate"] = now_utc().isoformat()
                if item.get("urls") is not None:
                    login["uris"] = [{"uri": encrypt(url, key), "match": None}
                                     for url in dict.fromkeys(item["urls"])] or None

            edit_item(server, entry, token, user_key, item_id, name, change, expected=current if maker else None)
            say(f"nx-vault: {name} changed in {label(server)}.")
        else:
            if folder is None:
                folder = folder_id(server, entry, token, user_key, "Matrix")
            item_id = create_item(server, entry, token, user_key, {
                "name": name, "kind": item.get("kind", "note"), "user": item.get("user"),
                "password": item.get("password"), "urls": item.get("urls") or [], "notes": item.get("notes"),
                "fields": fields}, folder)
            say(f"nx-vault: {name} made in {label(server)} (folder Matrix).")
        if maker:
            expected = {COMMON.get(simple(field), camel(field)): value for field, value, _ in fields}
            changes.append((item_id, name, {"name": name, **expected}))
    if maker:
        return verify_changes(server, entry, device, changes)
    return pull(interactive_setup=False)


def settings_schema():
    return {
        "config-accounts": {
            "mailboxes": dict, "cloudItems": list, "legacyNames": dict, "relay": str,
            **dict.fromkeys(("playItem", "gitItem", "gitMailItem", "primary", "secondary",
                             "primaryItem", "secondaryItem", "musicBot", "smsObserver"), str)},
        "config-services": {
            "feedGroups": dict, **dict.fromkeys(("card", "secondaryRoot", "extraGitUrl",
                                                 "phoneUser", "notifyUrl"), str),
            **dict.fromkeys(("githubOwners", "repos", "follow", "lists", "assistantRooms",
                             "calendars", "roomIds"), list)},
        "config-desktop": {"plugin_settings.json": dict, "settings.json": dict},
    }


def import_settings(text, apply=False):
    """Import only the staged settings. Existing logins and changed notes are never edited."""
    schema = settings_schema()
    try:
        notes = json.loads(text)
        if isinstance(notes, dict):
            notes = {MATRIX_NAMES.get(name, name): value for name, value in notes.items()}
        if not isinstance(notes, dict) or notes.keys() != schema.keys():
            raise ValueError
        for name, fields in schema.items():
            if not isinstance(notes[name], dict) or not all(
                    isinstance(notes[name].get(k), t) for k, t in fields.items()):
                raise ValueError
        accounts = notes["config-accounts"]
        if (accounts["relay"] not in accounts["mailboxes"] or not accounts["cloudItems"]
                or accounts["primary"] == accounts["secondary"]
                or not re.fullmatch(r"[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}", notes["config-services"]["card"])):
            raise ValueError
    except (ValueError, TypeError):
        raise Failure("Invalid private settings. Check the project secrets/vault-private/settings.json file.") from None

    if not apply:
        for name in schema:
            say(f"  {name} (hidden settings field)")
        say("Local preview only. No vault was contacted.")
        return 0

    def existing(opened):
        ids = {}
        for name, expected in notes.items():
            matches = [(i, item) for i, item in opened if MATRIX_NAMES.get(item["name"], item["name"]) == name]
            if not matches:
                continue
            item_id, item = matches[0]
            try:
                same = json.loads(item.get("settings", "")) == expected
            except (ValueError, TypeError):
                same = False
            if (len(matches) != 1 or not item_id or item.get("kind") != "note" or not in_matrix_folder(item)
                    or item.get("_archived") or not same):
                raise Failure(f"Conflict for {name}. Check the note in Vaultwarden. Nothing was overwritten.")
            ids[name] = item_id
        return ids

    server, entry, device, opened, token, user_key = primary("import-settings")
    ids = existing(opened)  # Preflight all three before creating even the folder.
    if len(ids) != len(notes):
        folder = folder_id(server, entry, token, user_key, "Matrix")
        for name, values in notes.items():
            if name not in ids:
                settings = json.dumps(values, ensure_ascii=False, separators=(",", ":"))
                ids[name] = create_item(server, entry, token, user_key, {
                    "name": name, "kind": "note",
                    "fields": [("settings", settings, True), ("expiry", "never", False)]}, folder)
                say(f"  Created {name}")

    latest, left, _, _ = fetch(server, entry, device)
    if left["unreadable"] or existing(latest) != ids:
        raise Failure("Could not verify all three notes. Check Vaultwarden before rebuilding.")
    write_private(COPY_FILE, copy_of(latest, server, left))
    say("Verified all three settings notes on Vaultwarden and refreshed the local copy.")
    return 0


${builtins.readFile ./manage.py}
${builtins.readFile ./clipboard.py}
${builtins.readFile ./jsonc.py}
CONFIG_EDITOR = ${builtins.toJSON (if hostConfig then builtins.readFile ./config-editor.lua else "")}
${builtins.readFile ./config.py}

# ---------------------------------------------------------------- main

def main():
    parser = argparse.ArgumentParser(
        prog="matrix vault" if os.environ.get("MATRIX_VAULT_KEY_MAKERS") else "nx-vault", description="The Bitwarden vault for the builds: fetched before each one, read by "
                                     "matrix/helpers/vault.nix as vault.<item>.<field>.")
    sub = parser.add_subparsers(dest="command", required=True)
    management_commands(sub)
    clipboard_command(sub)
    sub.add_parser("pull", help="fetch every item into /run/matrix-vault/vault.json (sets up access the first time)")
    one = sub.add_parser("setup", help="give this machine access to a vault: address, email, master password")
    one.add_argument("server", nargs="?", help="the vault: bitwarden.com, eu, or an address like "
                                               "mjolnir.<tailnet>.ts.net/vault")
    one.add_argument("--api-key", action="store_true", help="log in with the account's API key (for a two-step "
                                                             "login nx-vault cannot type)")
    sub.add_parser("status", help="the vaults set up here and the copy (no secrets)")
    sub.add_parser("list", help="the items of the copy: names, kinds, field names, expire and generate (no secrets)")
    organize_cmd = sub.add_parser("organize", help="preview Matrix item renames on the primary Vaultwarden")
    action = organize_cmd.add_mutually_exclusive_group()
    action.add_argument("--apply", metavar="CODE", help="apply the exact changes shown in a previous preview")
    action.add_argument("--plan-id", action="store_true", help="print only the preview code to stdout for scripts")
    again = sub.add_parser("renew", help="renew listed keys or items, or review those expiring within 30 days")
    again.add_argument("items", nargs="*", help="item names or full key names from matrix vault key list")
    put = sub.add_parser("set", help="one field of an item, its value from stdin (an item not there is made)")
    put.add_argument("item")
    put.add_argument("field")
    put.add_argument("--text", action="store_true", help="a plain text field, not a hidden one")
    put.add_argument("--expire", default="unknown", help="the expiry of an item made new (YYYY-MM-DD, never)")
    sub.add_parser("login", help="make or change a login, from a JSON request on stdin; prints its id")
    sub.add_parser("put", help="make or change whole items by name, from a JSON request on stdin (asks nothing)")
    settings = sub.add_parser("import-settings", help="preview private settings from JSON on stdin")
    settings.add_argument("--apply", action="store_true", help="create missing notes on the primary Vaultwarden")
    check = sub.add_parser("check-password", help="whether the master password on stdin (asked at a terminal) is the account's")
    check.add_argument("--from-vault", action="store_true", help="the password of the vault's own login item instead "
                                                                  "(the item with the vault's address)")
    args = parser.parse_args()
    try:
        if args.command in ("item", "key", "create-key"):
            return manage(args)
        if args.command == "clipboard":
            return vault_clipboard(args.copy)
        if args.command == "pull":
            return pull(build_host=os.environ.get("MATRIX_CONFIG_BUILD_HOST"))
        if args.command == "setup":
            return setup(args.server, args.api_key)
        if args.command == "status":
            return status()
        if args.command == "list":
            return list_items()
        if args.command == "organize":
            return organize(args.apply, args.plan_id)
        if args.command == "set":
            return set_value(args.item, args.field, args.text, args.expire)
        if args.command == "login":
            return save_login(sys.stdin.read())
        if args.command == "put":
            return put_items(sys.stdin.read())
        if args.command == "import-settings":
            return import_settings(sys.stdin.read(), args.apply)
        if args.command == "check-password":
            if args.from_vault:
                return check_password(*own_password())
            if sys.stdin.isatty():
                return check_password(getpass.getpass("Master password: "))
            return check_password(sys.stdin.read().rstrip("\n"))
        return renew(args.items)
    except Failure as error:
        say(f"nx-vault: {error}")
        return 1
    except KeyboardInterrupt:
        say("")
        return 130
    except EOFError:
        say("Input cancelled. No value was supplied.")
        return 1


if __name__ == "__main__":
    sys.exit(${if hostConfig then "config_main" else "main"}())
''
