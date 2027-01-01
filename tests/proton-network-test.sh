#!/usr/bin/env bash
# Run as root inside a disposable Matrix test guest, from the checkout.
# Needs wireguard-tools, nftables, iproute2, openresolv, iputils and dnsmasq.
set -euo pipefail
exec unshare --mount --net --pid --fork --kill-child --mount-proc bash -euo pipefail <<'LAB'
mount -t sysfs sysfs /sys
mount -t tmpfs tmpfs /tmp
mkdir /tmp/upper /tmp/work
mount -t overlay overlay -o lowerdir=/etc,upperdir=/tmp/upper,workdir=/tmp/work /etc
mount -t tmpfs tmpfs /run/resolvconf
# The guest's shared resolver cache would bypass the isolated tunnel.
if test -d /run/nscd; then mount -t tmpfs tmpfs /run/nscd; fi
if test -d /run/systemd/resolve; then mount -t tmpfs tmpfs /run/systemd/resolve; fi
echo 'libc_restart=' >/tmp/resolvconf.conf
mount --bind /tmp/resolvconf.conf /etc/resolvconf.conf
resolvconf -u
echo 'nameserver 203.0.113.1' | resolvconf -a wlan0
umask 077

unshare --net sleep 180 &
peer=$!
remote() { nsenter -t "$peer" -n -- "$@"; }
# Wait for the peer process to enter its own namespace.
for attempt in {1..100}; do
    [[ /proc/self/ns/net -ef /proc/$peer/ns/net ]] || break
    sleep 0.01
done
ip link set lo up
ip link add wlan0 type veth peer name wan
ip addr add 203.0.113.2/24 dev wlan0
ip link set wlan0 up
ip link set wan netns "$peer"
ip route add default via 203.0.113.1
remote ip link set lo up
remote ip addr add 203.0.113.1/24 dev wan
remote ip link set wan up
remote ip addr add 198.51.100.7/32 dev lo
wg genkey >/tmp/client
wg genkey >/tmp/server
wg pubkey </tmp/server >/tmp/server.pub
remote ip link add server type wireguard
remote wg set server private-key /tmp/server listen-port 51820 peer "$(wg pubkey </tmp/client)" allowed-ips 10.2.0.2/32
remote ip addr add 10.2.0.1/24 dev server
remote ip link set server up
remote dnsmasq --no-daemon --no-resolv --no-hosts --address=/vpn.test/198.51.100.7 --listen-address=10.2.0.1 --bind-interfaces >/tmp/dns.log 2>&1 &
mkdir /tmp/test-www
remote python3 -I -m http.server 8080 --bind 198.51.100.7 --directory /tmp/test-www >/tmp/web.log 2>&1 &

python3 -I -B -u - <<'PY'
import importlib.util
import json
import socket
import subprocess
from pathlib import Path

spec = importlib.util.spec_from_file_location("proton", "matrix/system/security-manager/proton.py")
v = importlib.util.module_from_spec(spec)
spec.loader.exec_module(v)
tmp = Path("/tmp")
v.RUN, v.STORE = tmp / "run", tmp / "store"
v.RUN.mkdir()
v.STORE.mkdir()
v.ACTIVE, v.PROFILE = v.RUN / "wg-proton.conf", v.STORE / "wg-proton.conf"
v.STATE, v.VAULT = tmp / "status.json", tmp / "vault.json"
v.wifi = lambda *_: {"wlan0": False}
name = "key-wireguard-proton-main_free"

def act(action):
    v.reconcile(action, name, tmp, "-wifi.json", [])
    state = json.loads(v.STATE.read_text())["state"]
    print(action, state)
    return state

def direct():
    return subprocess.run(["ping", "-c1", "-W1", "203.0.113.1"], capture_output=True).returncode == 0

def web(host, source):
    with socket.create_connection((host, 8080), 3) as s:
        assert s.getsockname()[0] == source
        s.sendall(b"GET / HTTP/1.0\r\n\r\n")
        assert b"200 OK" in s.recv(200)
        print("HTTP OK", host, source)

assert direct()
assert act("autoconnect-off") == "off"
item = dict(key=(tmp / "client").read_text().strip(), pub=(tmp / "server.pub").read_text().strip())
v.VAULT.write_text(json.dumps({"items":{"wireguard-proton-main-free":item}}))
assert act("autoconnect-on") == "missing"
assert "Missing WireGuard endpoint" in json.loads(v.STATE.read_text())["profileError"]
assert not direct()
item["config"] = (f"[Interface]\nPrivateKey = {item['key']}\nAddress = 10.2.0.2/32\nDNS = 10.2.0.1\n"
                  f"[Peer]\nPublicKey = {item['pub']}\nEndpoint = 203.0.113.1:51820\nAllowedIPs = 0.0.0.0/0\n")
v.VAULT.write_text(json.dumps({"items":{"wireguard-proton-main-free":item}}))
act("refresh")
assert "profileError" not in json.loads(v.STATE.read_text())
web("198.51.100.7", "10.2.0.2")
assert act("check") == "on"
assert not direct()
assert "nameserver 10.2.0.1" in Path("/etc/resolv.conf").read_text()
web("vpn.test", "10.2.0.2")
assert act("disconnect") == "blocked"
assert not direct()
assert act("autoconnect-off") == "off"
assert direct()
assert "nameserver 203.0.113.1" in Path("/etc/resolv.conf").read_text()
web("198.51.100.7", "203.0.113.2")
del item["config"]
item.update(host="203.0.113.1", port=51820)
v.VAULT.write_text(json.dumps({"items":{"wireguard-proton-main-free":item}}))
act("connect")
web("vpn.test", "10.2.0.2")
assert act("check") == "on"
assert act("disconnect") == "off"
assert direct()
web("198.51.100.7", "203.0.113.2")
PY
LAB
