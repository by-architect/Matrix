#!/usr/bin/env bash
# End-to-end test of the SMS bridge (modules/server/synapse/sms.nix, sms_bridge.py) and its phone half
# (modules/android/services/sms-bridge, sms_phone.py).
#
# Runs on this machine, on 127.0.0.1 only:
#   - a throwaway Synapse in Docker, the version the synapse module pins, with the bridge registered;
#   - the bridge, as its service runs it;
#   - the phone script, against an SMS database of its own (the layout of Android's), with stand-ins for
#     Android's `cmd` (which app holds the SMS role, and its RESPOND_VIA_MESSAGE service) and `am
#     startservice` to that service: it writes the row the SMS app would (sent, or failed), or refuses, as
#     Android does when the app cannot be started.
# and checks through Synapse's client API what a person would see: a room per conversation with the text and
# its time, nothing of the phone's history, replies going out once and not echoed back, texts typed on the
# phone, the KDE Connect bridge's rooms taken over, a conversation started by inviting @sms_<number>, the
# notices for what could not be sent, texts waiting for a phone that was away and for a bridge that
# restarted, and the phones' key.
#
# Run directly: ./tests/sms-bridge-e2e-test.sh
# (needs nix and docker; uses ports 18008 and 18090, or HS_PORT and BRIDGE_PORT; removes what it made)
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export REPO
export HS_PORT="${HS_PORT:-18008}" BRIDGE_PORT="${BRIDGE_PORT:-18090}"
NAME="sms-bridge-test-$$"
WORK="$(mktemp -d)"
export WORK

