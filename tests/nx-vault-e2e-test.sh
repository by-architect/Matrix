#!/usr/bin/env bash
# End-to-end test of nx-vault (matrix/system/nx-vault/vault-script.nix) and vault.nix (matrix/helpers/vault.nix).
#
# Runs on this machine, on 127.0.0.1 only, with throwaway accounts and items:
#   - two Vaultwardens, the version nixpkgs has, behind a test certificate: A plays mjolnir's vault, B the
#     bitwarden.com copy;
#   - items made by the Bitwarden command-line app (bw), the way a person makes them: logins with fields named
#     every which way, a block (mega1, mega2, mega-3), an SSH key, a note, a card, two items with one name, one
#     in the trash, and B's login;
# and checks what a build would get: setup from email and master password (and B set up by itself from its
# login item), the items with their common field names, the fallback to B when A is away and to the earlier
# copy when both are, a key that no longer fits, renew (a password with its history, a hex key, an SSH key, as
# bw then reads them), setup with an API key, and vault.nix reading the copy.
#
# Run directly: ./tests/nx-vault-e2e-test.sh
# (needs nix; uses ports 18221 and 18222, or VW_PORT_A and VW_PORT_B; removes what it made; never reaches a
# real vault)
set -euo pipefail
# Loading the program as a module must leave no __pycache__ beside it.
export PYTHONDONTWRITEBYTECODE=1

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORT_A="${VW_PORT_A:-18221}" PORT_B="${VW_PORT_B:-18222}"
A="https://127.0.0.1:$PORT_A" B="https://127.0.0.1:$PORT_B"
PA="correct horse battery" PB="battery staple horse"
WORK="$(mktemp -d)"
# nx-vault's program, the text of vault-script.nix, as default.nix runs it.
TOOL="$WORK/vault.py"
nix-instantiate --store dummy:// --eval --strict --raw --argstr file "$REPO/matrix/system/nx-vault/vault-script.nix" \
  -E '{ file }: import (/. + file) { }' > "$TOOL"
