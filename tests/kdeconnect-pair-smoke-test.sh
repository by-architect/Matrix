#!/usr/bin/env bash
# Smoke test for the KDE Connect server's pairing watcher and reconnect loop
# (modules/server/kdeconnect: pair-script.nix, reconnect-script.nix).
#
# Builds both against nixpkgs and runs them against a stand-in kdeconnectd
# (a small Python D-Bus service, below) on a private bus, which answers the
# calls the real daemon answers and records every call made to it:
#
#   1. pairing: a phone asking from the tailnet is accepted; one asking from
#      a home network is not; a laptop is never paired; a phone in reach that
#      is not paired is asked, once; a phone paired by hand is left alone.
#   2. plugins: a phone paired this way keeps only the allowed plugins.
#   3. timing: a request is accepted from its signal within a second, not at
#      the next sweep (the daemon gives up after 30 seconds).
#   4. a restart remembers what it asked, and asks nothing again.
#   5. reconnect: quiet while every customDevices address is linked, calling
#      again when one is not.
#
# Run directly: ./tests/kdeconnect-pair-smoke-test.sh
# (needs `nix` on PATH; everything else is built by Nix itself)
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KC_DIR="$REPO_ROOT/modules/server/kdeconnect"
FAILURES=0
PASS_COUNT=0

pass() { PASS_COUNT=$((PASS_COUNT + 1)); echo "  ok: $1"; }
fail() { FAILURES=$((FAILURES + 1)); echo "  FAIL: $1" >&2; }

# Counts the recorded calls matching all the given fixed strings.
calls() {
  local lines
  lines="$(cat "$WORK/calls.log")"
  for needle in "$@"; do
    lines="$(printf '%s\n' "$lines" | grep -F -e "$needle")"
  done
  printf '%s\n' "$lines" | grep -c . || true
}

expect_calls() {
  local desc="$1" expected="$2"
  shift 2
  local got
  got="$(calls "$@")"
  if [ "$got" = "$expected" ]; then pass "$desc"; else fail "$desc (expected $expected calls, got $got)"; fi
}

