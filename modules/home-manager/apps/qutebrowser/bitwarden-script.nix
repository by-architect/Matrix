# bitwarden-script — the qutebrowser userscript behind the runner's Bitwarden
# commands: `spawn --userscript matrix-bitwarden <what>`.
#
# Returns the program text; default.nix builds it with writePython3Bin, which
# runs flake8 over it at build time. Written without the two sequences a Nix
# '' string treats specially, so nothing here is escaped.
#
# picker: matrix-picker's path. fillJs: the file page-fill.nix's script is
# written to. duck: qute-duck's path. zbarimg: zbar's QR code reader. grim: a
# Wayland screenshot tool, for a QR code on the screen.
{ picker, fillJs, duck, zbarimg, grim }:

''
"""matrix-bitwarden: the vault's logins and passkeys in qutebrowser.

qutebrowser runs it for the runner's Bitwarden commands (Alt+Enter):
:spawn --userscript matrix-bitwarden <what>

  login          fills the page's username and password fields, then turns
                 on insert mode, so Enter sends the form
  username       types a login's username into the focused field
  password       types a login's password into the focused field
  code           types a login's one-time code (TOTP) into the focused field
  card           fills the page's payment card form with a card (its number,
                 name, expiry and security code); a form in a payment frame
                 of another site gets it when that frame has the keyboard
                 (click in its card number field first)
  passkey        answers the page's passkey request: signs in with a passkey
                 from the vault, or makes a new one and saves it there
  save           saves the login typed into the page's form, as a new login
                 or into one of the site's
  create         makes a login for this site (a new Duck Address, a made-up
                 username or one typed in, and a new password), saves it and
                 fills the sign-up form
  new-password   makes a new password for one of the site's logins, saves it
                 (the old one stays in its history) and puts it in the form
  new-username   types a made-up username into the focused field
  authenticator  saves the site's one-time code secret, read from the QR code
                 on the screen or typed in, and types its current code
  sync           fetches the vault again

The ones that ask which login show the current site's logins first, marked
with a star.

The automatic menus, which config.py's autofill hook (autofill-hook.nix)
runs when the page script matrix-autofill.user.js (autofill-watch.nix) asks:

  auto-login     a login field was focused: the page's passkeys, the site's
                 logins, a new login with a Duck Address, all logins
  auto-signup    a sign-up field was focused: a new login with a Duck Address
                 (made, saved and filled at once) first, then the same
  auto-code      a one-time code field was focused: the site's codes, or
                 setting one up from the page's QR code
  auto-passkey   the page asks for a passkey: passkey, at once
  auto-card      a payment card field was focused: the cards (no menu when
                 the vault has none)
  auto-save X    a login was sent that the vault does not have: save it as a
                 new login, or update one of the site's (X: the file the hook
                 wrote it to, in this user's folder in memory)

The vault is the one every build reads, with the same login: nx-vault keeps
the API key and item key that the first build's login made
(/var/lib/matrix-vault/access.json), and `nx-vault pull` writes every item to
/run/matrix-vault/vault.json, in memory only. That copy is read here, and
fetched first when it is missing (after a reboot) or older than ten minutes.
What is saved goes into the vault with `nx-vault login`. No master password,
no other login; but a passkey is signed user-verified with the master password,
which `nx-vault check-password --from-vault` checks from the vault's own login
item (at most once every 15 minutes), as a Bitwarden app checks it.

Passkeys: qutebrowser has no passkey dialog of its own, so the user script
passkey.user.js (passkey-shim.nix) stands in for it in every page: it keeps
the page's request on the page, where this reads it (in the page's HTML), and
this answers it. The site's address comes from qutebrowser, never from the
page, so a page gets passkeys for its own site only.
"""

import base64
import hashlib
import hmac
import json
import os
import re
import secrets
import shutil
import string
import struct
import subprocess
import sys
import time
import urllib.parse
import uuid

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec

PICKER = "${picker}"
FILL_JS = "${fillJs}"
DUCK = "${duck}"
ZBARIMG = "${zbarimg}"
GRIM = "${grim}"
SELF = os.path.realpath(__file__)   # step two of a save runs this again
COPY = os.environ.get("MATRIX_VAULT_FILE") or "/run/matrix-vault/vault.json"
FRESH = 10 * 60          # seconds the copy is used before it is fetched again
VERIFIED_FOR = 15 * 60   # seconds a right master password counts as user verification
PAD = 4096               # bytes of the one-time pad a typed login comes back locked with

# Second-level names under a country's domain (example.co.uk, mersin.edu.tr):
# the site is the name below them.
SECOND_LEVEL = {"ac", "co", "com", "edu", "gen", "gov", "k12", "net", "org", "web"}
B32 = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
STEAM = "23456789BCDFGHJKMNPQRTVWXY"
SYMBOLS = "!#$%&*+-=?@^_"

# Passkeys as Bitwarden makes them: its apps' AAGUID (so a site shows them as
# Bitwarden's), backed up and synced, and the authenticator data flags.
AAGUID = bytes.fromhex("d548826e79b4db40a3d811116f7e8349")
UP, UV, BE, BS, AT = 0x01, 0x04, 0x08, 0x10, 0x40
GUID = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")

# The fill commands: what a login needs to have, and the picker's prompt.
ACTIONS = {
    "login": ("Fill › ", ("password", "user")),
    "username": ("Username › ", ("user",)),
    "password": ("Password › ", ("password",)),
    "code": ("One-time code › ", ("totp",)),
}
NEEDS = {"password": "a password", "user": "a username", "totp": "a one-time code"}
NEW = object()   # "a new login", among the picked ones


class Stop(Exception):
    """Ends the run with this message in qutebrowser's status bar."""


fifo = None


def qute(command):
    """One qutebrowser command; qutebrowser runs each line as it comes."""
    global fifo
    if fifo is None:
        fifo = open(os.environ["QUTE_FIFO"], "w", buffering=1)
    fifo.write(command.replace("\n", " ") + "\n")