pids=()
cleanup() {
  [ "${#pids[@]}" -eq 0 ] || kill "${pids[@]}" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

failed=0
check() {   # check <what> <command…>: ok or FAIL
  local what="$1"
  shift
  if "$@" >> "$WORK/check.log" 2>&1; then echo "ok   $what"; else echo "FAIL $what"; failed=1; fi
}

echo "== Building Python (with cryptography and argon2), Vaultwarden, bw and openssl =="
# Each can be given instead (PY, VAULTWARDEN, BW, OPENSSL: programs already in the store).
build() { nix build --impure --no-link --print-out-paths --expr "with import <nixpkgs> {}; $1"; }
PY="${PY:-$(build 'python3.withPackages (ps: [ ps.cryptography ps.argon2-cffi ])')/bin/python3}"
VW="${VAULTWARDEN:-$(build vaultwarden)/bin/vaultwarden}"
BW="${BW:-$(build bitwarden-cli)/bin/bw}"
OPENSSL="${OPENSSL:-$(build openssl.bin)/bin/openssl}"

echo "== Starting two Vaultwardens with a test certificate =="
# bw takes https only, and Python wants a CA with its key usage set.
"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -keyout "$WORK/ca.key" -out "$WORK/ca.pem" -days 2 -subj "/CN=nx-vault test" \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
"$OPENSSL" req -newkey rsa:2048 -nodes -keyout "$WORK/server.key" -out "$WORK/server.csr" -subj "/CN=127.0.0.1" 2>/dev/null
printf 'subjectAltName=IP:127.0.0.1\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n' \
  > "$WORK/ext.cnf"
"$OPENSSL" x509 -req -in "$WORK/server.csr" -CA "$WORK/ca.pem" -CAkey "$WORK/ca.key" -CAcreateserial -out "$WORK/server.pem" \
  -days 2 -extfile "$WORK/ext.cnf" 2>/dev/null
export SSL_CERT_FILE="$WORK/ca.pem" NO_PROXY=127.0.0.1 no_proxy=127.0.0.1
declare -A pid
start() {   # start <A|B> <port>
  mkdir -p "$WORK/vw$1"
  DATA_FOLDER="$WORK/vw$1" ROCKET_ADDRESS=127.0.0.1 ROCKET_PORT="$2" DOMAIN="https://127.0.0.1:$2" \
    ROCKET_TLS="{certs=\"$WORK/server.pem\",key=\"$WORK/server.key\"}" WEB_VAULT_ENABLED=false SIGNUPS_ALLOWED=true \
    LOGIN_RATELIMIT_MAX_BURST=1000 LOGIN_RATELIMIT_SECONDS=1 "$VW" >> "$WORK/vw$1.log" 2>&1 &
  pid[$1]=$!
  pids+=("$!")
  for _ in $(seq 60); do
    "$PY" -c "import urllib.request; urllib.request.urlopen('https://127.0.0.1:$2/alive', timeout=2)" 2>/dev/null && return 0
    sleep 0.5
  done
  echo "Vaultwarden $1 did not start (log: $WORK/vw$1.log)" >&2
  exit 1
}
start A "$PORT_A"
start B "$PORT_B"

echo "== Two accounts, made as a Bitwarden app makes them =="
"$PY" - "$TOOL" "$A" "$PA" "$B" "$PB" <<'EOF'
import importlib.util, json, os, sys, urllib.request
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa
spec = importlib.util.spec_from_file_location("vault", sys.argv[1])
v = importlib.util.module_from_spec(spec); spec.loader.exec_module(v)
for url, password in ((sys.argv[2], sys.argv[3]), (sys.argv[4], sys.argv[5])):
    email = "test@example.org"
    status, token = v.request("POST", url + "/identity/accounts/register/send-verification-email",
                              json_body={"email": email, "name": "test"})
    assert status == 200 and isinstance(token, str), (status, token)
    master = v.master_key(password, email, (0, 600000, 0, 0))
    user_key = v.SymKey(os.urandom(64))
    pair = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    public = pair.public_key().public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
    private = pair.private_bytes(serialization.Encoding.DER, serialization.PrivateFormat.PKCS8, serialization.NoEncryption())
    status, answer = v.request("POST", url + "/identity/accounts/register/finish", json_body={
        "email": email, "emailVerificationToken": token, "kdf": 0, "kdfIterations": 600000,
        "masterPasswordHash": v.password_hash(master, password), "key": v.encrypt(user_key.raw, v.stretch(master)),
        "keys": {"publicKey": v.b64(public), "encryptedPrivateKey": v.encrypt(private, user_key)}})
    assert status == 200, (status, answer)
EOF

echo "== Items, made with bw =="
bwin() {   # bwin <A|B> <bw args…>: bw on that account (it takes no proxy, and talks to 127.0.0.1 straight)
  local side="$1" password="$PA"
  shift
  [ "$side" = B ] && password="$PB"
  env -u HTTPS_PROXY -u https_proxy -u HTTP_PROXY -u http_proxy -u ALL_PROXY -u all_proxy \
    BITWARDENCLI_APPDATA_DIR="$WORK/bw$side" NODE_NO_WARNINGS=1 BW_NOINTERACTION=true NODE_EXTRA_CA_CERTS="$WORK/ca.pem" \
    BW_PASSWORD="$password" BW_SESSION="$(cat "$WORK/session$side" 2>/dev/null || true)" "$BW" "$@" 2>>"$WORK/bw.log"
}
for side in A B; do
  url="$A"; [ "$side" = B ] && url="$B"
  bwin "$side" config server "$url" > /dev/null
  bwin "$side" login test@example.org --passwordenv BW_PASSWORD > /dev/null
  bwin "$side" unlock --passwordenv BW_PASSWORD --raw > "$WORK/session$side"
done
encode() { "$PY" -c 'import base64, sys; print(base64.b64encode(sys.stdin.read().encode()).decode())'; }
make() {   # make <A|B> <item JSON>: prints the new item's id
  bwin "$1" create item "$(printf '%s' "$2" | encode)" | "$PY" -c 'import json, sys; print(json.load(sys.stdin)["id"])'
}
folder="$(bwin A create folder "$(printf '{"name":"Matrix"}' | encode)" | "$PY" -c 'import json, sys; print(json.load(sys.stdin)["id"])')"
ssh_key="$("$PY" -c '
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("vault", sys.argv[1]); v = importlib.util.module_from_spec(spec); spec.loader.exec_module(v)
k = v.make_value("ed25519"); print(json.dumps({"privateKey": k["key"], "publicKey": k["pub"], "keyFingerprint": k["fingerprint"]}))' "$TOOL")"
{
  make A '{"type":1,"name":"mega1","folderId":"'"$folder"'","login":{"username":"m1@example.org","password":"p1","uris":[{"uri":"https://mega.nz"}]},"fields":[{"name":"Expires","value":"01.02.2027","type":0},{"name":"API Key","value":"k1","type":1},{"name":"Port","value":"8080","type":0},{"name":"Login name","value":null,"type":3,"linkedId":100},{"name":"enabled","value":"true","type":2},{"name":"Recovery code","value":"rc1","type":1}]}'
  make A '{"type":1,"name":"mega2","login":{"username":"m2@example.org","password":"p2"},"fields":[{"name":"generate","value":"password:24","type":0},{"name":"expire","value":"'"$(date -d '+5 days' +%F)"'","type":0}]}'
  make A '{"type":1,"name":"mega-3","login":{"username":"m3@example.org","password":"p3"}}'
  make A '{"type":1,"name":"gmail","login":{"username":"g@example.org","password":"gp"},"fields":[{"name":"App password","value":"apppw","type":1},{"name":"Token","value":"tok","type":1}]}'
  make A '{"type":2,"name":"synapse-macaroon","secureNote":{"type":0},"notes":"rotate yearly","fields":[{"name":"key","value":"oldkey","type":1},{"name":"expire","value":"'"$(date -d '+10 days' +%F)"'","type":0},{"name":"generate","value":"hex:64","type":0}]}'
  make A '{"type":5,"name":"ssh-main","folderId":"'"$folder"'","sshKey":'"$ssh_key"',"fields":[{"name":"generate","value":"ed25519","type":0}]}'
  make A '{"type":3,"name":"visa","card":{"cardholderName":"T","brand":"Visa","number":"4111111111111111","expMonth":"3","expYear":"2027","code":"123"}}'
  make A '{"type":1,"name":"dup","login":{"username":"d1","password":"x"}}'
  make A '{"type":1,"name":"dup","login":{"username":"d2","password":"y"}}'
  make A '{"type":1,"name":"bitwarden copy","login":{"username":"test@example.org","password":"'"$PB"'","uris":[{"uri":"'"$B"'/#/login"}]}}'
  make A '{"type":1,"name":"tailscale","fields":[{"name":"key","value":"tskey-auth-abc","type":1},{"name":"expiry","value":"'"$(date -d '+90 days' +%F)"'","type":0},{"name":"renew","value":"https://login.tailscale.com/admin/settings/keys","type":0}]}'
  make A '{"type":1,"name":"192.168.0.1","login":{"username":"admin","password":"router"}}'
  make A '{"type":1,"name":"192.168.0.2","login":{"username":"admin","password":"router2"}}'
  make A '{"type":1,"name":"speechify2","login":{"username":"s","password":"s"}}'
  make B '{"type":1,"name":"mega1","login":{"username":"m1@example.org","password":"p1-from-B"}}'
} > /dev/null
bwin A delete item "$(make A '{"type":1,"name":"old-thing","login":{"username":"o","password":"o"}}')" > /dev/null

export MATRIX_VAULT_ACCESS="$WORK/state/access.json" MATRIX_VAULT_FILE="$WORK/state/vault.json" \
  MATRIX_VAULT_SERVERS="$WORK/state/servers.json"
mkdir -p "$WORK/state"
printf '{"servers": ["%s", "%s"]}\n' "$A" "$B" > "$MATRIX_VAULT_SERVERS"
nxv() { "$PY" -I "$TOOL" "$@" < /dev/null; }
copy() { "$PY" -c "import json, sys; c = json.load(open('$MATRIX_VAULT_FILE')); sys.exit(0 if ($1) else 1)"; }
fails_with() {   # fails_with <text> <nx-vault args…>: it fails, and says text
  local text="$1"
  shift
  ! nxv "$@" > "$WORK/out" 2>&1 && grep -q "$text" "$WORK/out"
}

echo "== Checks =="
check "pull with no access and no terminal says to set it up" fails_with "nx-vault setup once" pull
check "a wrong master password is refused" bash -c "if NX_VAULT_SERVER='$A' NX_VAULT_EMAIL=test@example.org \
  NX_VAULT_PASSWORD=wrong '$PY' -I '$TOOL' setup < /dev/null > '$WORK/out1' 2>&1; then exit 1; fi; grep -q 'refused the login' '$WORK/out1'"
check "setup from email and master password" env NX_VAULT_SERVER="$A" NX_VAULT_EMAIL=Test@Example.org \
  NX_VAULT_PASSWORD="$PA" "$PY" -I "$TOOL" setup
check "B is set up by itself from its login item" "$PY" -c "
import json; a = json.load(open('$MATRIX_VAULT_ACCESS')); assert [s['url'] for s in a['servers']] == ['$A', '$B']"
check "access.json and vault.json are their owner's only" test "$(stat -c %a "$MATRIX_VAULT_ACCESS" "$MATRIX_VAULT_FILE" | sort -u)" = 600
check "common names: API Key is key, Port a number, Expires a date" copy \
  "c['items']['mega1']['key'] == 'k1' and c['items']['mega1']['port'] == 8080 and c['items']['mega1']['expire'] == '2027-02-01'"
check "own names in camelCase, a linked field, a boolean, the folder, mail from user" copy \
  "c['items']['mega1']['recoveryCode'] == 'rc1' and c['items']['mega1']['loginName'] == 'm1@example.org' and c['items']['mega1']['enabled'] is True and c['items']['mega1']['folder'] == 'Matrix' and c['items']['mega1']['mail'] == 'm1@example.org'"
check "App password is key; Token keeps its own name" copy "c['items']['gmail']['key'] == 'apppw' and c['items']['gmail']['token'] == 'tok'"
check "an SSH key item: key, pub, fingerprint" copy "c['items']['ssh-main']['pub'].startswith('ssh-ed25519') and 'OPENSSH PRIVATE' in c['items']['ssh-main']['key']"
check "expiry renamed, renew is generate, a card's month" copy \
  "c['items']['tailscale']['generate'].startswith('https://') and c['items']['visa']['expire'] == '2027-03-31'"
check "a card's own fields" copy \
  "[c['items']['visa'][k] for k in ('cardholder', 'brand', 'number', 'expMonth', 'expYear', 'code')] == ['T', 'Visa', '4111111111111111', '3', '2027', '123']"
check "the block mega, in order" copy "[i['name'] for i in c['blocks']['mega']] == ['mega1', 'mega2', 'mega-3']"
check "items with one name are a block, in the order of their user" copy "[i['user'] for i in c['blocks']['dup']] == ['d1', 'd2']"
check "no block from addresses or one numbered item" copy "set(c['blocks']) == {'mega', 'dup'}"
check "one of several items by its user" copy "c['items']['dup/d2']['password'] == 'y' and 'dup/d1' in c['items']"
check "two items with one name, and the trash left out" copy "c['items']['dup'].get('_duplicates') == 2 and 'old-thing' not in c['items'] and c['left']['trash'] == 1"
check "list prints no secret" bash -c "! $PY -I $TOOL list | grep -qE 'p1|k1|apppw|oldkey|tskey|4111111111111111'"

kill "${pid[A]}"; wait "${pid[A]}" 2>/dev/null || true
check "A away: the copy comes from B" bash -c "$PY -I $TOOL pull < /dev/null && $PY -c \"import json; c = json.load(open('$MATRIX_VAULT_FILE')); assert c['server'] == '$B' and c['items']['mega1']['password'] == 'p1-from-B'\""
kill "${pid[B]}"; wait "${pid[B]}" 2>/dev/null || true
check "both away: the earlier copy is used" bash -c "$PY -I $TOOL pull < /dev/null 2>&1 | grep -q 'uses the copy fetched'"
check "renew refuses while A is away" fails_with "does not answer" renew mega2
start A "$PORT_A"
start B "$PORT_B"
check "A back" bash -c "$PY -I $TOOL pull < /dev/null && $PY -c \"import json; assert json.load(open('$MATRIX_VAULT_FILE'))['server'] == '$A'\""

check "renew what is due (mega2, synapse-macaroon)" env NX_VAULT_YES=1 NX_VAULT_NEW_EXPIRE=never "$PY" -I "$TOOL" renew
check "renew ssh-main by name" env NX_VAULT_YES=1 NX_VAULT_NEW_EXPIRE=2030-01-01 "$PY" -I "$TOOL" renew ssh-main
bwin A sync > /dev/null
for name in mega2 synapse-macaroon ssh-main; do bwin A get item "$name" > "$WORK/bw-$name.json"; done
check "bw reads the renewed password, with the old one in its history" "$PY" -c "
import json; c = json.load(open('$MATRIX_VAULT_FILE'))['items']; i = json.load(open('$WORK/bw-mega2.json'))
assert i['login']['password'] == c['mega2']['password'] and len(c['mega2']['password']) == 24
assert [h['password'] for h in i['passwordHistory']] == ['p2'] and c['mega2']['expire'] == 'never'"
check "bw reads the renewed hex key" "$PY" -c "
import json; c = json.load(open('$MATRIX_VAULT_FILE'))['items']; i = json.load(open('$WORK/bw-synapse-macaroon.json'))
f = {x['name']: x['value'] for x in i['fields']}; assert f['key'] == c['synapse-macaroon']['key'] and len(f['key']) == 64"
check "bw reads the renewed SSH key" "$PY" -c "
import json; c = json.load(open('$MATRIX_VAULT_FILE'))['items']; i = json.load(open('$WORK/bw-ssh-main.json'))
assert i['sshKey']['publicKey'] == c['ssh-main']['pub'] and i['sshKey']['keyFingerprint'] == c['ssh-main']['fingerprint']
assert c['ssh-main']['expire'] == '2030-01-01'"

client="$("$PY" -c "import json; print([s for s in json.load(open('$MATRIX_VAULT_ACCESS'))['servers'] if s['url'] == '$B'][0]['clientId'])")"
secret="$("$PY" -c "import json; print([s for s in json.load(open('$MATRIX_VAULT_ACCESS'))['servers'] if s['url'] == '$B'][0]['clientSecret'])")"
check "setup with an API key" env MATRIX_VAULT_ACCESS="$WORK/state/access2.json" MATRIX_VAULT_FILE="$WORK/state/vault2.json" \
  NX_VAULT_EMAIL=test@example.org NX_VAULT_PASSWORD="$PB" NX_VAULT_CLIENT_ID="$client" NX_VAULT_CLIENT_SECRET="$secret" \
  "$PY" -I "$TOOL" setup --api-key "$B"
"$PY" -c "
import base64, json, os; a = json.load(open('$MATRIX_VAULT_ACCESS'))
for s in a['servers']: s['userKey'] = base64.b64encode(os.urandom(64)).decode()
json.dump(a, open('$WORK/state/access3.json', 'w'))"
check "a key that no longer fits says to set it up again" bash -c "if MATRIX_VAULT_ACCESS='$WORK/state/access3.json' \
  MATRIX_VAULT_FILE='$WORK/state/vault3.json' '$PY' -I '$TOOL' pull < /dev/null > '$WORK/out3' 2>&1; then exit 1; fi
  grep -q 'Set it up again' '$WORK/out3'"

echo "== New items, made by nx-vault =="
"$PY" - "$TOOL" > "$WORK/made.log" 2>&1 <<'PY' || true
import importlib.util, sys
spec = importlib.util.spec_from_file_location("vault", sys.argv[1]); v = importlib.util.module_from_spec(spec); spec.loader.exec_module(v)
access = v.read_json(v.ACCESS_FILE, {}); server, entry = v.order(access)[0]
_, _, token, user_key = v.fetch(server, entry, v.Device(access))
folder = v.folder_id(server, entry, token, user_key, "Matrix-test")
assert v.folder_id(server, entry, token, user_key, "Matrix-test") == folder   # found again, not made twice
k = v.make_value("ed25519")
v.create_item(server, entry, token, user_key, {"name": "made-login", "kind": "login", "user": "bot", "password": "pw1",
              "fields": [("expire", "never", False), ("db", "synapse", False)]}, folder)
v.create_item(server, entry, token, user_key, {"name": "made-note", "kind": "note", "fields": [("key", "s3cret", True),
              ("expire", "2030-01-01", False), ("generate", "hex:64", False), ("cert", "line1\nline2", False)]}, folder)
v.create_item(server, entry, token, user_key, {"name": "made-ssh", "kind": "ssh", "key": k["key"], "pub": k["pub"]}, folder)
# A value longer than one field holds: split over fields big#1, big#2, …
v.create_item(server, entry, token, user_key, {"name": "made-long", "kind": "note", "fields": [("big", "Ab" * 30000 + "ğ", True),
              ("imap port", "993", False), ("imap ssl", True, False)]}, folder)
print("made")
PY
"$PY" -I "$TOOL" pull < /dev/null > /dev/null 2>&1
check "new items: a login, a note with fields, an SSH key, in their folder" copy \
  "c['items']['made-login']['user'] == 'bot' and c['items']['made-login']['password'] == 'pw1' and c['items']['made-login']['db'] == 'synapse' and c['items']['made-login']['folder'] == 'Matrix-test' and c['items']['made-note']['key'] == 's3cret' and c['items']['made-note']['generate'] == 'hex:64' and c['items']['made-note']['cert'] == 'line1\nline2' and c['items']['made-ssh']['pub'].startswith('ssh-ed25519')"
check "a long value comes back whole; a port is a number, a boolean a boolean" copy \
  "c['items']['made-long']['big'] == 'Ab' * 30000 + 'ğ' and c['items']['made-long']['imapPort'] == 993 and c['items']['made-long']['imapSsl'] is True and c['version'] >= 3"
bwin A sync > /dev/null
bwin A get item made-ssh > "$WORK/bw-made-ssh.json"
check "bw reads the new SSH key item" "$PY" -c "
import json; i = json.load(open('$WORK/bw-made-ssh.json')); assert i['sshKey']['keyFingerprint'].startswith('SHA256:') and i['sshKey']['publicKey'].startswith('ssh-ed25519')"

echo "== Logins saved by nx-vault login, with a passkey; the master password checked =="
# A passkey the way a Bitwarden app makes one: a P-256 key in PKCS#8, base64url.
"$PY" - "$WORK" <<'PY'
import base64, json, sys, uuid
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec
b64url = lambda b: base64.urlsafe_b64encode(b).decode().rstrip("=")
key = ec.generate_private_key(ec.SECP256R1()).private_bytes(
    serialization.Encoding.DER, serialization.PrivateFormat.PKCS8, serialization.NoEncryption())
passkey = {"credentialId": str(uuid.uuid4()), "keyType": "public-key", "keyAlgorithm": "ECDSA", "keyCurve": "P-256",
           "keyValue": b64url(key), "rpId": "saved.example", "rpName": "Saved", "userHandle": b64url(b"user-1"),
           "userName": "u@example.org", "userDisplayName": "U", "counter": "0", "discoverable": "true"}
json.dump({"name": "saved.example", "user": "u@example.org", "password": "pw-1", "urls": ["https://saved.example/"],
           "totp": "JBSWY3DPEHPK3PXP", "passkey": passkey}, open(sys.argv[1] + "/login1.json", "w"))
json.dump(passkey, open(sys.argv[1] + "/passkey.json", "w"))
PY
saved_id="$("$PY" -I "$TOOL" login < "$WORK/login1.json" 2> "$WORK/login1.err" | "$PY" -c "import json, sys; print(json.load(sys.stdin)['id'])")" || true
check "login: a new login, with its id printed and in the copy" copy \
  "c['items']['saved.example']['_id'] == '$saved_id' and c['items']['saved.example']['password'] == 'pw-1' and c['items']['saved.example']['totp'] == 'JBSWY3DPEHPK3PXP' and c['items']['saved.example']['urls'] == ['https://saved.example/']"
check "login: its passkey comes back opened, value for value" "$PY" -c "
import json; c = json.load(open('$MATRIX_VAULT_FILE'))['items']['saved.example']; p = json.load(open('$WORK/passkey.json'))
got = c['passkeys'][0]; assert all(got[k] == v for k, v in p.items()) and got.get('creationDate')"
printf '{"id": "%s", "password": "pw-2", "urls": ["https://saved.example/", "https://login.saved.example/"]}' "$saved_id" > "$WORK/login2.json"
check "login: a change by id" bash -c "'$PY' -I '$TOOL' login < '$WORK/login2.json' > /dev/null 2>&1"
check "login: new password, one address added, the passkey and code kept" copy \
  "c['items']['saved.example']['password'] == 'pw-2' and c['items']['saved.example']['urls'] == ['https://saved.example/', 'https://login.saved.example/'] and c['items']['saved.example']['passkeys'][0]['rpId'] == 'saved.example' and c['items']['saved.example']['totp'] == 'JBSWY3DPEHPK3PXP'"
bwin A sync > /dev/null
bwin A get item "$saved_id" > "$WORK/bw-saved.json"
check "bw reads the login: the old password in its history, the code, the passkey" "$PY" -c "
import json; i = json.load(open('$WORK/bw-saved.json')); p = json.load(open('$WORK/passkey.json'))
assert i['login']['password'] == 'pw-2' and [h['password'] for h in i['passwordHistory']] == ['pw-1']
assert i['login']['totp'] == 'JBSWY3DPEHPK3PXP'
f = i['login']['fido2Credentials'][0]; assert f['credentialId'] == p['credentialId'] and f['keyValue'] == p['keyValue'] and f['rpId'] == 'saved.example' and f['userName'] == 'u@example.org'"
printf '{"id": "no-such-item", "password": "x"}' > "$WORK/login3.json"
check "login: a change of an item that is not there is refused" bash -c "if '$PY' -I '$TOOL' login < '$WORK/login3.json' > '$WORK/out5' 2>&1; then exit 1; fi; grep -q 'has no item' '$WORK/out5'"
check "list prints no item id" bash -c "! $PY -I $TOOL list | grep -q '$saved_id'"
check "check-password: the right master password" bash -c "printf '%s' '$PA' | '$PY' -I '$TOOL' check-password"
check "check-password: a wrong one is refused" bash -c "if printf 'wrong' | '$PY' -I '$TOOL' check-password > '$WORK/out4' 2>&1; then exit 1; fi; grep -q 'is wrong' '$WORK/out4'"
check "check-password --from-vault: the password of the vault's own login item, checked at that vault" bash -c "'$PY' -I '$TOOL' check-password --from-vault < /dev/null"

echo "== Renaming existing Matrix items in place =="
wifi_id="$(make A '{"type":2,"name":"wifi","folderId":"'"$folder"'","secureNote":{"type":0},"notes":"keep this","favorite":true,"fields":[{"name":"networks","value":"{}","type":1}]}')"
login_id="$(make A '{"type":1,"name":"login-mjolnir","folderId":"'"$folder"'","login":{"username":"sample","password":"test","uris":[{"uri":"https://example.org"}]}}')"
make A '{"type":2,"name":"matrix-host-mjolnir","folderId":"'"$folder"'","secureNote":{"type":0},"fields":[{"name":"ip","value":"192.0.2.1","type":0}]}' > /dev/null
make A '{"type":1,"name":"matrix-aimodels","folderId":"'"$folder"'","login":{"username":"bot","password":"botpw"},"fields":[{"name":"generate","value":"hex:64","type":0}]}' > /dev/null
make A '{"type":1,"name":"gitlab.com","login":{"username":"me","password":"sitepw"},"fields":[{"name":"API key","value":"glkey","type":1},{"name":"Expires","value":"2027-09-26","type":0}]}' > /dev/null
preview="$(nxv organize --plan-id)"
check "preview offers an approval code" test -n "$preview"
check "a different preview cannot run" fails_with "preview has changed" organize --apply expired
check "rename the note, login and SSH key and verify them" nxv organize --apply "$preview"
check "the local copy has the new name only" copy \
  "'wifi' not in c['items'] and c['items']['config-wifi']['_id'] == '$wifi_id'"
second="$(nxv organize --plan-id)"
check "nothing to do on the second run" test -z "$second"
bwin A sync >/dev/null
bwin A get item "$wifi_id" > "$WORK/bw-renamed.json"
bwin A get item host-mjolnir > "$WORK/bw-host.json"
bwin A get item server-synapse-bridge-aimodels > "$WORK/bw-bot.json"
bwin A get item key-gitlab > "$WORK/bw-key.json"
bwin A get item gitlab.com > "$WORK/bw-site.json"
bwin A list items --trash > "$WORK/bw-trash.json"
check "bw sees the machine's login in its host item, and the old login in the trash" "$PY" -c "
import json; i = json.load(open('$WORK/bw-host.json')); f = {x['name']: x['value'] for x in i['fields']}
assert f['user'] == 'sample' and f['password'] == 'test' and f['ip'] == '192.0.2.1'
assert '$login_id' in [t['id'] for t in json.load(open('$WORK/bw-trash.json'))]"
check "bw sees the bot's secret as its key, with an expiry" "$PY" -c "
import json; i = json.load(open('$WORK/bw-bot.json')); f = {x['name']: x['value'] for x in i['fields']}
assert f['key'] == 'botpw' and f['expiry'] == 'unknown' and f['generate'] == 'hex:64' and not i['login'].get('password')"
check "bw sees the website's API key in an item of its own" "$PY" -c "
import json; k = json.load(open('$WORK/bw-key.json')); s = json.load(open('$WORK/bw-site.json'))
f = {x['name']: x['value'] for x in k['fields']}
assert f['key'] == 'glkey' and f['expiry'] == '2027-09-26' and k['folderId'] == '$folder'
assert s['login']['password'] == 'sitepw' and 'API key' not in [x['name'] for x in s['fields']]"
check "bw sees the same note, folder, favorite and hidden field under the new name" "$PY" -c "
import json; i = json.load(open('$WORK/bw-renamed.json'))
assert i['name'] == 'config-wifi' and i['folderId'] == '$folder' and i['favorite']
assert i['notes'] == 'keep this' and i['fields'][0]['value'] == '{}' and i['fields'][0]['type'] == 1"

echo "== vault.nix reads the copy =="
helper="$REPO/matrix/helpers/vault.nix"
nixeval() { nix-instantiate --store dummy:// --eval --strict --json -E "$1" 2>&1; }
check "vault.<item>.<field>, a block, the expiry list" test "$(nixeval "let v = import $helper { }; in [ v.mega1.password v.mega1.port (map (i: i.name) v.blocks.mega) (builtins.length v.expiries > 0) ]")" \
  = "[\"p1\",8080,[\"mega1\",\"mega2\",\"mega-3\"],true]"
check "a missing field falls back with or" test "$(nixeval "(import $helper { }).gmail.port or 993")" = 993
check "two items with one name stop only where read" bash -c "nix-instantiate --store dummy:// --eval --strict -E '(import $helper { }).dup.user' 2>&1 | grep -q 'take them all as vault.blocks'"
check "no copy: the build stops and says why" bash -c "MATRIX_VAULT_FILE=/nonexistent nix-instantiate --store dummy:// --eval --strict -E '(import $helper { }).mega1.user' 2>&1 | grep -q 'nx-vault pull'"
check "no copy, optional: no items" test "$(MATRIX_VAULT_FILE=/nonexistent nixeval "(import $helper { optional = true; }).expiries")" = "[]"

if [ "$failed" = 1 ]; then
  echo "Some checks failed; their output:"
  cat "$WORK/check.log"
  exit 1
fi
echo "All checks passed."