WORK="$(mktemp -d)"
# An abstract socket: a socket file under a long temporary path would pass
# the 108-byte limit of a Unix socket's name.
ADDR="unix:abstract=kdeconnect-pair-test-$$"
cleanup() {
  exec 3>&- 2>/dev/null
  kill "${PAIR_PID:-}" "${FAKE_PID:-}" "${BUS_PID:-}" 2>/dev/null
  wait 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "== Building the watcher and the loop =="
OUT="$(nix build --impure --no-link --print-out-paths --expr "
  let
    pkgs = import <nixpkgs> {};
    lib = pkgs.lib;
    reconnect = addresses: import $KC_DIR/reconnect-script.nix {
      inherit pkgs lib addresses;
      busAddress = \"$ADDR\";
      seconds = \"0.3\";
    };
  in pkgs.linkFarm \"kdeconnect-pair-test\" [
    { name = \"python\"; path = pkgs.python3.withPackages (ps: [ ps.dbus-next ]); }
    { name = \"dbus\"; path = pkgs.dbus; }
    { name = \"pair.py\"; path = import $KC_DIR/pair-script.nix { inherit pkgs; }; }
    { name = \"reconnect-linked\"; path = reconnect [ \"100.64.0.13\" ]; }
    { name = \"reconnect-missing\"; path = reconnect [ \"100.64.0.13\" \"100.64.0.14\" ]; }
  ]
")" || { echo "build failed" >&2; exit 1; }
PY="$OUT/python/bin/python3"

cat > "$WORK/bus.conf" <<EOF
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
  "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>$ADDR</listen>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
EOF

# The stand-in daemon. Commands on stdin: "link <id>" puts a device in reach
# on the tailnet, "request <id>" makes it ask to pair (with the signal).
cat > "$WORK/fake.py" <<'PY'
import asyncio, json, sys
from dbus_next import Message, MessageType, Variant
from dbus_next.aio import MessageBus

devices = {
    "aaaa1111": dict(name="Tailnet phone", type="phone", reachable=True, paired=False, requested=False,
                     peer=True, addresses=["100.64.0.13"],
                     plugins={"kdeconnect_sms": True, "kdeconnect_share": True,
                              "kdeconnect_clipboard": True, "kdeconnect_ping": True}),
    "bbbb2222": dict(name="LAN phone", type="phone", reachable=True, paired=False, requested=False,
                     peer=True, addresses=["192.168.1.5"], plugins={}),
    "cccc3333": dict(name="Laptop", type="laptop", reachable=True, paired=False, requested=False,
                     peer=True, addresses=["100.64.0.15"], plugins={}),
    "dddd4444": dict(name="Quiet tablet", type="tablet", reachable=True, paired=False, requested=False,
                     peer=False, addresses=["100.64.0.16"], plugins={}),
    "eeee5555": dict(name="Hand paired", type="phone", reachable=True, paired=True, requested=False,
                     peer=False, addresses=["100.64.0.17"], plugins={"kdeconnect_share": True}),
    "gggg7777": dict(name="Late phone", type="phone", reachable=False, paired=False, requested=False,
                     peer=False, addresses=[], plugins={"kdeconnect_sms": True}),
}

async def main(address, log_path):
    log = open(log_path, "a", buffering=1)
    record = lambda **entry: log.write(json.dumps(entry) + "\n")
    bus = await MessageBus(bus_address=address).connect()

    def handler(msg):
        if msg.message_type != MessageType.METHOD_CALL:
            return None
        if msg.path == "/modules/kdeconnect":
            if msg.member == "devices":
                reachable, paired = msg.body
                return Message.new_method_return(msg, "as", [[
                    i for i, d in devices.items()
                    if (not reachable or d["reachable"]) and (not paired or d["paired"])]])
            if msg.member == "forceOnNetworkChange":
                record(call="forceOnNetworkChange")
                return Message.new_method_return(msg)
            return None
        device_id = msg.path.rsplit("/", 1)[-1]
        d = devices.get(device_id)
        if d is None:
            return None
        props = {
            "name": Variant("s", d["name"]), "type": Variant("s", d["type"]),
            "isReachable": Variant("b", d["reachable"]), "isPaired": Variant("b", d["paired"]),
            "isPairRequested": Variant("b", d["requested"]),
            "isPairRequestedByPeer": Variant("b", d["peer"]),
            "reachableAddresses": Variant("as", d["addresses"]),
            "supportedPlugins": Variant("as", sorted(d["plugins"])),
        }
        if msg.member == "GetAll":
            return Message.new_method_return(msg, "a{sv}", [props])
        if msg.member == "Get":
            return Message.new_method_return(msg, "v", [props[msg.body[1]]])
        if msg.member == "acceptPairing":
            d.update(peer=False, paired=True)
            record(call="acceptPairing", device=device_id)
            return Message.new_method_return(msg)
        if msg.member == "requestPairing":
            d["requested"] = True
            record(call="requestPairing", device=device_id)
            return Message.new_method_return(msg)
        if msg.member == "isPluginEnabled":
            return Message.new_method_return(msg, "b", [d["plugins"].get(msg.body[0], False)])
        if msg.member == "setPluginEnabled":
            d["plugins"][msg.body[0]] = msg.body[1]
            record(call="setPluginEnabled", device=device_id, plugin=msg.body[0], enabled=msg.body[1])
            return Message.new_method_return(msg)
        return None

    bus.add_message_handler(handler)
    await bus.request_name("org.kde.kdeconnect")
    record(call="ready")

    reader = asyncio.StreamReader()
    await asyncio.get_running_loop().connect_read_pipe(
        lambda: asyncio.StreamReaderProtocol(reader), sys.stdin)
    while True:
        line = (await reader.readline()).decode().split()
        if not line:
            await asyncio.sleep(3600)
            continue
        command, device_id = line
        if command == "link":
            devices[device_id].update(reachable=True, addresses=["100.64.0.18"])
        elif command == "request":
            devices[device_id]["peer"] = True
            bus.send(Message.new_signal("/modules/kdeconnect", "org.kde.kdeconnect.daemon",
                                        "pairingRequestsChanged"))

asyncio.run(main(sys.argv[1], sys.argv[2]))
PY

"$OUT/dbus/bin/dbus-daemon" --config-file="$WORK/bus.conf" --nofork & BUS_PID=$!
sleep 0.5
mkfifo "$WORK/commands"
"$PY" -I "$WORK/fake.py" "$ADDR" "$WORK/calls.log" < "$WORK/commands" & FAKE_PID=$!
exec 3>"$WORK/commands"
for _ in $(seq 50); do grep -q ready "$WORK/calls.log" 2>/dev/null && break; sleep 0.1; done

pair() {
  DBUS_SESSION_BUS_ADDRESS="$ADDR" "$PY" -I "$OUT/pair.py" --state "$WORK/auto-pair.json" \
    --types phone tablet --networks 100.64.0.0/10 fd7a:115c:a1e0::/48 \
    --plugins kdeconnect_sms kdeconnect_ping "$@"
}

echo "== 1. Pairing =="
# Sweeps a minute apart: whatever happens within a second came from a signal.
pair --sweep-seconds 60 > "$WORK/pair.out" 2>&1 & PAIR_PID=$!
sleep 1.5
expect_calls "a phone asking from the tailnet is accepted" 1 acceptPairing aaaa1111
expect_calls "a phone asking from a home network is not" 0 acceptPairing bbbb2222
if grep -q "not accepting the pairing LAN phone" "$WORK/pair.out"; then
  pass "and the refusal is in the log"
else
  fail "the refusal is not in the log: $(cat "$WORK/pair.out")"
fi
expect_calls "a laptop is never paired automatically" 0 cccc3333
expect_calls "a tablet in reach that is not paired is asked" 1 requestPairing dddd4444
expect_calls "a phone paired by hand is left alone" 0 eeee5555

echo "== 2. Plugins =="
echo "link gggg7777" >&3
echo "request gggg7777" >&3
sleep 1.5
expect_calls "an unwanted plugin is turned off (share)" 1 setPluginEnabled aaaa1111 kdeconnect_share
expect_calls "an unwanted plugin is turned off (clipboard)" 1 setPluginEnabled aaaa1111 kdeconnect_clipboard
expect_calls "the SMS plugin is left on" 0 setPluginEnabled kdeconnect_sms

echo "== 3. Timing =="
expect_calls "a request is accepted from its signal, not the next sweep" 1 acceptPairing gggg7777

echo "== 4. Restart =="
kill "$PAIR_PID"; wait "$PAIR_PID" 2>/dev/null
pair --sweep-seconds 0.3 > "$WORK/pair2.out" 2>&1 & PAIR_PID=$!
sleep 1.5
kill "$PAIR_PID"; wait "$PAIR_PID" 2>/dev/null; PAIR_PID=""
expect_calls "the tablet asked before is not asked again" 1 requestPairing dddd4444
refusals="$(grep -c "not accepting the pairing LAN phone" "$WORK/pair2.out")"
if [ "$refusals" = 1 ]; then pass "a refusal is logged once, not every sweep"; else fail "the refusal was logged $refusals times"; fi

echo "== 5. Reconnect =="
before="$(calls forceOnNetworkChange)"
timeout 1.2 "$OUT/reconnect-linked" > /dev/null
after="$(calls forceOnNetworkChange)"
if [ "$after" = "$before" ]; then pass "quiet while every phone is linked"; else fail "called $((after - before)) times while every phone was linked"; fi
timeout 1.2 "$OUT/reconnect-missing" > "$WORK/reconnect.out"
final="$(calls forceOnNetworkChange)"
if [ "$final" -gt "$after" ]; then pass "calls again when a phone is not linked"; else fail "did not call again"; fi
if grep -q "not linked: 100.64.0.14" "$WORK/reconnect.out"; then
  pass "and names the address"
else
  fail "the missing address is not named: $(cat "$WORK/reconnect.out")"
fi

echo
echo "$PASS_COUNT passed, $FAILURES failed"
[ "$FAILURES" -eq 0 ]
