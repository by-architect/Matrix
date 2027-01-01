"""Root side of the NetworkManager Wi-Fi policy. Never execute vault content."""
import base64
import configparser
import fcntl
import ipaddress
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

VAULT = Path("/run/matrix-vault/vault.json")
STORE = Path("/var/lib/matrix-proton")
RUN = Path("/run/matrix-proton")
STATE = Path("/run/matrix/proton.json")
DEVICE = "wg-proton"
LINK = Path("/sys/class/net", DEVICE)
PROFILE = STORE / (DEVICE + ".conf")
ACTIVE = RUN / PROFILE.name
MARK = 52176


def run(*args, data=None):
    return subprocess.run(args, input=data, text=True, capture_output=True,
                          timeout=15, check=True).stdout


def write(path, text, mode=0o600):
    tmp = path.with_suffix(".new")
    tmp.write_text(text)
    tmp.chmod(mode)
    tmp.replace(path)


class ProfileError(ValueError):
    """Only fixed descriptions may reach the public status file."""


def key(value, label):
    try:
        value = value.strip()
        if len(base64.b64decode(value, validate=True)) == 32:
            return value
    except (AttributeError, ValueError):
        pass
    raise ProfileError(f"Missing or invalid WireGuard {label}.")


def profile(item):
    """Accept a Proton download or nx-vault's separate private and peer fields."""
    secret = item.get("key") or item.get("privateKey", "")
    text = next((item[k] for k in ("key", "config", "notes", "password")
                 if "[Interface]" in (item.get(k) or "")), "")
    if text:
        ini = configparser.ConfigParser(interpolation=None, delimiters=("=",))
        ini.read_string(text.strip().removeprefix("\ufeff"))
        local, peer = ini["Interface"], ini["Peer"]
        secret = local.get("PrivateKey", secret)
    else:
        local, peer = item, item
    public = peer.get("PublicKey") or peer.get("peerPublicKey") or peer.get("publicKey") or peer.get("pub")
    endpoint = peer.get("Endpoint") or peer.get("endpoint") or peer.get("host", "")
    address = local.get("Address") or local.get("address") or local.get("ip") or "10.2.0.2/32"
    dns = local.get("DNS") or local.get("dns") or "10.2.0.1"
    secret = key(secret, "private key (key)")
    public = key(public, "server public key (pub)")
    if not endpoint:
        raise ProfileError("Missing WireGuard endpoint. Save the complete Proton .conf in the vault item's config field.")
    host, _, port = endpoint.strip().partition(":")
    try:
        port = int(port or peer.get("port", 51820))
        if not 1 <= port <= 65535:
            raise ValueError
    except (TypeError, ValueError):
        raise ProfileError("Invalid WireGuard endpoint port.") from None
    # Reconstruct only validated data. In particular, never copy wg-quick hooks,
    # DNS search suffixes, extra peers, routing rules or arbitrary file paths.
    try:
        host = ipaddress.IPv4Address(host.strip())
    except ValueError:
        raise ProfileError("The WireGuard endpoint (host) needs a numeric IPv4 address.") from None
    try:
        address = ipaddress.IPv4Interface(address.split(",")[0].strip())
        dns = ipaddress.IPv4Address(dns.split(",")[0].strip())
    except ValueError:
        raise ProfileError("Invalid WireGuard interface address or DNS server.") from None
    return (f"[Interface]\nPrivateKey = {secret}\nAddress = {address}\nDNS = {dns}\n"
            f"FwMark = {MARK}\n[Peer]\nPublicKey = {public}\nEndpoint = {host}:{port}\n"
            "AllowedIPs = 0.0.0.0/0\nPersistentKeepalive = 25\n")


def refresh(name):
    if not VAULT.exists():
        return  # tmpfs is empty after a reboot
    items = json.loads(VAULT.read_text())["items"]
    legacy = name.removeprefix("key-").replace("main_free", "main-free")
    item = items.get(name, items.get(legacy))
    problem = RUN / "profile-error"
    try:
        if not item or item.get("_archived"):
            raise ProfileError("The configured Proton vault item is missing or archived.")
        if "_duplicates" in item:
            raise ProfileError("More than one vault item has the configured Proton name.")
        text = profile(item)
    except (ValueError, KeyError, TypeError, AttributeError, configparser.Error) as error:
        PROFILE.unlink(missing_ok=True)
        # Never expose parser exceptions, even through the system journal.
        write(problem, str(error) if isinstance(error, ProfileError) else "Invalid WireGuard configuration.")
        return
    problem.unlink(missing_ok=True)
    if not PROFILE.exists() or PROFILE.read_text() != text:
        write(PROFILE, text)