# One quoted argument: qutebrowser reads \" and \\ in it, and nothing else.
def info(text):
    qute("message-info " + json.dumps("Bitwarden: " + text, ensure_ascii=False))


def error(text):
    qute("message-error " + json.dumps("Bitwarden: " + text, ensure_ascii=False))


def ago(seconds):
    minutes = int(seconds // 60)
    return f"{minutes} minutes ago" if minutes < 120 else f"{minutes // 60} hours ago"


def last_line(text):
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    return lines[-1].removeprefix("nx-vault: ") if lines else ""


def runtime_dir():
    """This user's own folder in memory, for the short-lived files here."""
    path = os.path.join(os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}", "matrix-bitwarden")
    os.makedirs(path, mode=0o700, exist_ok=True)
    os.chmod(path, 0o700)
    return path


# ---------------------------------------------------------------- the vault

def nx_vault():
    found = shutil.which("nx-vault") or "/run/current-system/sw/bin/nx-vault"
    if not os.access(found, os.X_OK):
        raise Stop("nx-vault is not installed here (matrix/system/nx-vault, which every NixOS machine here imports)")
    return found


def pull():
    """Fetches the vault into the copy with nx-vault's own login; its last line."""
    try:
        done = subprocess.run([nx_vault(), "pull"], stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=120)
    except subprocess.TimeoutExpired:
        raise Stop("nx-vault pull took over two minutes: is the vault reachable?")
    if done.returncode != 0:
        raise Stop("could not fetch the vault: " + (last_line(done.stdout + done.stderr) or "nx-vault pull failed"))
    return last_line(done.stdout + done.stderr)


def load():
    """The copy, fetched first when it is missing or old. A failed fetch with
    an older copy at hand uses that copy, and says so."""
    try:
        age = time.time() - os.path.getmtime(COPY)
    except OSError:
        age = None
    if age is None or age > FRESH:
        info("fetching the vault…")
        try:
            pull()
        except Stop as e:
            if age is None:
                raise
            error(f"{str(e).rstrip('.')}; using the copy from {ago(age)}")
    try:
        with open(COPY) as f:
            return json.load(f)
    except (OSError, ValueError) as e:
        raise Stop(f"could not read the vault's copy ({e})")


def logins(copy):
    """Every login of the copy once: items with a name of their own, and each
    member of a name several items share (they are in its block)."""
    return items_of(copy, "login")


def items_of(copy, kind):
    """Every item of one kind in the copy once (see logins)."""
    pool = [item for item in copy.get("items", {}).values() if not item.get("_duplicates")]
    for members in copy.get("blocks", {}).values():
        pool.extend(members)
    seen, found = set(), []
    for item in pool:
        if item.get("kind") != kind:
            continue
        mark = json.dumps(item, sort_keys=True)
        if mark not in seen:
            seen.add(mark)
            found.append(item)
    return found


def save_login(request):
    """Makes or changes a login in the vault (nx-vault login, the request on
    its stdin, never on a command line); the copy is fetched again after."""
    try:
        done = subprocess.run([nx_vault(), "login"], input=json.dumps(request),
                              capture_output=True, text=True, timeout=180)
    except subprocess.TimeoutExpired:
        raise Stop("nx-vault login took over three minutes: is the vault reachable?")
    if done.returncode != 0:
        raise Stop("could not save it in the vault: " + (last_line(done.stderr) or "nx-vault login failed"))


# ---------------------------------------------------------------- sites

def host_of(address):
    """A web address's host, without port and www; "" for other addresses
    (androidapp://…). An address without a scheme counts as a web one."""
    address = (address or "").strip().lower()
    if "://" in address:
        scheme, address = address.split("://", 1)
        if scheme not in ("http", "https"):
            return ""
    address = re.split(r"[/?#]", address, maxsplit=1)[0]
    address = address.rsplit("@", 1)[-1]
    address = re.sub(r":\d+$", "", address)
    return address.removeprefix("www.")


def site_of(host):
    """The site a host belongs to: login.example.com and example.com are one."""
    labels = host.split(".")
    if re.fullmatch(r"[\d.]+", host) or ":" in host or len(labels) < 2:
        return host
    if len(labels) >= 3 and len(labels[-1]) == 2 and labels[-2] in SECOND_LEVEL:
        return ".".join(labels[-3:])
    return ".".join(labels[-2:])


def belongs(item, host):
    """A login is the site's when one of its addresses is on the same site,
    or (for one without addresses) when its name holds the site's name."""
    if not host:
        return False
    site = site_of(host)
    for address in item.get("urls") or []:
        other = host_of(address)
        if other and site_of(other) == site:
            return True
    name = site.split(".")[0]
    return len(name) >= 3 and name in (item.get("name") or "").lower()


def page():
    """The current page as qutebrowser says it is: (origin, host). A page
    that is no web site stops here."""
    return origin_of(os.environ.get("QUTE_URL", ""))


def origin_of(address):
    """(origin, host) of a web address."""
    parts = urllib.parse.urlsplit(address)
    if parts.scheme not in ("http", "https") or not parts.hostname:
        raise Stop("this is no web page: open the site first")
    host = parts.hostname.lower()
    try:
        port = parts.port
    except ValueError:
        raise Stop("the page's address has a port that is no number")
    shown = f"[{host}]" if ":" in host else host
    default = {"http": 80, "https": 443}[parts.scheme]
    return f"{parts.scheme}://{shown}" + (f":{port}" if port and port != default else ""), host


# ---------------------------------------------------------------- one-time codes

def decode_b32(text):
    """A secret as Bitwarden reads it: upper case, any other character left
    out, whole bytes only. So the code is the one its apps show, even for a
    secret that is not quite base32."""
    bits = "".join(f"{B32.index(c):05b}" for c in text.upper() if c in B32)
    return bytes(int(bits[i:i + 8], 2) for i in range(0, len(bits) - 7, 8))


def number(text, default, low, high):
    try:
        return max(low, min(high, int(text)))
    except (TypeError, ValueError):
        return default


def one_time_code(spec, now=None):
    """The current code of a TOTP secret, as Bitwarden keeps and reads it: an
    otpauth:// address, a steam:// one, or the bare secret. And its seconds
    left."""
    spec = spec.strip()
    digits, period, algorithm, steam = 6, 30, "sha1", False
    if spec.lower().startswith("otpauth://"):
        query = {k.lower(): v[0] for k, v in urllib.parse.parse_qs(urllib.parse.urlparse(spec).query).items()}
        secret = query.get("secret", "")
        digits = number(query.get("digits"), 6, 1, 10)
        period = number(query.get("period"), 30, 1, 86400)
        algorithm = query.get("algorithm", "sha1").lower()
        if algorithm not in ("sha1", "sha256", "sha512"):
            algorithm = "sha1"
    elif spec.lower().startswith("steam://"):
        secret, steam = spec[len("steam://"):], True
    else:
        secret = spec
    key = decode_b32(secret)
    if not key:
        raise Stop("that one-time code secret is empty or not valid")
    now = time.time() if now is None else now
    mac = hmac.new(key, struct.pack(">Q", int(now) // period), algorithm).digest()
    offset = mac[-1] & 0x0F
    value = int.from_bytes(mac[offset:offset + 4], "big") & 0x7FFFFFFF
    left = period - int(now) % period
    if steam:
        code = ""
        for _ in range(5):
            code += STEAM[value % 26]
            value //= 26
        return code, left
    return str(value % 10 ** digits).zfill(digits), left


def fresh_code(spec):
    """The current code; one about to change waits for the next, so it still
    works when it is sent."""
    code, left = one_time_code(spec)
    if left <= 2:
        time.sleep(left)
        code, left = one_time_code(spec)
    return code


# ---------------------------------------------------------------- made up

def new_password(length=20):
    """A new password: letters, digits and symbols most sites take, with one
    of each kind at least."""
    kinds = [string.ascii_lowercase, string.ascii_uppercase, string.digits, SYMBOLS]
    alphabet = "".join(kinds)
    while True:
        password = "".join(secrets.choice(alphabet) for _ in range(length))
        if all(any(c in kind for c in password) for kind in kinds):
            return password


def new_username():
    """A made-up username one can say: three syllables and four digits."""
    word = "".join(secrets.choice("bdfgklmnprstvz") + secrets.choice("aeiou") for _ in range(3))
    return word + str(1000 + secrets.randbelow(9000))


def duck_address():
    """A new private Duck Address, from qute-duck."""
    try:
        done = subprocess.run([DUCK, "new"], capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise Stop(f"qute-duck did not answer ({e})")
    address = done.stdout.strip()
    if done.returncode != 0 or not address.endswith("@duck.com"):
        raise Stop("could not make a Duck Address: " + (last_line(done.stderr).removeprefix("qute-duck: ") or "qute-duck failed"))
    return address


# ---------------------------------------------------------------- qutebrowser

def b64(text):
    return base64.b64encode(text.encode()).decode()


def b64url(data):
    return base64.urlsafe_b64encode(data).decode().rstrip("=")


def unb64url(text):
    text = text.strip().replace("+", "-").replace("/", "_")
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def page_call(call, quiet=False):
    """Loads page-fill's functions into the page's jseval world, then calls
    one; the values in it are base64, so nothing in them is read as a
    command."""
    qute(f"jseval --quiet --file {FILL_JS}")
    qute(("jseval --quiet " if quiet else "jseval ") + call)


def page_html():
    """The page's HTML, as qutebrowser wrote it for this run."""
    path = os.environ.get("QUTE_HTML")
    if not path:
        raise Stop("qutebrowser gave no page HTML")
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


def menu(args, text):
    """Runs the picker, holding menu.lock (this process's id) while it is
    shown, so the autofill hook opens no second menu over it."""
    lock = os.path.join(runtime_dir(), "menu.lock")
    with open(lock, "w") as f:
        f.write(str(os.getpid()))
    try:
        return subprocess.run([PICKER] + args, input=text, capture_output=True, text=True,
                              stdin=None if text is not None else subprocess.DEVNULL)
    except OSError as e:
        raise Stop(f"the picker did not start ({e})")
    finally:
        try:
            os.remove(lock)
        except OSError:
            pass


def pick(labels, prompt, placeholder):
    """The picked line's number, or None for Esc."""
    done = menu(["--index", "--prompt", prompt, "--placeholder", placeholder],
                "".join(" ".join(label.split()) + "\n" for label in labels))
    answer = done.stdout.strip()
    if done.returncode != 0 or not answer.isdigit() or int(answer) >= len(labels):
        return None
    return int(answer)


def ask_text(prompt, placeholder, secret=False):
    """A line typed into the picker (hidden for a secret), or None for Esc."""
    done = menu(["--password" if secret else "--input", "--prompt", prompt, "--placeholder", placeholder], None)
    typed = done.stdout.rstrip("\n")
    return typed if done.returncode == 0 and typed else None


def label(item, here=False, lead=""):
    text = lead + ("★ " if here else "") + (item.get("name") or "(no name)")
    if item.get("user"):
        text += " · " + item["user"]
    return text


def choose_target(found, name, prompt, describe):
    """One of the site's logins to save into, or NEW for a new one; None for
    Esc."""
    chosen = pick([describe(item) for item in found] + [f"New login for {name}"], prompt,
                  f"The logins of {name}" if found else f"{name} has no login in the vault yet")
    if chosen is None:
        return None
    return NEW if chosen == len(found) else found[chosen]


# ---------------------------------------------------------------- fill

def fill(what):
    prompt, needs = ACTIONS[what]
    host = host_of(os.environ.get("QUTE_URL", ""))
    found = [item for item in logins(load()) if any(item.get(field) for field in needs)]
    if not found:
        raise Stop("no login in the vault has " + " or ".join(NEEDS[field] for field in needs))
    rows = sorted(((belongs(item, host), item) for item in found),
                  key=lambda row: (not row[0], (row[1].get("name") or "").lower(),
                                   (row[1].get("user") or "").lower()))
    hint = f"Search the logins, {host} first" if host else "Search the logins"
    chosen = pick([label(item, here) for here, item in rows], prompt, hint)
    if chosen is None:
        return
    item = rows[chosen][1]
    if what == "login":
        page_call(f'matrixFill("{b64(item.get("user") or "")}", "{b64(item.get("password") or "")}", "login")')
        qute("mode-enter insert")
    elif what == "username":
        page_call(f'matrixType("{b64(item["user"])}", "username")')
    elif what == "password":
        page_call(f'matrixType("{b64(item["password"])}", "password")')
    else:
        page_call(f'matrixType("{b64(fresh_code(item["totp"]))}", "one-time code")')


# ---------------------------------------------------------------- cards

def card_label(item):
    """A card in the picker: its name, brand and last four digits, expiry and
    holder (never the whole number or the code)."""
    digits = re.sub(r"\D", "", item.get("number") or "")
    parts = [item.get("name") or "(no name)", f"{item.get('brand') or 'Card'} •••• {digits[-4:]}"]
    month = re.sub(r"\D", "", item.get("expMonth") or "")
    year = re.sub(r"\D", "", item.get("expYear") or "")
    if month and year:
        parts.append(f"{int(month):02d}/{year[-2:]}")
    if item.get("cardholder"):
        parts.append(item["cardholder"])
    text = " · ".join(parts)
    return text + (" (expired)" if expired(item) else "")


def expired(item):
    expire = item.get("expire") or ""
    return bool(re.fullmatch(r"\d{4}-\d{2}-\d{2}", expire)) and expire < time.strftime("%Y-%m-%d")


def fill_card(auto=False):
    """Picks a card and fills the page's card form with it (page-fill's
    matrixFillCard, which hands it to a payment frame of another site when
    the page has no form it can reach). auto: from the autofill hook, which
    shows no menu when the vault has no card."""
    copy = load()
    found = [item for item in items_of(copy, "card") if item.get("number")]
    if not found:
        if auto:
            return
        if items_of(copy, "card"):
            raise Stop("the vault's copy has no card numbers: an older nx-vault fetched it. "
                       "Rebuild this machine, then Sync Bitwarden")
        raise Stop("no card in the vault")
    rows = sorted(found, key=lambda item: (expired(item), (item.get("name") or "").lower()))
    chosen = pick([card_label(item) for item in rows], "Card › ", "Search the cards")
    if chosen is None:
        return
    item = rows[chosen]
    card = {key: str(item.get(key) or "") for key in ("number", "cardholder", "expMonth", "expYear", "code", "brand")}
    page_call(f'matrixFillCard("{b64(json.dumps(card))}")')


# ---------------------------------------------------------------- save, create, new password

def save_start():
    """Saving the typed login, step one: page-fill reads the form and puts it
    on the page locked with a one-time pad that only this run knows (kept in
    a file of this user's, in memory); step two (save-read) runs as a new
    userscript, so that qutebrowser writes the page's HTML with it."""
    page()
    folder = runtime_dir()
    for old in os.listdir(folder):
        path = os.path.join(folder, old)
        if old.endswith(".pad") and time.time() - os.path.getmtime(path) > 300:
            os.remove(path)
    token = secrets.token_hex(8)
    pad = os.urandom(PAD)
    handle = os.open(os.path.join(folder, token + ".pad"), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(handle, "wb") as f:
        f.write(pad)
    page_call(f'matrixCapture("{base64.b64encode(pad).decode()}", "{token}")', quiet=True)
    qute(f"spawn --userscript {SELF} save-read {token} 1")


def save_read(token, attempt):
    """Saving the typed login, step two: unlocks what step one put on the
    page, takes it off, and saves it."""
    if not re.fullmatch(r"[0-9a-f]{16}", token):
        raise Stop("save-read needs the token of a save")
    path = os.path.join(runtime_dir(), token + ".pad")
    if not os.path.exists(path):
        raise Stop("this save is over: save again")
    match = re.search(r'<html\b[^>]*?\sdata-matrix-capture="([0-9a-f]{16}):([A-Za-z0-9+/=]+|too-long)"',
                      page_html(), re.IGNORECASE)
    if not match or match.group(1) != token:
        if attempt < 3:
            time.sleep(0.3)
            qute(f"spawn --userscript {SELF} save-read {token} {attempt + 1}")
            return
        os.remove(path)
        raise Stop("could not read the form on this page")
    qute('jseval --quiet document.documentElement.removeAttribute("data-matrix-capture")')
    with open(path, "rb") as f:
        pad = f.read()
    os.remove(path)
    if match.group(2) == "too-long":
        raise Stop("the login typed in is too long to save")
    locked = base64.b64decode(match.group(2))
    if len(locked) != len(pad):
        raise Stop("could not read the form on this page")
    found = json.loads(bytes(a ^ b for a, b in zip(locked, pad)).decode().rstrip(" "))
    user, password = found.get("user") or "", found.get("password") or ""
    if not password:
        raise Stop("no password is typed into this page's form")

    origin, host = page()
    name = host_of(origin)
    here = [item for item in logins(load()) if belongs(item, host)]
    for item in here:
        if (item.get("user") or "") == user and item.get("password") == password:
            info(f"this login is in the vault already, as {label(item)}")
            return
    here.sort(key=lambda item: (item.get("user") or "") != user)   # the same username first

    def describe(item):
        text = label(item, lead="Update ")
        if user and (item.get("user") or "") != user:
            text += f"  (username becomes {user})"
        return text

    target = choose_target(here, name, "Save login in › ", describe)
    if target is None:
        return
    if target is NEW:
        save_login({"name": name, "user": user or None, "password": password, "urls": [origin + "/"]})
        info(f"saved the new login {name}" + (f" · {user}" if user else "") + " in the vault")
    else:
        save_login({"id": target["_id"], "user": user or None, "password": password, "urls": [origin + "/"]})
        info(f"saved the login in {label(target)}")


def create(chosen=None):
    """A new login for this site, saved in the vault first, then filled into
    the sign-up form. chosen: the kind of username picked already (0 a new
    Duck Address, 1 a made-up one, 2 typed in); none asks."""
    origin, host = page()
    name = host_of(origin)
    if chosen is None:
        chosen = pick(["New Duck Address", "Made-up username", "Type a username or email"], "Username › ",
                      f"The username of the new login for {name}")
    if chosen is None:
        return
    if chosen == 0:
        user = duck_address()
    elif chosen == 1:
        user = new_username()
    else:
        user = ask_text("Username › ", f"The username or email for {name}")
        if not user:
            return
    password = new_password()
    save_login({"name": name, "user": user, "password": password, "urls": [origin + "/"]})
    info(f"saved the new login {name} · {user} in the vault")
    page_call(f'matrixFill("{b64(user)}", "{b64(password)}", "signup")')


def new_password_for_site():
    """A new password for one of the site's logins (or a new login), saved in
    the vault first, then put in the form."""
    origin, host = page()
    name = host_of(origin)
    here = [item for item in logins(load()) if belongs(item, host)]
    target = choose_target(here, name, "New password for › ", lambda item: label(item, lead="Change "))
    if target is None:
        return
    password = new_password()
    if target is NEW:
        save_login({"name": name, "password": password, "urls": [origin + "/"]})
    else:
        save_login({"id": target["_id"], "password": password, "urls": [origin + "/"]})
    page_call(f'matrixNewPassword("{b64(password)}")')


# ---------------------------------------------------------------- authenticator

def qr_codes(path):
    """The otpauth://totp addresses in the QR codes of an image (zbar)."""
    try:
        done = subprocess.run([ZBARIMG, "--raw", "--quiet", path], capture_output=True, text=True, timeout=20)
    except (OSError, subprocess.TimeoutExpired):
        return []
    return [line.strip() for line in done.stdout.splitlines() if line.strip().lower().startswith("otpauth://totp/")]


def read_image(path):
    """qr_codes of a file, which is then removed."""
    try:
        return qr_codes(path)
    finally:
        if os.path.exists(path):
            os.remove(path)


def scan_qr():
    """The otpauth:// address of the site's QR code, or None. Looked for in
    the images the page has in its HTML (most setup pages show the code so),
    then on the screen (grim, on Wayland), then in qutebrowser's screenshot of
    the tab."""
    folder = runtime_dir()
    for match in re.finditer(r'src="data:image/(?:png|jpe?g|gif|bmp|webp);base64,([A-Za-z0-9+/=]+)"', page_html()):
        path = os.path.join(folder, secrets.token_hex(8) + ".img")
        with open(path, "wb") as f:
            f.write(base64.b64decode(match.group(1)))
        found = read_image(path)
        if found:
            return found[0]
    shot = os.path.join(folder, secrets.token_hex(8) + ".png")
    if os.environ.get("WAYLAND_DISPLAY"):
        try:
            subprocess.run([GRIM, shot], capture_output=True, timeout=10)
        except (OSError, subprocess.TimeoutExpired):
            pass
        found = read_image(shot)
        if found:
            return found[0]
    qute(f"screenshot --force {shot}")
    deadline, size = time.time() + 5, -1
    while True:
        try:
            now = os.path.getsize(shot)
        except OSError:
            now = -1
        if now > 0 and now == size:
            break
        if time.time() > deadline:
            return None
        size = now
        time.sleep(0.2)
    found = read_image(shot)
    return found[0] if found else None


def authenticator():
    """Saves the site's one-time code secret in one of its logins (or a new
    one), then types the current code, which a site asks for to finish."""
    origin, host = page()
    name = host_of(origin)
    secret = scan_qr()
    if secret:
        info("read the site's QR code")
    else:
        secret = ask_text("Setup key › ", "No QR code on the screen: paste the setup key or otpauth:// address",
                          secret=True)
        if not secret:
            return
    one_time_code(secret)   # stops here when it makes no codes

    def describe(item):
        return label(item, lead="Add to ") + ("  (its one-time code is replaced)" if item.get("totp") else "")

    here = [item for item in logins(load()) if belongs(item, host)]
    target = choose_target(here, name, "Save the one-time code in › ", describe)
    if target is None:
        return
    if target is NEW:
        save_login({"name": name, "totp": secret, "urls": [origin + "/"]})
        info(f"saved the one-time code secret in the new login {name}")
    else:
        save_login({"id": target["_id"], "totp": secret, "urls": [origin + "/"]})
        info(f"saved the one-time code secret in {label(target)}")
    page_call(f'matrixType("{b64(fresh_code(secret))}", "one-time code")')


# ---------------------------------------------------------------- passkeys

def passkey_request():
    """The page's passkey request, as passkey.user.js keeps it on the page, or
    None."""
    match = re.search(r'<html\b[^>]*?\sdata-matrix-passkey="([A-Za-z0-9+/=]+)"', page_html(), re.IGNORECASE)
    if not match:
        return None
    try:
        request = json.loads(base64.b64decode(match.group(1)).decode())
    except ValueError:
        raise Stop("could not read the page's passkey request")
    if not isinstance(request, dict) or not re.fullmatch(r"[A-Za-z0-9-]{1,64}", str(request.get("id", ""))) \
            or not isinstance(request.get("challenge"), str):
        raise Stop("could not read the page's passkey request")
    return request


def answer(request, data):
    """Hands the answer to the page; what the page says back (it took it, or
    its request was over by then) shows in the status bar."""
    payload = base64.b64encode(json.dumps(data).encode()).decode()
    qute(f'jseval --world main __matrixPasskey.respond("{request["id"]}", "{payload}")')


def passkey_log(**values):
    """One line about a passkey step, in passkey.log of this user's folder in
    memory (the last 100 kept), to see afterwards why a site said no. No key,
    challenge or signature goes in it."""
    path = os.path.join(runtime_dir(), "passkey.log")
    try:
        with open(path) as f:
            lines = f.readlines()[-99:]
    except OSError:
        lines = []
    lines.append(json.dumps(dict(time=time.strftime("%Y-%m-%d %H:%M:%S"), **values)) + "\n")
    with open(path, "w") as f:
        f.writelines(lines)


def refuse(request, name, message):
    """Ends the page's request with an error, which the site then shows."""
    qute(f'jseval --quiet --world main __matrixPasskey.fail("{request["id"]}", "{name}", "{message}")')


def check_rp(rp_id, host):
    """A site may ask for passkeys of its own name or of the site above it
    (login.example.com for example.com), never of another one."""
    if rp_id == host:
        return
    if host.endswith("." + rp_id) and len(rp_id.split(".")) >= len(site_of(host).split(".")):
        return
    raise Stop(f"{host} asked for a passkey of {rp_id}, which is not its own: refused")


def raw_credential_id(credential_id):
    """A passkey's id as the site knows it, from the id Bitwarden keeps: a
    GUID's 16 bytes, or the bytes after "b64."; None for anything else."""
    if GUID.fullmatch(credential_id or ""):
        return uuid.UUID(credential_id).bytes
    if (credential_id or "").startswith("b64."):
        try:
            return unb64url(credential_id[4:])
        except ValueError:
            return None
    return None


def verified(request, rp_id):
    """User verification, as a Bitwarden app does it, with the master password,
    which is taken from the vault's own login item (nx-vault check-password
    --from-vault), so nothing is asked; a check that passed counts for 15
    minutes. Done even when the site says it does not need it
    ("discouraged"): GitHub's two-factor page says so, yet refuses a passkey
    that comes without it."""
    marker = os.path.join(runtime_dir(), "verified")
    try:
        if time.time() - os.path.getmtime(marker) < VERIFIED_FOR:
            return True
    except OSError:
        pass
    done = subprocess.run([nx_vault(), "check-password", "--from-vault"], stdin=subprocess.DEVNULL,
                          capture_output=True, text=True, timeout=120)
    if done.returncode != 0:
        raise Stop("could not verify the user: " + (last_line(done.stderr) or "nx-vault check-password failed"))
    with open(marker, "w"):
        pass
    return True


def client_data(kind, challenge, origin):
    return json.dumps({"type": kind, "challenge": challenge, "origin": origin, "crossOrigin": False},
                      separators=(",", ":")).encode()


def authenticator_data(rp_id, flags, counter, attested=b""):
    return hashlib.sha256(rp_id.encode()).digest() + bytes([flags]) + struct.pack(">I", counter) + attested


def cbor_head(major, length):
    if length < 24:
        return bytes([major << 5 | length])
    if length < 0x100:
        return bytes([major << 5 | 24, length])
    if length < 0x10000:
        return bytes([major << 5 | 25]) + struct.pack(">H", length)
    return bytes([major << 5 | 26]) + struct.pack(">I", length)


def cbor_text(text):
    data = text.encode()
    return cbor_head(3, len(data)) + data


def passkeys_for(request, host, found):
    """The vault's passkeys a sign-in request can take: [(item, passkey, raw
    id)], those of the site's name it asks for, and of the accounts it
    names, when it names some."""
    rp_id = str(request.get("rpId") or host).lower()
    check_rp(rp_id, host)
    allow = set(request.get("allow") or [])
    usable = []
    for item in found:
        for passkey in item.get("passkeys") or []:
            raw = raw_credential_id(passkey.get("credentialId"))
            if raw is None or (passkey.get("rpId") or "").lower() != rp_id:
                continue
            if allow and b64url(raw) not in allow:
                continue
            usable.append((item, passkey, raw))
    return usable


def passkey_label(item, passkey):
    return f"{passkey.get('userName') or passkey.get('userDisplayName') or '(no name)'} · {item.get('name')}"


def passkey_get(request, origin, host):
    rp_id = str(request.get("rpId") or host).lower()
    found = passkeys_for(request, host, logins(load()))
    if not found:
        if request.get("mediation") != "conditional":
            refuse(request, "NotAllowedError", "No passkey for this site in the vault.")
        raise Stop(f"the vault has no passkey for {rp_id}")
    chosen = pick([passkey_label(i, p) for i, p, _ in found], "Sign in with passkey › ", f"The passkeys for {rp_id}")
    if chosen is None:
        return
    sign_in(request, origin, *found[chosen])


def sign_in(request, origin, item, passkey, raw):
    """Signs the page's request with that passkey, and hands the answer over."""
    rp_id = (passkey.get("rpId") or "").lower()
    allow = set(request.get("allow") or [])
    checked = verified(request, rp_id)
    passkey_log(step="sign in", origin=origin, rpId=rp_id, mediation=request.get("mediation"),
                userVerification=request.get("userVerification"), allowed=len(allow),
                listedBySite=(b64url(raw) in allow) if allow else None, credentialId=passkey.get("credentialId"),
                item=item.get("name"), verified=checked, counter=passkey.get("counter"))
    if checked is False:
        return
    counter = int(passkey.get("counter") or 0)
    if counter > 0:
        # A passkey that counts its uses (one brought in from elsewhere) counts on, as the apps do.
        counter += 1
        save_login({"id": item["_id"], "passkey": dict(passkey, counter=str(counter))})
    key = serialization.load_der_private_key(unb64url(passkey["keyValue"]), password=None)
    if not isinstance(key, ec.EllipticCurvePrivateKey):
        raise Stop("that passkey's key is not one this can sign with")
    client = client_data("webauthn.get", request["challenge"], origin)
    auth = authenticator_data(rp_id, UP | BE | BS | (UV if checked else 0), counter)
    signature = key.sign(auth + hashlib.sha256(client).digest(), ec.ECDSA(hashes.SHA256()))
    answer(request, {"type": "get", "id": b64url(raw), "rawId": b64url(raw), "clientDataJSON": b64url(client),
                     "authenticatorData": b64url(auth), "signature": b64url(signature),
                     "userHandle": passkey.get("userHandle") or None,
                     # The old U2F extension a site may ask for (GitHub's two-factor page): false, as a browser
                     # says it when the passkey was found under the site's own name.
                     "extensions": {"appid": False} if request.get("appid") else {}})
    info(f"gave {rp_id} the passkey of {passkey.get('userName') or item.get('name')}")


def passkey_create(request, origin, host):
    rp = request.get("rp") or {}
    user = request.get("user") or {}
    rp_id = str(rp.get("id") or host).lower()
    check_rp(rp_id, host)
    if not user.get("id"):
        raise Stop("the page's passkey request has no user")
    if -7 not in (request.get("algs") or [-7]):
        refuse(request, "NotSupportedError", "The vault's passkeys are ES256 (P-256) keys only.")
        raise Stop("this site wants a kind of passkey the vault's are not (they are ES256)")
    found = logins(load())
    exclude = set(request.get("exclude") or [])
    for item in found:
        for passkey in item.get("passkeys") or []:
            raw = raw_credential_id(passkey.get("credentialId"))
            if raw is not None and (passkey.get("rpId") or "").lower() == rp_id and b64url(raw) in exclude:
                refuse(request, "InvalidStateError", "This account has a passkey in the vault already.")
                raise Stop(f"this account's passkey is in the vault already, in {label(item)}")

    def describe(item):
        return label(item, lead="Save in ") + ("  (its passkey is replaced)" if item.get("passkeys") else "")

    def ours(item):
        return belongs(item, host) or any((p.get("rpId") or "").lower() == rp_id for p in item.get("passkeys") or [])

    here = [item for item in found if ours(item)]
    target = choose_target(here, rp_id, "Save passkey in › ", describe)
    if target is None:
        return
    checked = verified(request, rp_id)
    if checked is False:
        return
    key = ec.generate_private_key(ec.SECP256R1())
    credential_id = str(uuid.uuid4())
    raw = uuid.UUID(credential_id).bytes
    resident = request.get("residentKey") in ("required", "preferred")
    passkey = {
        "credentialId": credential_id, "keyType": "public-key", "keyAlgorithm": "ECDSA", "keyCurve": "P-256",
        "keyValue": b64url(key.private_bytes(serialization.Encoding.DER, serialization.PrivateFormat.PKCS8,
                                             serialization.NoEncryption())),
        "rpId": rp_id, "rpName": rp.get("name") or rp_id, "userHandle": user["id"],
        "userName": user.get("name") or "", "userDisplayName": user.get("displayName") or "",
        "counter": "0", "discoverable": "true" if resident else "false",
    }
    # In the vault first: a passkey the site has, but the vault not, would be lost.
    if target is NEW:
        save_login({"name": rp_id, "user": user.get("name") or None, "urls": [origin + "/"], "passkey": passkey})
    else:
        change = {"id": target["_id"], "passkey": passkey}
        if not target.get("user") and user.get("name"):
            change["user"] = user["name"]   # as the apps do, for a login without one
        save_login(change)

    numbers = key.public_key().public_numbers()
    # The public key in COSE (EC2, ES256, P-256), in the CTAP2 order, as the apps write it.
    cose = b"".join([bytes([0xa5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 0x20]), numbers.x.to_bytes(32, "big"),
                     bytes([0x22, 0x58, 0x20]), numbers.y.to_bytes(32, "big")])
    attested = AAGUID + struct.pack(">H", len(raw)) + raw + cose
    auth = authenticator_data(rp_id, UP | BE | BS | AT | (UV if checked else 0), 0, attested)
    attestation = b"".join([cbor_head(5, 3), cbor_text("fmt"), cbor_text("none"), cbor_text("attStmt"), cbor_head(5, 0),
                            cbor_text("authData"), cbor_head(2, len(auth)), auth])
    client = client_data("webauthn.create", request["challenge"], origin)
    public = key.public_key().public_bytes(serialization.Encoding.DER,
                                           serialization.PublicFormat.SubjectPublicKeyInfo)
    answer(request, {"type": "create", "id": b64url(raw), "rawId": b64url(raw), "clientDataJSON": b64url(client),
                     "attestationObject": b64url(attestation), "authenticatorData": b64url(auth),
                     "publicKey": b64url(public), "publicKeyAlgorithm": -7, "transports": ["hybrid", "internal"],
                     "extensions": {"credProps": {"rk": resident}} if request.get("credProps") else {}})
    info(f"saved a passkey for {user.get('name') or rp_id} on {rp_id} in the vault")


def passkey():
    origin, host = page()
    request = passkey_request()
    if request is None:
        raise Stop("this page has not asked for a passkey")
    passkey_log(step="request", type=request.get("type"), origin=origin, page=request.get("origin"),
                rpId=request.get("rpId") or (request.get("rp") or {}).get("id"), mediation=request.get("mediation"),
                userVerification=request.get("userVerification"), allowed=len(request.get("allow") or []),
                id=request.get("id"))
    if request.get("type") == "create":
        passkey_create(request, origin, host)
    else:
        passkey_get(request, origin, host)


# ---------------------------------------------------------------- automatic menus

def auto_fill(kind):
    """The menu for a focused login (kind "login") or sign-up ("signup")
    field. Its first line is what Enter does: on a sign-up form, or a site
    the vault has no login for, a new login with a Duck Address; else the
    page's passkeys and the site's logins come first."""
    origin, host = page()
    name = host_of(origin)
    found = logins(load())
    here = sorted((item for item in found if belongs(item, host) and (item.get("password") or item.get("user"))),
                  key=lambda item: ((item.get("name") or "").lower(), (item.get("user") or "").lower()))
    rows = []
    request = passkey_request()
    if request and request.get("type") == "get":
        try:
            rows += [("Sign in with passkey: " + passkey_label(i, p), ("passkey", (i, p, raw)))
                     for i, p, raw in passkeys_for(request, host, found)]
        except Stop:
            pass   # a request for another site's passkeys: not offered
    duck = (f"Create a login for {name} with a new Duck Address", ("duck", None))
    first = kind == "signup" or not here
    if first:
        rows.insert(0, duck)
    rows += [(label(item, True), ("fill", item)) for item in here]
    if not first:
        rows.append(duck)
    rows.append(("Show all logins", ("all", None)))
    prompt = "Sign up › " if kind == "signup" else "Login › "
    chosen = pick([text for text, _ in rows], prompt,
                  f"The logins of {name}" if here else f"{name} has no login in the vault yet")
    if chosen is None:
        return
    what, value = rows[chosen][1]
    if what == "passkey":
        sign_in(request, origin, *value)
    elif what == "duck":
        create(0)
    elif what == "all":
        fill("login")
    else:
        page_call(f'matrixFill("{b64(value.get("user") or "")}", "{b64(value.get("password") or "")}", '
                  f'"{"signup" if kind == "signup" else "login"}")')
        if kind != "signup":
            qute("mode-enter insert")


def auto_code():
    """The menu for a focused one-time code field: the site's logins that
    have a code, then setting one up (from the page's QR code)."""
    origin, host = page()
    name = host_of(origin)
    found = logins(load())
    codes = sorted((item for item in found if belongs(item, host) and item.get("totp")),
                   key=lambda item: ((item.get("name") or "").lower(), (item.get("user") or "").lower()))
    rows = [(label(item, True), ("code", item)) for item in codes]
    rows.append((f"Set up an authenticator code for {name}", ("setup", None)))
    rows.append(("Show all logins with a code", ("all", None)))
    chosen = pick([text for text, _ in rows], "One-time code › ",
                  f"The codes of {name}" if codes else f"{name} has no one-time code in the vault yet")
    if chosen is None:
        return
    what, value = rows[chosen][1]
    if what == "code":
        page_call(f'matrixType("{b64(fresh_code(value["totp"]))}", "one-time code")')
    elif what == "setup":
        authenticator()
    else:
        fill("code")


def auto_save(name):
    """A login was sent: when the vault does not have it, the menu to save it
    as a new login or into one of the site's (the one with that username
    first, whose password it changes; the old one stays in its history)."""
    if not re.fullmatch(r"[0-9a-f]{16}", name):
        raise Stop("auto-save needs the name of a sent login")
    path = os.path.join(runtime_dir(), name + ".save")
    try:
        with open(path) as f:
            sent = json.load(f)
    finally:
        if os.path.exists(path):
            os.remove(path)
    user, password = sent.get("user") or "", sent.get("password") or ""
    if not password:
        return
    origin, host = origin_of(sent.get("url") or "")
    site = host_of(origin)
    here = [item for item in logins(load()) if belongs(item, host)]

    def known(item):
        """The vault has it: this password, with this username or none."""
        return item.get("password") == password and (not user or (item.get("user") or "") in (user, ""))

    if any(known(item) for item in here):
        return
    same = [item for item in here if user and (item.get("user") or "") == user]
    others = [item for item in here if item not in same]
    rows = [(label(item, lead="Update ") + " (new password)", item) for item in same]
    rows.append((f"Save to the vault as a new login for {site}" + (f" · {user}" if user else ""), NEW))

    def changes(item):
        if user and item.get("user") and item["user"] != user:
            return f" (username becomes {user})"
        return ""

    rows += [(label(item, lead="Update ") + changes(item), item) for item in others]
    chosen = pick([text for text, _ in rows], "Save login › ",
                  "This login is not in the vault" if not same else "This password is not the one in the vault")
    if chosen is None:
        return
    target = rows[chosen][1]
    if target is NEW:
        save_login({"name": site, "user": user or None, "password": password, "urls": [origin + "/"]})
        info(f"saved the new login {site}" + (f" · {user}" if user else "") + " in the vault")
    else:
        save_login({"id": target["_id"], "user": user or None, "password": password, "urls": [origin + "/"]})
        info(f"saved the login in {label(target)}")


# ---------------------------------------------------------------- main

def run(args):
    what = args[0] if args else "login"
    if what == "sync":
        info(pull())
    elif what in ACTIONS:
        fill(what)
    elif what == "card":
        fill_card()
    elif what == "auto-card":
        fill_card(auto=True)
    elif what == "passkey":
        passkey()
    elif what == "save":
        save_start()
    elif what == "save-read" and len(args) == 3 and args[2].isdigit():
        save_read(args[1], int(args[2]))
    elif what == "create":
        create()
    elif what == "new-password":
        new_password_for_site()
    elif what == "new-username":
        page_call(f'matrixType("{b64(new_username())}", "username")')
    elif what == "authenticator":
        authenticator()
    elif what in ("auto-login", "auto-signup"):
        auto_fill(what[len("auto-"):])
    elif what == "auto-code":
        auto_code()
    elif what == "auto-passkey":
        passkey()
    elif what == "auto-save" and len(args) == 2:
        auto_save(args[1])
    else:
        raise Stop(f"unknown action {what} (login, username, password, code, card, passkey, save, create, "
                   "new-password, new-username, authenticator or sync)")


def main():
    if "QUTE_FIFO" not in os.environ:
        print(__doc__.strip(), file=sys.stderr)
        print("\nStart it from qutebrowser: :spawn --userscript matrix-bitwarden <what>", file=sys.stderr)
        return 2
    try:
        run(sys.argv[1:])
    except Stop as e:
        error(str(e))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
''