cleanup() {
  docker rm -f "$NAME" > /dev/null 2>&1 || true
  docker volume rm "$NAME" > /dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

for port in "$HS_PORT" "$BRIDGE_PORT"; do
  if ss -ltn | grep -q ":$port\b"; then
    echo "port $port is in use: set HS_PORT / BRIDGE_PORT" >&2
    exit 1
  fi
done

echo "== Building the bridge's Python and the shared Matrix client =="
PY="$(nix build --impure --no-link --print-out-paths --expr \
  '(import <nixpkgs> {}).python3.withPackages (ps: [ ps.aiohttp ])')/bin/python3"
MATRIX_CLIENT="$(nix build --impure --no-link --print-out-paths --expr \
  "import $REPO/modules/server/synapse/matrix-client-lib.nix { pkgs = import <nixpkgs> {}; }")"
export MATRIX_CLIENT

echo "== Starting a throwaway Synapse =="
IMAGE="$(grep -o 'matrixdotorg/synapse:v[0-9.]*' "$REPO/modules/server/synapse/default.nix" | head -1)"
head -c 32 /dev/urandom | sha256sum | cut -c1-64 > "$WORK/as_token"
head -c 32 /dev/urandom | sha256sum | cut -c1-64 > "$WORK/hs_token"
cat > "$WORK/registration.yaml" <<EOF
{"id": "sms-e2e", "url": "http://127.0.0.1:$BRIDGE_PORT", "as_token": "$(cat "$WORK/as_token")",
 "hs_token": "$(cat "$WORK/hs_token")", "sender_localpart": "sms_bot", "rate_limited": false,
 "protocols": ["sms"], "namespaces": {"users": [{"exclusive": true, "regex": "@sms_.*:test\\\\.local"}],
 "aliases": [], "rooms": []}}
EOF
docker volume create "$NAME" > /dev/null
docker run --rm -v "$NAME:/data" -e SYNAPSE_SERVER_NAME=test.local -e SYNAPSE_REPORT_STATS=no \
  "$IMAGE" generate > /dev/null
# Its own port on 127.0.0.1, the bridge registered, and no rate limits on the test's logins and messages.
docker run --rm -i -v "$NAME:/data" --entrypoint sh "$IMAGE" -c "
  cat > /data/sms-registration.yaml && chmod 644 /data/sms-registration.yaml
  sed -i \"s/^  - port: 8008/  - port: $HS_PORT\n    bind_addresses: ['127.0.0.1']/\" /data/homeserver.yaml
  printf '\napp_service_config_files: [/data/sms-registration.yaml]\n' >> /data/homeserver.yaml
  printf 'rc_login:\n  address: {per_second: 1000, burst_count: 1000}\n  account: {per_second: 1000, burst_count: 1000}\n  failed_attempts: {per_second: 1000, burst_count: 1000}\nrc_message: {per_second: 1000, burst_count: 1000}\n' >> /data/homeserver.yaml
" < "$WORK/registration.yaml"
# No container log: Docker hands it to the journal, where every line of Synapse's (INFO, on stderr)
# would stand among the host's errors (journalctl -p err).
docker run -d --name "$NAME" --network host --log-driver none -v "$NAME:/data" "$IMAGE" > /dev/null
for _ in $(seq 60); do
  curl -sf "http://127.0.0.1:$HS_PORT/_matrix/client/versions" > /dev/null && break
  sleep 1
done
for user in you watcher; do
  docker exec "$NAME" register_new_matrix_user -u "$user" -p "testpass-$user" \
    "$([ "$user" = you ] && echo -a || echo --no-admin)" -c /data/homeserver.yaml \
    "http://localhost:$HS_PORT" > /dev/null
done

# Stand-ins for Android's `cmd` and `am`: an SMS app that sends what it is asked to, and writes the row
# Android's SMS app would (FAKE_AM_MODE_FILE: "ok", "fail" for a text the network refused, "refuse" for an
# app Android would not start).
cat > "$WORK/fake_cmd.py" <<'END_OF_FAKE_CMD'
import sys
args = sys.argv[1:]
if args[:2] == ["role", "get-role-holders"]:
    print("com.example.sms")
elif args[:2] == ["package", "query-services"] and "android.intent.action.RESPOND_VIA_MESSAGE" in args:
    print("com.example.sms/.NoConfirmationSmsSendService")
END_OF_FAKE_CMD
cat > "$WORK/fake_am.py" <<'END_OF_FAKE_AM'
import json, os, sqlite3, sys, time
args = sys.argv[1:]
def after(flag, name=None):
    for i, arg in enumerate(args):
        if arg == flag and (name is None or args[i + 1] == name):
            return args[i + (2 if name else 1)]
mode_file = os.environ["FAKE_AM_MODE_FILE"]
mode = open(mode_file).read().strip() if os.path.exists(mode_file) else "ok"
if mode == "refuse":
    print("Error: Not allowed to start service Intent { … }: app is in background")
    sys.exit(255)
number, text = after("-d").removeprefix("smsto:"), after("--es", "android.intent.extra.TEXT")
with open(os.environ["FAKE_AM_LOG"], "a") as fh:
    fh.write(json.dumps({"number": number, "text": text, "args": args}) + "\n")
con = sqlite3.connect(os.environ["FAKE_DB"])
con.execute("INSERT INTO sms (thread_id, address, date, type, body, sub_id) VALUES (9, ?, ?, ?, ?, 1)",
            (number, int(time.time() * 1000), 5 if mode == "fail" else 2, text))
con.commit(); con.close()
print("Starting service: Intent { act=android.intent.action.RESPOND_VIA_MESSAGE }")
END_OF_FAKE_AM
for tool in am cmd; do
  printf '#!/bin/sh\nexec %s -I %s "$@"\n' "$PY" "$WORK/fake_$tool.py" > "$WORK/fake_$tool.sh"
  chmod +x "$WORK/fake_$tool.sh"
done

cat > "$WORK/drive.py" <<'END_OF_CHECKS'
"""The checks of tests/sms-bridge-e2e-test.sh, which sets everything up."""
import json, os, sqlite3, subprocess, sys, time, urllib.parse, urllib.request

E = os.environ["WORK"]
REPO = os.environ["REPO"]
PY = sys.argv[1]            # python with aiohttp (bridge)
HS = f"http://127.0.0.1:{os.environ['HS_PORT']}"
BRIDGE = f"http://127.0.0.1:{os.environ['BRIDGE_PORT']}"
AS_TOKEN, HS_TOKEN = open(f"{E}/as_token").read().strip(), open(f"{E}/hs_token").read().strip()
DB = f"{E}/fake.db"
results = []


def check(desc, ok, detail=""):
    results.append(bool(ok))
    print(("  ok: " if ok else "  FAIL: ") + desc + ("" if ok else f" ({detail})"), flush=True)


def api(method, path, token=None, body=None, base=HS):
    req = urllib.request.Request(base + path, method=method,
                                 data=None if body is None else json.dumps(body).encode())
    req.add_header("Content-Type", "application/json")
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        return {"error": e.code, "body": e.read().decode()}


def wait(fn, timeout=25):
    end = time.time() + timeout
    while time.time() < end:
        value = fn()
        if value:
            return value
        time.sleep(0.5)
    return None


SYNC = {}


def invites(token):
    state = SYNC.setdefault(token, {"since": None, "invites": {}})
    path = "/_matrix/client/v3/sync?timeout=0" + (f"&since={state['since']}" if state["since"] else "")
    sync = api("GET", path, token)
    state["since"] = sync.get("next_batch", state["since"])
    for room_id, room in sync.get("rooms", {}).get("invite", {}).items():
        name = next((ev["content"].get("name") for ev in room["invite_state"]["events"]
                     if ev["type"] == "m.room.name"), None)
        state["invites"][name] = room_id
    return dict(state["invites"])


def q(room):
    return urllib.parse.quote(room)


def messages(token, room_id):
    r = api("GET", f"/_matrix/client/v3/rooms/{q(room_id)}/messages?dir=b&limit=40", token)
    return [(e["sender"], e["content"].get("msgtype"), e["content"].get("body"), e.get("origin_server_ts"))
            for e in reversed(r.get("chunk", [])) if e["type"] == "m.room.message"]


def bodies(token, room_id):
    return [(s, t, b) for s, t, b, _ in messages(token, room_id)]


def members(token, room_id):
    r = api("GET", f"/_matrix/client/v3/rooms/{q(room_id)}/members", token)
    return {e["state_key"]: e["content"]["membership"] for e in r.get("chunk", [])}


def send(token, room_id, body, txn, **extra):
    return api("PUT", f"/_matrix/client/v3/rooms/{q(room_id)}/send/m.room.message/{txn}", token,
               {"msgtype": "m.text", "body": body, **extra})


def sms(address, body, kind=1, date=None):
    con = sqlite3.connect(DB)
    con.execute("INSERT INTO sms (thread_id, address, date, type, body, sub_id) VALUES (1, ?, ?, ?, ?, 1)",
                (address, date or int(time.time() * 1000), kind, body))
    con.commit(); con.close()


def am_log():
    try:
        return [json.loads(l) for l in open(f"{E}/am.log")]
    except OSError:
        return []


def login(user):
    return api("POST", "/_matrix/client/v3/login", body={
        "type": "m.login.password", "identifier": {"type": "m.id.user", "user": user},
        "password": f"testpass-{user}"})["access_token"]


def main():
    # A room of the old KDE Connect bridge, and its state file.
    api("POST", "/_matrix/client/v3/register", AS_TOKEN,
        {"type": "m.login.application_service", "username": "sms_905550001111"})
    legacy = api("POST", "/_matrix/client/v3/createRoom?user_id=%40sms_905550001111%3Atest.local", AS_TOKEN,
                 {"name": "+905550001111", "preset": "private_chat", "invite": ["@you:test.local"]})["room_id"]
    # One of a named sender too: the old bridge kept the capitals in its users' names.
    api("POST", "/_matrix/client/v3/register", AS_TOKEN,
        {"type": "m.login.application_service", "username": "sms_EDEVLET"})
    named = api("POST", "/_matrix/client/v3/createRoom?user_id=%40sms_EDEVLET%3Atest.local", AS_TOKEN,
                {"name": "E-DEVLET", "preset": "private_chat", "invite": ["@you:test.local"]})["room_id"]
    json.dump({"threads": {"7": {"roomId": legacy, "address": "+905550001111"},
                           "8": {"roomId": named, "address": "E-DEVLET"}}, "seen": [1, 2]},
              open(f"{E}/old-state.json", "w"))
    NAMED.append(named)

    # The phone's database, with history the bridge must never post.
    con = sqlite3.connect(DB)
    con.execute("PRAGMA journal_mode=delete")
    con.execute("CREATE TABLE sms (_id INTEGER PRIMARY KEY AUTOINCREMENT, thread_id INTEGER, address TEXT,"
                " date INTEGER, type INTEGER, body TEXT, sub_id INTEGER)")
    con.commit(); con.close()
    sms("+905559998877", "old history one", date=int(time.time() * 1000) - 86400000)
    sms("+905559998877", "old history two", date=int(time.time() * 1000) - 86000000)

    open(f"{E}/key", "w").write("phone-test-key")
    json.dump({
        "homeserver": HS, "domain": "test.local", "owner": "@you:test.local", "deviceOwners": {},
        "observers": ["@watcher:test.local"], "userPrefix": "sms_", "botLocalpart": "sms_bot",
        "asToken": AS_TOKEN, "hsToken": HS_TOKEN, "phoneKey": "phone-test-key", "appserviceId": "sms-e2e",
        "statePath": f"{E}/state.json", "importStatePath": f"{E}/old-state.json",
        "listenHost": "127.0.0.1", "listenPort": int(os.environ["BRIDGE_PORT"]), "jobTimeoutSeconds": 600,
    }, open(f"{E}/bridge.json", "w"))
    src = f"{E}/bridge-src"
    os.makedirs(src, exist_ok=True)
    subprocess.run(["cp", f"{REPO}/modules/server/synapse/sms_bridge.py", f"{src}/bridge.py"], check=True)
    lib = open(os.environ["MATRIX_CLIENT"]).read()
    open(f"{src}/matrix_client.py", "w").write(lib)

    env = {**os.environ, "FAKE_DB": DB, "FAKE_AM_LOG": f"{E}/am.log", "FAKE_AM_MODE_FILE": f"{E}/am.mode"}
    PROCS["bridge"] = subprocess.Popen([PY, f"{src}/bridge.py", "--config", f"{E}/bridge.json"],
                                       stdout=open(f"{E}/bridge.log", "w"), stderr=subprocess.STDOUT)
    PROCS["bridge_cmd"] = [PY, f"{src}/bridge.py", "--config", f"{E}/bridge.json"]
    phone_cmd = [sys.executable, "-I", f"{REPO}/modules/android/services/sms-bridge/sms_phone.py",
                 "--server", BRIDGE, "--device", "testphone", "--key-file", f"{E}/key",
                 "--state", f"{E}/phone-state", "--database", DB, "--am", f"{E}/fake_am.sh",
                 "--cmd", f"{E}/fake_cmd.sh", "--poll-seconds", "0.5"]
    os.makedirs(f"{E}/phone-state", exist_ok=True)
    phone = subprocess.Popen(phone_cmd, env=env, stdout=open(f"{E}/phone.log", "w"), stderr=subprocess.STDOUT)
    try:
        run(phone_cmd, env, legacy, lambda p: None)
    finally:
        for p in (PROCS["bridge"], phone):
            p.terminate()
        for p in (PROCS["bridge"], phone):
            p.wait(timeout=10)
        global PHONE2
        if PHONE2:
            PHONE2.terminate(); PHONE2.wait(timeout=10)
    print(f"\n{sum(results)} passed, {len(results) - sum(results)} failed")
    sys.exit(0 if all(results) else 1)


PHONE2 = None
PROCS = {}
NAMED = []


def run(phone_cmd, env, legacy, _):
    global PHONE2
    ready = wait(lambda: "reading" in open(f"{E}/phone.log").read(), 30)
    check("the phone starts from its newest text, without the history", bool(ready), open(f"{E}/phone.log").read()[-500:])
    wait(lambda: "listening" in open(f"{E}/bridge.log").read(), 30)
    you, watcher = login("you"), login("watcher")
    invites(you)
    SYNC[you]["invites"].clear()

    # 1. An incoming text.
    arrived = int(time.time() * 1000) - 5000
    sms("+905551234567", "Hello from the phone", date=arrived)
    inv = wait(lambda: invites(you).get("SMS: +905551234567") and invites(you))
    check("an incoming text makes a room SMS: <number> for you", bool(inv), str(invites(you)))
    if not inv:
        return
    room = inv["SMS: +905551234567"]
    api("POST", f"/_matrix/client/v3/rooms/{q(room)}/join", you, {})
    msgs = messages(you, room)
    check("the text is in it, said by the number's user",
          any(m[:3] == ("@sms_905551234567:test.local", "m.text", "Hello from the phone") for m in msgs), str(msgs))
    check("with the time it arrived on the phone", any(m[2] == "Hello from the phone" and abs(m[3] - arrived) < 2000 for m in msgs), str(msgs))
    check("the observer is invited", members(you, room).get("@watcher:test.local") == "invite", str(members(you, room)))
    check("the history from before the first start is not posted", "SMS: +905559998877" not in invites(you))

    # 2. A reply from Matrix goes out through the phone's SMS app (stand-in), once.
    send(you, room, "Reply from Matrix", "t1")
    sent = wait(lambda: [a for a in am_log() if a["text"] == "Reply from Matrix"])
    check("your reply is sent from the phone", bool(sent) and sent[0]["number"] == "+905551234567", str(am_log()))
    check("by the default SMS app's send-without-asking service",
          bool(sent) and sent[0]["args"][:6] == ["startservice", "--user", "0", "-n",
                                                 "com.example.sms/.NoConfirmationSmsSendService", "-a"],
          str(sent[:1]))
    time.sleep(3)
    check("the phone's own copy of it is not posted back",
          not any(b and "Reply from Matrix" in b and s.startswith("@sms_") for s, _, b in bodies(you, room)), str(bodies(you, room)))

    # 3. Typed on the phone itself.
    sms("+905551234567", "typed on the phone", kind=2)
    got = wait(lambda: ("@sms_905551234567:test.local", "m.notice", "You: typed on the phone") in bodies(you, room))
    check("a text typed on the phone is posted as yours", bool(got), str(bodies(you, room)))

    # 4. The old bridge's room goes on, for the number written another way.
    api("POST", f"/_matrix/client/v3/rooms/{q(legacy)}/join", you, {})
    sms("0555 000 11 11", "into the old room")
    got = wait(lambda: ("@sms_905550001111:test.local", "m.text", "into the old room") in bodies(you, legacy))
    check("the KDE Connect bridge's room is taken over", bool(got), str(bodies(you, legacy)))
    check("and its observer invited at start", members(you, legacy).get("@watcher:test.local") == "invite", str(members(you, legacy)))
    api("POST", f"/_matrix/client/v3/rooms/{q(NAMED[0])}/join", you, {})
    sms("E-DEVLET", "Your code is 1234")
    got = wait(lambda: ("@sms_EDEVLET:test.local", "m.text", "Your code is 1234") in bodies(you, NAMED[0]))
    check("a named sender's old room too, by its user with capitals", bool(got), str(bodies(you, NAMED[0])))

    # 5. A new number, started from Matrix.
    new = api("POST", "/_matrix/client/v3/createRoom", you, {"preset": "private_chat", "invite": ["@sms_15550002222:test.local"]})["room_id"]
    joined = wait(lambda: members(you, new).get("@sms_15550002222:test.local") == "join")
    check("inviting @sms_<number> starts a conversation", bool(joined), str(members(you, new)))
    send(you, new, "hi new number", "t2")
    sent = wait(lambda: [a for a in am_log() if a["text"] == "hi new number"])
    check("and its texts go to that number", bool(sent) and sent[0]["number"] == "+15550002222", str(am_log()))

    # 6. What cannot be sent says so.
    open(f"{E}/am.mode", "w").write("fail")
    send(you, room, "this one fails", "t3")
    got = wait(lambda: any(t == "m.notice" and b.startswith("Not sent: testphone could not send") for _, t, b in bodies(you, room)))
    check("a text Android could not send says so in the room", bool(got), str(bodies(you, room)))
    open(f"{E}/am.mode", "w").write("refuse")
    send(you, room, "app refused", "t4")
    got = wait(lambda: any(t == "m.notice" and "Not allowed to start service" in b for _, t, b in bodies(you, room)), 20)
    check("an SMS app Android would not start says so in the room", bool(got), str(bodies(you, room))[-400:])
    open(f"{E}/am.mode", "w").write("ok")
    send(you, room, "a picture", "t5", msgtype="m.image", url="mxc://test.local/x")
    got = wait(lambda: any(b == "Not sent: a text message carries text only." for _, _, b in bodies(you, room)))
    check("a picture is refused with a word", bool(got))

    # 7. What is not sent at all.
    before = len(am_log())
    send(you, room, "* edited", "t6", **{"m.new_content": {"msgtype": "m.text", "body": "edited"},
                                         "m.relates_to": {"rel_type": "m.replace", "event_id": "$x"}})
    api("POST", f"/_matrix/client/v3/rooms/{q(room)}/join", watcher, {})
    send(watcher, room, "watcher tries", "w1")
    time.sleep(3)
    check("an edit and an observer's message are not sent", len(am_log()) == before, str(am_log()[before:]))

    # 8. Written while the phone was away: sent when it is back.
    subprocess.run(["pkill", "-f", "--", "--device testphone"])
    time.sleep(1)
    send(you, room, "while you were away", "t7")
    time.sleep(2)
    check("nothing is sent while the phone is away", not any(a["text"] == "while you were away" for a in am_log()))
    PHONE2 = subprocess.Popen(phone_cmd, env=env, stdout=open(f"{E}/phone2.log", "w"), stderr=subprocess.STDOUT)
    sent = wait(lambda: [a for a in am_log() if a["text"] == "while you were away"])
    check("it goes out when the phone is back", bool(sent), open(f"{E}/phone2.log").read()[-300:])
    sms("+905551234567", "after the restart")
    got = wait(lambda: ("@sms_905551234567:test.local", "m.text", "after the restart") in bodies(you, room))
    check("and texts come on after the phone restarts", bool(got))
    check("each text posted once", sum(1 for _, _, b in bodies(you, room) if b == "Hello from the phone") == 1)

    # 10. Written while the bridge was down: sent as soon as it is back.
    PROCS["bridge"].terminate(); PROCS["bridge"].wait(timeout=10)
    send(you, room, "while the bridge was down", "t8")
    time.sleep(8)   # Synapse fails, marks the bridge down and backs off
    PROCS["bridge"] = subprocess.Popen(PROCS["bridge_cmd"], stdout=open(f"{E}/bridge2.log", "w"), stderr=subprocess.STDOUT)
    started = time.time()
    sent = wait(lambda: [a for a in am_log() if a["text"] == "while the bridge was down"], 40)
    check("a text written while the bridge was down goes out soon after it is back",
          bool(sent) and time.time() - started < 30, f"{time.time() - started:.0f}s")

    # 9. The phones' key is required.
    r = api("POST", "/phone/v1/messages", "wrong-key", {"device": "evil", "messages": [{"id": 1, "kind": "received", "address": "+1", "body": "x"}]}, base=BRIDGE)
    check("a call without the phones' key is refused", r.get("error") == 403, str(r))


main()
END_OF_CHECKS

echo "== Checking =="
"$PY" -I "$WORK/drive.py" "$PY"