def trusted(directory, suffix):
    latest = {}
    for path in sorted(directory.glob("*" + suffix)):
        try:
            if path.is_symlink() or not path.is_file():
                return set()
            for ssid, row in json.loads(path.read_text()).items():
                if row.get("at", "") >= latest.get(ssid, ("", False))[0]:
                    latest[ssid] = (row.get("at", ""), row.get("trusted") is True)
        except (OSError, ValueError, TypeError, AttributeError):
            return set()
    return {s for s, (_, yes) in latest.items() if yes and s and s != "unknown"}


def wifi(known, hotspots):
    """Use the active profile, never the presence of a nearby access point."""
    links = {}
    rows = run("nmcli", "-t", "-f", "DEVICE,TYPE,STATE,CON-UUID", "device", "status")
    for row in rows.splitlines():
        dev, kind, state, uuid = row.rsplit(":", 3)
        if kind != "wifi" or not state.startswith(("connected", "connecting")):
            continue
        links[dev] = False
        if not uuid or uuid == "--":
            continue
        fields = run("nmcli", "-e", "no", "-g",
                     "802-11-wireless.mode,802-11-wireless.ssid,802-11-wireless-security.key-mgmt",
                     "connection", "show", "uuid", uuid).splitlines()
        if fields and fields[0] == "ap":
            links[dev] = True
        elif len(fields) == 3:
            _, ssid, auth = fields
            # An open lookalike must not inherit a saved WPA network's trust.
            ours = ssid.lower().removesuffix("-hotspot") in hotspots
            links[dev] = auth in ("wpa-psk", "sae", "wpa-eap", "wpa-eap-suite-b-192") and (ssid in known or ours)
    return links


def autoconnect():
    choice = STORE / "autoconnect"
    if choice.exists():
        return choice.read_text().strip() != "off"
    return os.environ.get("MATRIX_PROTON_AUTOCONNECT", "on") != "off"


def clear_guard():
    # Idempotent even when the policy was already off at boot.
    run("nft", "-f", "-", data="add table inet matrix_proton\ndelete table inet matrix_proton\n")


def guard(links, tunnel=False):
    # Replace the entire table in one transaction. Trust leases expire if the
    # watcher stops. Default-deny wl* even before a new radio is enumerated.
    radios = set(links) | {p.name for p in Path("/sys/class/net").glob("*") if (p / "phy80211").exists()}
    if any(not re.fullmatch(r"[a-zA-Z0-9_.-]+", dev) for dev in radios):
        raise ValueError("Invalid interface")
    extra = "".join(f'    oifname "{d}" drop\n' for d in sorted(radios) if not d.startswith("wl"))
    allow = ", ".join(f'"{d}"' for d, yes in links.items() if yes and not tunnel)
    elements = f"elements = {{ {allow} }};" if allow else ""
    # A full tunnel must not fall back to a second physical route or native IPv6.
    wired = '    oifname "en*" drop\n    oifname "eth*" drop' if tunnel else ""
    run("nft", "-f", "-", data=f"""add table inet matrix_proton
delete table inet matrix_proton
table inet matrix_proton {{
  set trusted {{ type ifname; flags timeout; timeout 25s; {elements} }}
  chain guard {{
    oifname @trusted return
    oifname "wl*" drop
{extra}{wired}
  }}
  chain output {{
    type filter hook output priority -5; policy accept;
    meta mark {MARK} meta l4proto udp accept
    udp sport 68 udp dport 67 accept
    jump guard
  }}
  chain forward {{
    type filter hook forward priority -5; policy accept;
    jump guard
  }}
}}
""")


def connected():
    if not LINK.exists():
        return False
    rows = run("wg", "show", DEVICE, "latest-handshakes").splitlines()
    if not any(0 <= time.time() - int(row.split()[-1]) < 180 for row in rows):
        return False
    # A route lookup is local. Do not contact a public IP-check service.
    return f"dev {DEVICE} " in run("ip", "-4", "route", "get", "192.0.2.1")


