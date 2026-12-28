# wifi-script — the Python half of ./default.nix: files the Wi-Fi networks
# NetworkManager saved into the vault (import), and adds the ones from the
# vault a machine has no profile for (restore).
#
#   import <keyfile dir> <host> <user> <item> <field>   run as root: the saved files are root's;
#                                                        nx-vault runs as <user>, whose vault it is
#   restore <networks.json> <keyfile dir>               run as root, after NetworkManager
#
# NetworkManager keeps each profile as a keyfile (an ini file, mode 600) in
# /etc/NetworkManager/system-connections. A network counts with a password
# (WPA/WPA2/WPA3 personal), or open. Left out: enterprise (802.1X) ones, a
# hotspot this machine makes, and one whose password only a desktop keyring
# holds (psk-flags not 0). A network is never removed from the vault. The
# import fetches the vault first (nx-vault pull), so what another machine
# filed meanwhile stays, and stores the whole list again (nx-vault set): one
# field, every network as JSON. It never prints a password.
# Inside this Nix string, '' is written ''' and ${ is written ''${.
{ pkgs }:

pkgs.writeText "wifi-secrets.py" ''
import configparser, json, os, pathlib, re, subprocess, sys, uuid

PERSONAL = {"wpa-psk", "sae"}
OPEN = {"open", "owe"}
VAULT_COPY = os.environ.get("MATRIX_VAULT_FILE") or "/run/matrix-vault/vault.json"
VAULT_ACCESS = os.environ.get("MATRIX_VAULT_ACCESS") or "/var/lib/matrix-vault/access.json"
NX_VAULT = "/run/current-system/sw/bin/nx-vault"


def unescape(value):
    # GKeyFile's escapes, as NetworkManager writes them.
    out, i = [], 0
    while i < len(value):
        if value[i] == "\\" and i + 1 < len(value):
            out.append({"s": " ", "n": "\n", "t": "\t", "r": "\r", "\\": "\\"}
                       .get(value[i + 1], value[i + 1]))
            i += 2
        else:
            out.append(value[i])
            i += 1
    return "".join(out)


def escape(value):
    value = value.replace("\\", "\\\\")
    return "\\s" + value[1:] if value.startswith(" ") else value


def decode_ssid(raw):
    # Plain text, or bytes written as "77;121;78;101;116;".
    if re.fullmatch(r"(\d{1,3};)+\d{0,3}", raw):
        data = bytes(int(b) for b in raw.split(";") if b)
        return data.decode("utf-8", errors="replace")
    return unescape(raw)


def encode_ssid(ssid):
    if re.fullmatch(r"[^\s;\\=#][^;\\\n]*[^\s;\\]|[^\s;\\=#]", ssid):
        return ssid
    return "".join(f"{b};" for b in ssid.encode("utf-8"))


def profiles(*dirs):
    """(file, ssid, network or None, why) for every Wi-Fi profile there."""
    for folder in dirs:
        folder = pathlib.Path(folder)
        if not folder.is_dir():
            continue
        for path in sorted(folder.glob("*.nmconnection")):
            ini = configparser.ConfigParser(interpolation=None, strict=False)
            ini.optionxform = str
            try:
                ini.read(path, encoding="utf-8")
            except (configparser.Error, UnicodeDecodeError) as error:
                print(f"wifi: cannot read {path.name}: {error}")
                continue
            if ini.get("connection", "type", fallback="") not in ("wifi", "802-11-wireless"):
                continue
            ssid = decode_ssid(ini.get("wifi", "ssid", fallback=""))
            if not ssid:
                continue
            if ini.get("wifi", "mode", fallback="infrastructure") != "infrastructure":
                yield path, ssid, None, "a hotspot this machine makes"
                continue
            hidden = ini.get("wifi", "hidden", fallback="false").lower() in ("true", "1", "yes")
            if not ini.has_section("wifi-security"):
                yield path, ssid, {"security": "open", "hidden": hidden}, ""
                continue
            mgmt = ini.get("wifi-security", "key-mgmt", fallback="none")
            if mgmt == "owe":
                yield path, ssid, {"security": "owe", "hidden": hidden}, ""
            elif mgmt in PERSONAL:
                psk = ini.get("wifi-security", "psk", fallback="")
                if not psk or ini.get("wifi-security", "psk-flags", fallback="0") != "0":
                    yield path, ssid, None, "its password is kept by a desktop keyring, not NetworkManager"
                else:
                    yield path, ssid, {"security": mgmt, "psk": unescape(psk), "hidden": hidden}, ""
            else:
                yield path, ssid, None, f"{mgmt} (enterprise or WEP) is not filed"