def publish(state, mode, ready):
    status = dict(kind="wireguard", proton=True, name="Proton", interface=DEVICE,
                  state=state, mode=mode, ready=ready, autoconnect=autoconnect(),
                  chain="this machine → Proton VPN → internet")
    if not ready:
        problem = RUN / "profile-error"
        status["profileError"] = (problem.read_text() if problem.exists() else
                                  "No cached WireGuard profile. Run matrix vault pull.")
    write(STATE, json.dumps(status), 0o644)


def reconcile(action, name, directory, suffix, hotspots):
    direct = RUN / "direct"
    if action == "remove":
        if LINK.exists() and ACTIVE.exists():
            run("wg-quick", "down", str(ACTIVE))
        clear_guard()
        for path in (STATE, ACTIVE, RUN / "manual", RUN / "paused", RUN / "profile-error", direct):
            path.unlink(missing_ok=True)
        return
    manual = RUN / "manual"
    paused = RUN / "paused"
    choice = STORE / "autoconnect"
    if action in ("autoconnect-on", "autoconnect-off", "autoconnect-default"):
        if action == "autoconnect-default":
            choice.unlink(missing_ok=True)
        else:
            write(choice, action.removeprefix("autoconnect-") + "\n")
        paused.unlink(missing_ok=True)
    auto = autoconnect()
    if auto or action == "connect":
        direct.unlink(missing_ok=True)
    if auto and action.startswith("autoconnect-"):
        # Restore the guard before querying NetworkManager, even if it fails.
        guard({}, LINK.exists())
    if action in ("guard", "reset"):
        if auto or manual.exists():
            guard({}, LINK.exists() or manual.exists())
        if action == "reset":
            paused.unlink(missing_ok=True)
        return
    if action == "check" and direct.exists():
        return
    if action in ("refresh", "connect", "autoconnect-on", "autoconnect-default"):
        refresh(name)
    ready = PROFILE.is_file()
    if action == "connect" and ready:
        manual.touch()
        paused.unlink(missing_ok=True)
    if action == "disconnect":
        manual.unlink(missing_ok=True)
        paused.touch()

    links = wifi(trusted(directory, suffix), hotspots) if auto else {}
    required = False in links.values()
    if not required:
        paused.unlink(missing_ok=True)
    mode = "manual" if manual.exists() else ("auto" if auto else "direct")
    want = manual.exists() or (required and not paused.exists())
    if auto or want:
        guard(links, want and ready)
    exists = LINK.exists()
    if exists and not ACTIVE.exists():
        raise ValueError("Unmanaged interface")
    if exists and (not want or not ready or ACTIVE.read_bytes() != PROFILE.read_bytes()):
        run("wg-quick", "down", str(ACTIVE))
        exists = False
    if not auto and not want:
        # Tear the tunnel down first. A manual session retains its own guard.
        if not direct.exists():
            clear_guard()
    if not want or not ready:
        ACTIVE.unlink(missing_ok=True)
    if action == "connect" and not ready:
        raise ValueError("Missing profile")
    if not want:
        publish("blocked" if required else "off", mode, ready)
        if not auto:
            direct.touch()
        return
    if not ready:
        publish("missing", mode, False)
        return
    if not exists:
        publish("connecting", mode, True)
        write(ACTIVE, PROFILE.read_text())
        run("wg-quick", "up", str(ACTIVE))
    # tailscaled's transport sockets normally bypass other routing tables.
    # Carry them through Proton while preserving Tailscale's private routes.
    if not any("fwmark 0x80000/0xff0000" in rule and f"lookup {MARK}" in rule
               for rule in run("ip", "-4", "rule", "show").splitlines()):
        run("ip", "-4", "rule", "add", "priority", "5100", "fwmark", "0x80000/0xff0000", "lookup", str(MARK))
    publish("on" if connected() else "connecting", mode, True)


if __name__ == "__main__":
    os.umask(0o077)
    action, name, directory, suffix, *hotspots = sys.argv[1:]
    with (RUN / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            reconcile(action, name, Path(directory), suffix, hotspots)
        except Exception:
            if action not in ("guard", "reset", "remove"):
                publish("error", "unknown", PROFILE.is_file())
            # Parser and subprocess errors can contain credentials.
            print("Proton VPN failed during", action, "— check the WireGuard profile and network.", file=sys.stderr)
            sys.exit(1)