def nx_vault(user, *args, stdin=None):
    """nx-vault as the main user: the vault's access and its copy are that user's, and stay so."""
    return subprocess.run(["runuser", "-u", user, "--", NX_VAULT, *args], input=stdin, text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT)


def cmd_import(keyfiles, host, user, item, field):
    found = {}
    for path, ssid, network, why in profiles(keyfiles):
        if network is None:
            if why:
                print(f"wifi: {ssid} ({path.name}) left out: {why}")
            continue
        found[ssid] = network
    if not found:
        return
    if not os.path.exists(VAULT_ACCESS):
        print("wifi: nx-vault is not set up on this machine (nx-vault setup); nothing filed")
        return
    # The vault first: a network another machine filed since the last fetch stays.
    pulled = nx_vault(user, "pull")
    if pulled.returncode != 0:
        print("wifi: the vault did not answer, so nothing is filed yet; tried again soon: "
              + pulled.stdout.strip().replace("\n", " ")[-300:])
        sys.exit(1)
    try:
        copy = json.loads(pathlib.Path(VAULT_COPY).read_text())
    except (OSError, ValueError) as error:
        print(f"wifi: cannot read the vault's copy {VAULT_COPY}: {error}")
        sys.exit(1)
    items = copy["items"]
    names = ("config-wifi", "matrix-system-wifi", "wifi")
    matches = [items[n] for n in (names if item in names else (item,)) if n in items]
    if len(matches) > 1 or any("_duplicates" in entry for entry in matches):
        sys.exit("wifi: conflicting vault items. Resolve them before saving networks.")
    kept = matches[0].get(field) if matches else None
    networks = json.loads(kept) if kept else {}
    filed = []
    for ssid, network in sorted(found.items()):
        old = networks.get(ssid, {})
        if all(old.get(key) == value for key, value in network.items()):
            continue
        networks[ssid] = {**old, **network, "from": old.get("from", host)}
        filed.append(ssid)
    if not filed:
        return
    rendered = json.dumps(networks, ensure_ascii=False, sort_keys=True)
    json.loads(rendered)  # never store what cannot be read back
    stored = nx_vault(user, "set", item, field, "--expire", "never", stdin=rendered)
    if stored.returncode != 0:
        print("wifi: nx-vault set failed; tried again soon: " + stored.stdout.strip().replace("\n", " ")[-300:])
        sys.exit(1)
    print(f"wifi: filed {len(filed)} network(s) into the vault ({item}): {', '.join(filed)}; "
          "the other machines add them at their next rebuild")


def cmd_restore(networks_file, keyfiles):
    networks = json.loads(pathlib.Path(networks_file).read_text())
    have = {ssid for _, ssid, _, _ in profiles(keyfiles, "/run/NetworkManager/system-connections")}
    folder = pathlib.Path(keyfiles)
    added = []
    for ssid, network in sorted(networks.items()):
        if ssid in have or network.get("security") not in PERSONAL | OPEN:
            continue
        lines = ["[connection]", f"id={escape(ssid)}", f"uuid={uuid.uuid4()}", "type=wifi",
                 "", "[wifi]", "mode=infrastructure", f"ssid={encode_ssid(ssid)}"]
        if network.get("hidden"):
            lines.append("hidden=true")
        if network["security"] != "open":
            lines += ["", "[wifi-security]", f"key-mgmt={network['security']}"]
            if network["security"] in PERSONAL:
                lines.append(f"psk={escape(network['psk'])}")
        lines += ["", "[ipv4]", "method=auto", "", "[ipv6]", "addr-gen-mode=default", "method=auto", ""]
        name = re.sub(r"[^A-Za-z0-9._-]+", "_", ssid).strip("_") or "wifi"
        path = folder / f"{name}.nmconnection"
        n = 1
        while path.exists():
            n += 1
            path = folder / f"{name}-{n}.nmconnection"
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as out:
            out.write("\n".join(lines))
        added.append(ssid)
    if added:
        subprocess.run(["nmcli", "connection", "reload"], check=False)
        print(f"wifi: added {len(added)} network(s) from the vault: {', '.join(added)}")


if sys.argv[1] == "import":
    cmd_import(*sys.argv[2:7])
elif sys.argv[1] == "restore":
    cmd_restore(*sys.argv[2:4])
''
