#!/usr/bin/env python3
"""render — list the modules, and turn the option dump into the TEMPLATE.nix files.

How it works:
  render.py scan <repo>
      Prints every module as JSON, for dump-options.nix: each file whose
      header has a "Use it:" line (the path in it is how a host imports it),
      whether it is a system or a home-manager module, what it is (its
      header's first line), and the option paths its own files declare.
      A file with a "Change it:" line instead (projects.nix) has settings but
      is never imported by hand.
  render.py render <dump.json> <modules.json> <repo>
      1. Gives every option to the module whose file declares it.
      2. Keeps each option's first sentence as its short explanation.
      3. Hides anything private the vault's copy holds (passwords, ids, IPs,
         the tailnet name, user and host names), because the templates are public.
      4. Writes templates/TEMPLATE.nix (every module as an import to uncomment,
         then its settings) and the option list at the end of each module
         TEMPLATE.nix.

Run it through scripts/gen-template.sh, not by hand.
"""

import json
import os
import re
import sys

GEN_BEGIN = "# ==== BEGIN GENERATED OPTION LIST (scripts/gen-template.sh) ===="
GEN_END = "# ==== END GENERATED OPTION LIST ===="
COMMENT_COLUMN = 58     # where the right-hand explanation starts
MAX_DESC = 76           # longest explanation, in characters


# --------------------------------------------------------------------------
# The modules: every file with a "Use it:" (or "Change it:") header line.
# --------------------------------------------------------------------------

USE_RE = re.compile(r"imports = \[ (?:…/|\.\./\.\./)(\S+) \]")
OPT_RE = re.compile(r"\boptions\.([A-Za-z0-9_.${}-]+?)\s*=")


def header(path):
    """(kind of line, text) of a module's header, or (None, None)."""
    # 120 lines: some headers explain a lot before their "Use it:" (qutebrowser's is at line 66).
    for l in open(path).read().split("\n")[:120]:
        if l.startswith("# Use it:"):
            return "use", l
        if l.startswith("# Change it:"):
            return "change", l
    return None, None


def first_line(path):
    """What the module is: its header's first line, "# <name> — <what>."."""
    l = open(path).readline()
    what = l.lstrip("# ").split(" — ", 1)[-1].strip().rstrip(".")
    return what if what.split(" ")[0].endswith(",") else what[:1].upper() + what[1:]


def scan(repo):
    found = {}
    for top in ("modules", "matrix", "profiles"):
        for root, dirs, files in os.walk(os.path.join(repo, top)):
            rel_root = os.path.relpath(root, repo)
            if rel_root.startswith("modules/android") or "/." in "/" + rel_root:
                continue
            for name in files:
                if not name.endswith(".nix") or name == "TEMPLATE.nix":
                    continue
                f = os.path.join(rel_root, name)
                kind, l = header(os.path.join(repo, f))
                if kind == "use":
                    m = USE_RE.search(l)
                    if not m:
                        continue
                    target = m.group(1)
                elif kind == "change":
                    target = f
                else:
                    continue
                found[target] = {
                    "path": target,
                    "entry": f,
                    "kind": "hm" if ("home-manager" in l or target.startswith("modules/home-manager")
                                     or target.startswith(("profiles/home", "matrix/home"))) else "nixos",
                    "importable": kind == "use",
                    "desc": first_line(os.path.join(repo, f)),
                }
    entries = {m["entry"] for m in found.values()}
    for m in found.values():
        # A module's own files: its file, or everything in its folder that is
        # not another module (synapse/whatsapp.nix is one of its own).
        if m["path"].endswith(".nix"):
            own = [m["path"]]
        else:
            own = []
            for root, _, files in os.walk(os.path.join(repo, m["path"])):
                for name in files:
                    f = os.path.relpath(os.path.join(root, name), repo)
                    if name.endswith(".nix") and (f == m["entry"] or f not in entries):
                        if not any(f.startswith(o["path"] + "/") and o is not m and len(o["path"]) > len(m["path"])
                                   for o in found.values()):
                            own.append(f)
        m["files"] = sorted(own)
        prefixes = set()
        for f in own:
            text = open(os.path.join(repo, f)).read()
            app = re.search(r'\bappName = "([^"]+)";', text)
            for p in OPT_RE.findall(text):
                if app:
                    p = p.replace("${appName}", app.group(1))
                # Only real roots: `options.url` inside an entry's own
                # submodule is not a setting of the host.
                if "${" not in p and "<" not in p and p.split(".")[0] in ("services", "programs", "hardware", "home", "networking", "matrix"):
                    prefixes.add(p)
        m["prefixes"] = sorted(prefixes)
    return sorted(found.values(), key=lambda m: m["path"])


if len(sys.argv) > 1 and sys.argv[1] == "scan":
    json.dump(scan(sys.argv[2]), sys.stdout, indent=1)
    sys.exit(0)

DUMP = json.load(open(sys.argv[2]))
MODULES = json.load(open(sys.argv[3]))
REPO = sys.argv[4]


# --------------------------------------------------------------------------
# Never print a secret: collect every value the vault's copy holds.
# --------------------------------------------------------------------------

def collect(value, out):
    """Every value that is private: credentials, long ids and tokens, emails."""
    if isinstance(value, dict):
        # Also redact credentials stored as { key, expire }.
        if set(value) == {"key", "expire"}:
            out.add(str(value["key"]))
        for v in value.values():
            collect(v, out)
    elif isinstance(value, list):
        for v in value:
            collect(v, out)
    elif isinstance(value, str):
        # Token- or id-like (long, no spaces) or an email address. Plain words
        # ("desktop", "linux") are not secrets and would match everywhere.
        if (len(value) >= 16 and " " not in value) or "@" in value:
            out.add(value)


secrets = set()
hosts = {}

# Every value of the vault's copy (matrix/helpers/vault.nix), where the secrets
# and settings come from: its tokens, ids and emails (the tailnet's name among
# them), and every password and key, short or long. Without the copy there is
# nothing to hide them by, so nothing is written.
vault_copy = os.environ.get("MATRIX_VAULT_FILE") or "/run/matrix-vault/vault.json"
try:
    vault_items = json.load(open(vault_copy)).get("items", {})
except (OSError, ValueError):
    sys.exit("render.py: there is no copy of the vault at %s (nx-vault pull fetches it). The templates are public "
             "and what they must hide comes from it, so nothing was written." % vault_copy)
for item in vault_items.values():
    collect(item, secrets)
    for private in (item.get("password"), item.get("key")):
        if isinstance(private, str) and private:
            secrets.add(private)

# Private notes contain JSON inside the hidden settings field. Redact the
# individual strings too, including short device IDs and location coordinates.
def private_strings(value):
    if isinstance(value, dict):
        for child in value.values():
            yield from private_strings(child)
    elif isinstance(value, list):
        for child in value:
            yield from private_strings(child)
    elif isinstance(value, str):
        yield value


for name in ("config-accounts", "config-services", "config-desktop",
             "matrix-system-accounts", "matrix-system-services", "matrix-desktop-settings"):
    if name not in vault_items:
        continue
    try:
        private = json.loads(vault_items[name]["settings"])
        if not isinstance(private, dict):
            raise ValueError
    except (KeyError, ValueError, TypeError):
        sys.exit(f"Check {name}.settings before generating public templates.")
    collect(private, secrets)
    secrets.update(s for s in private_strings(private) if any(c.isdigit() for c in s))
    if name in ("config-accounts", "matrix-system-accounts"):
        secrets.update(private.get("mailboxes", {}))
        secrets.update(private.get("legacyNames", {}))
        secrets.update(private.get(k, "") for k in ("primary", "secondary", "musicBot"))

# The machines' data: their vault notes host-<name> (setup-vault-hosts.sh made them), each machine's user
# and address.
for item_name, item in vault_items.items():
    if item_name.startswith(("host-", "matrix-host-")) and isinstance(item, dict):
        # The build copy has already stripped JSONC comments. Use the same
        # effective name and address as vault.nix when redacting defaults.
        settings = json.loads(item.get("settings", "{}"))
        collect(settings, secrets)
        hosts[item_name.removeprefix("matrix-").removeprefix("host-")] = {
            "user": {"name": settings.get("user", {}).get("name", item.get("user"))},
            "ssh": {"ip": settings.get("host", {}).get("ip", item.get("ip"))},
        }

# A blank or tiny value (an empty key, a port number) would match everything.
secrets = {s for s in secrets if len(s) >= 4}

# Replacements that keep a default readable: /home/sam -> ~, host -> <host>.
readable = []
for name, data in hosts.items():
    user = (data.get("user") or {}).get("name")
    ip = (data.get("ssh") or {}).get("ip")
    if user:
        readable.append(("/home/" + user, "~"))
    if ip:
        readable.append((ip, "<tailscale-ip>"))
suffix_re = re.compile(r"\b[a-z0-9-]+\.tail[0-9a-f]+\.ts\.net\b")
names = sorted(hosts, key=len, reverse=True)
# User names as a whole value ("sam"), so a template reads the same whichever
# host made it. Only a whole value: the shortest are also parts of words.
users = {(data.get("user") or {}).get("name") for data in hosts.values()} - {None, ""}


def clean(text):
    if text is None:
        return None
    for old, new in readable:
        text = text.replace(old, new)
    text = suffix_re.sub("<host>.<tailnet>.ts.net", text)
    for name in names:
        text = re.sub(r"\b%s\b" % re.escape(name), "<host>", text)
    for user in users:
        text = text.replace('"%s"' % user, '"<user>"')
    for s in secrets:
        if s in text:
            return "<from secrets>"
    return text


# --------------------------------------------------------------------------
# One short, plain line per option.
# --------------------------------------------------------------------------

def short(desc):
    text = " ".join((desc or "").split())
    text = text.replace("`", "")
    # Markdown emphasis (*word*) loses its stars; a lone * (a wildcard) stays.
    text = re.sub(r"\*(\w[^*]*?\w|\w)\*", r"\1", text)
    m = re.match(r"Whether to enable (.*?)\.?$", text)
    if m:
        what = m.group(1)
        # "Docker daemon and CLI" reads fine alone; "the fingerprint reader" needs a verb.
        text = what if what[:1].isupper() else "Turn on " + what
    # The first sentence: up to ". " / "? " followed by a capital, or the end.
    # "e.g." and "i.e." are not ends of sentences.
    guarded = text.replace("e.g.", "e\x00g\x00").replace("i.e.", "i\x00e\x00")
    m = re.match(r"(.+?[.?!])(\s+[A-Z(\"]|$)", guarded)
    if m:
        text = m.group(1).replace("\x00", ".")
    text = text.rstrip(".")
    if len(text) > MAX_DESC:
        text = text[: MAX_DESC - 1].rsplit(" ", 1)[0] + "…"
    return clean(text) or ""


def value(opt):
    d = opt.get("default")
    if d is None:
        return "…"      # no default: must be set
    d = clean(" ".join(d.split()))     # one line, however it was written
    # defaultText that is prose rather than Nix ("user.name from secrets…").
    looks_nix = d[:1] in '"[{(<~' or d[:1].isdigit() or d.split(" ")[0] in ("true", "false", "null", "with", "pkgs") or d.startswith("pkgs.")
    if not looks_nix and re.search(r"[a-z]{3,} [a-z]{2,}", d):
        return "<" + d + ">"
    return d


def visible(opt):
    return not (opt.get("internal") or opt.get("readOnly") or opt.get("visible") is False)


def line(indent, left, desc, commented=True):
    head = indent + ("# " if commented else "") + left
    if not desc:
        return head
    pad = COMMENT_COLUMN - len(head)
    return head + (" " * pad if pad >= 2 else "  ") + "# " + desc


def option_lines(indent, rel, opt):
    """The option, plus the fields of each entry for list/attrs options."""
    out = [line(indent, "%s = %s;" % (rel, value(opt)), short(opt.get("desc")))]
    subs = [s for s in opt.get("sub") or [] if visible(s)]
    if subs:
        kind = "each entry" if opt.get("type", "").startswith("list") else "each named entry"
        out.append(indent + "#   %s has:" % kind)
        for s in sorted(subs, key=lambda s: s["path"]):
            out.append(line(indent, "    %s = %s;" % (s["path"], value(s)), short(s.get("desc"))))
            for s2 in sorted([x for x in s.get("sub") or [] if visible(x)], key=lambda x: x["path"]):
                out.append(line(indent, "      %s.%s = %s;" % (s["path"], s2["path"], value(s2)), short(s2.get("desc"))))
    return out


# --------------------------------------------------------------------------
# Every option to the module whose file declares it.
# --------------------------------------------------------------------------

def owner_of(opt, kind):
    for d in opt.get("decls") or []:
        for m in MODULES:
            if m["kind"] == kind and (d == m["path"] or d in m["files"]):
                return m
    return None


OPTIONS = {}            # module path -> [option]
for kind, opts in (("nixos", DUMP["nixos"]), ("hm", DUMP["hm"])):
    for opt in opts:
        if not visible(opt):
            continue
        m = owner_of(opt, kind)
        if m:
            OPTIONS.setdefault(m["path"], []).append(opt)

GROUPS = [
    # (title, kind, path prefixes)
    ("Hardware", "nixos", ["modules/system/hardware/"]),
    ("System apps", "nixos", ["modules/system/apps/"]),
    ("System services", "nixos", ["modules/system/services/", "modules/system/mounts/", "modules/system/rules/"]),
    ("Server apps", "nixos", ["modules/server/"]),
    # The Matrix system: what every machine's matrix command, logs, syncs and vault stand on.
    ("Matrix system (matrix/system)", "nixos", ["matrix/system/"]),
    ("Matrix system (matrix/home)", "hm", ["matrix/home/"]),
    ("Apps", "hm", ["modules/home-manager/apps/"]),
    ("Services", "hm", ["modules/home-manager/services/"]),
    ("Desktop and programs", "hm", ["modules/home-manager/desktop/", "modules/home-manager/programs/"]),
    ("Package sets (profiles/home)", "hm", ["profiles/home/"]),
    ("Every user", "hm", ["modules/home-manager/"]),
]


def group_of(m):
    for title, kind, prefixes in GROUPS:
        if m["kind"] == kind and any(m["path"].startswith(p) for p in prefixes):
            return title
    return None


def in_group(title):
    return [m for m in MODULES if group_of(m) == title]


def rule(indent, title, width=70):
    return indent + "# ── %s " % title + "─" * max(3, width - len(indent) - len(title))


def module_rule(indent, path):
    return indent + "# ---- %s " % path + "-" * max(3, 66 - len(indent) - len(path))


def settings(indent, modules):
    out = []
    for m in modules:
        opts = sorted(OPTIONS.get(m["path"], []), key=lambda o: o["path"])
        if not opts:
            continue
        out.append("")
        out.append(module_rule(indent, m["path"]))
        if m["path"] == "modules/home-manager/desktop/main":
            out.extend(indent + "# " + line for line in [
                "Hyprland starts by default. After logout press F3 for Umbriel or Niri.",
                "All three use these screen scales and Super+0 for the external display.",
                "Hyprland and Umbriel use Super+Ctrl+J/K for the previous/next workspace.",
                "In Niri, Super+Ctrl+H/L changes workspaces and Super+Ctrl+J/K changes columns.",
                "Super+Delete force-stops the busiest CPU process. Add Shift for resident RAM.",
                "Preview with emergency-interrupt cpu --dry-run or emergency-interrupt memory --dry-run.",
                'programs.desktop.monitors = { "eDP-1" = 1.6; "DP-2" = 1; "*" = 1.6; };',
                'programs.desktop.primaryMonitor = "eDP-1";',
                'programs.desktop.workspaces."10" = "DP-2";',
            ])
        for opt in opts:
            out.extend(option_lines(indent, opt["path"], opt))
    return out


def imports(indent, title, modules):
    out = ["", rule(indent, title)] if title else []
    for m in modules:
        # What every machine imports already (EVERY_MACHINE) is not offered again.
        if m["importable"] and m["path"] not in EVERY_MACHINE:
            out.append(line(indent, "../../%s" % m["path"], clean(m["desc"])))
    return out


# What every machine imports, uncommented in the template: the modules the
# "Every machine" settings below need.
EVERY_MACHINE = {
    "modules/system/rules/sudo-rules.nix",
    "matrix/system/nx-vault",
    "matrix/system/machine.nix",
    "matrix/system/system-helper",
    "modules/home-manager/firewall.nix",
}

# The settings every machine has, written in each host file (the hosts read
# alike here and there): the main user, time, language, keyboard, boot, Nix,
# the base tools, the network, the firewall's home-manager ports, and
# home-manager itself.
EVERY_MACHINE_SETTINGS = r'''
  # ── Every machine ───────────────────────────────────────────────────────
  # What all the machines have.

  # Create a private key with matrix vault key add demo --generate hex:64.
  # Use vault."key-demo".key in the service. Refresh it with matrix vault create-key demo.
  # matrix config <name> uses the local vault copy. Run matrix vault pull to see changes made elsewhere.
  # Run matrix config <name> --pick to choose a section with fzf.
  # Run matrix config <name> --nvim to edit several files. Enter opens one.
  # Press Backspace or - in Normal mode to see all configs again with unsaved edits intact.
  # Use :wqa to save all edits together or :cq to cancel the session.
  # Run matrix config <name> main/matrix to edit host, user and matrix.machine settings.
  # Set top-level "enabled": false to exclude this host from Matrix. Rebuild active peers.
  # Under host, "adbKey-vault": "key-<name>-adb" reads only the public key in pub.
  # Under user, "password-vault": "key-<name>-password" uses this host's stored password.
  # Use "hashedPassword-vault": "key-<name>-hashed-password" for a stored hash.
  # Run matrix config <name> main/host to edit the root Nix module.
  # After mounting a music disk by UUID, choose its artist tree in storage-manager.
  # Example for the home module: services.storage-manager.music.artistsPath = "/mnt/ssd/Musics/Artists";
  # For the one-time copy on mjolnir, see scripts/music-ssd.py and the README.
  # The optional ext4 preparation step erases the selected NTFS partition after confirmation.
  # From the development checkout, run bash scripts/prepare-music-ssd.sh --on-mjolnir /mnt/empty-ssd.
  # With the SSD mounted, import modules/server/music-gateway for tailnet OpenSubsonic clients.
  # services.music-gateway = { user = "riley"; requestUsers = [ "riley" ]; };
  # On the vault server, this also allows requests by the shared login-server-admin account.
  # The music disk stays mounted. Other drives retain their idle timers.
  # In matrix/system/security-manager, set "proton-key-vault" to "key-wireguard-proton-demo"
  # to use that vault item for automatic Proton VPN on untrusted Wi-Fi.
  # Store the full Proton .conf in the item's hidden config field. A key pair alone lacks the endpoint.
  # Set "protonAutoConnect" to false for direct Wi-Fi by default. Monitor can override it.
  # Run matrix config <name> modules/home-manager/apps/glab and set "token-vault" to "key-demo".
  # Set "enabled" to false to keep its settings without the import. Save with :wq.
  # The editor previews new options. The next matrix build updates all saved modules.
  # In system/security-manager, "bootBackfill": null inherits from main/host or defaults to 10.

  # What kind of machine this is (matrix/system/machine.nix), in plain values: the flake and the
  # other machines read it straight from this file. system: "nixos", "android" (a phone) or "nix";
  # architecture: "x86_64" or "aarch64".
  matrix.machine = {
    system = "nixos";
    architecture = "x86_64";
    access = "all";   # the machines it may reach: "all", "none", or a list like [ "mjolnir" ]
    # To approve sudo here with the laptop's reader, import matrix/system/fingerprint-sudo on both.
    # Run matrix vault create-key fingerprint-sudo on the laptop before rebuilding this server.
    # sudoReaders = [ "laptop" ];
    batteryExist = false;
    consumableNetwork = false;
    sync = { continueOnMobileData = true; continueOnBattery = true; minBatteryPercent = 0; };
  };

  # What the other machines read, plain values in matrix.machine too: its Syncthing folders by id (a folder
  # syncs between every machine that lists the same id, each at its own path), the rsync pairs and borg
  # backups it runs, and its named logs. Paths are written out in full (homeOf: another machine's home).
  # matrix.machine.syncthing = {
  #   claude = { path = "${home}/.claude/"; ignore = [ "/.credentials.json" ]; };
  # };
  # matrix.machine.sync.pairs = [
  #   {
  #     name = "<name>-pictures-to-mjolnir";
  #     source = { path = "${home}/Pictures"; };
  #     target = { host = "mjolnir"; path = "${homeOf "mjolnir"}/Storage/Pictures"; };
  #     interval = "1h";
  #   }
  # ];
  # matrix.machine.logs.logPaths = [ { name = "sync-backup"; path = "${home}/.local/share/matrix/<name>-sync_backup_logs.json"; } ];

  # Run matrix shell config in a Matrix checkout or use
  # matrix shell config --path Matrix/branches/main to edit that branch.
  # The host's ~/Matrix stays read-only at /sandbox/Matrix for comparison.
  # Inside, use system-helper hosts and system-helper journalctl -b -p err.
  # Read a host file with system-helper read /etc/os-release. It prints a private
  # copy's path and also works for files on mounted devices in the path picker.
  # curl, Git and glab can reach public sites on ports 80 and 443.
  # Try curl -fsSI https://example.org/ inside the config shell.
  # For an allowed phone, use system-helper --host PHONE sm list-volumes all
  # or system-helper --host PHONE adb nixup log mpd over an existing ADB connection.
  # Remote checks follow matrix.machine.access. Apply live repairs on the host.
  # To allow screenshots and launcher checks for one reachable phone on this computer,
  # matrix.systemHelper.androidUi = [ "logos" ];
  # In the config shell, system-helper --host logos adb screenshot prints a private PNG path.

  # Import ../../matrix/system/matrix-test for on-demand NixOS test guests.
  # services.test-vm.user = user;
  # services.test-vm.peers.builder = { inherit (net.peers.builder) ip user sshPort; };
  # matrix-test build uses a headless VM. Request a desktop with matrix-test start desktop.
  # On a graphical host, matrix-test view --pick shows running desktops on trusted hosts.
  # The viewer opens in the background. Add --log to keep it in the terminal and see logs.
  # Closing the shell that started the guest frees it and preserves its disk.

  # With matrix/system/matrix, `ls | matrix-copy` or `matrix-copy < file.md`
  # copies here and to available clipboards on trusted machines that allow
  # each other access through matrix.machine.access. Ordinary copies from
  # tools such as `gh` and `ls | xsel --clipboard --input` use the same group.
  #
  # `matrix build mjolnir --stop` stops any build, update, security update or
  # cleanup on mjolnir. All four commands accept --stop and protect installation.
  # `matrix build mjolnir --stop-force` can leave the system partly configured.
  #
  # With matrix/system/matrix, `matrix clean --report` shows space by category.
  # Preview routine cleanup with `matrix clean --dry-run`. It collects unused
  # Nix files, deduplicates the store, applies temporary-file rules and removes
  # dangling Docker images and eligible build cache older than seven days.
  # `matrix clean --deep` also removes unused tagged images, Nix generations
  # older than 30 days and archived logs beyond 14 days or 1G. Only a local
  # deep cleanup permanently empties home Trash on the system disk.
  # `matrix clean --openshell` lets you review and select obsolete environments.
  # Both modes accept --dry-run. The timer runs routine cleanup only.
  # Cleanup defers during builds, updates, activation and Docker imports.
  # The timer retries each minute while the disk is full and keeps Trash.
  # If space is low before a build, collect only unreferenced Nix files.
  # services.matrix.minBuildFreeGiB = 15;
  # To check / every minute and clean locally once usage goes above 94%, set
  # services.matrix.cleanAbovePercent = 94;

  # List local Wi-Fi, Bluetooth, audio devices and Tailscale state.
  # matrix connections --json
  # Stream local panel readings as JSON lines every two seconds.
  # matrix monitor --bar --json
  # Preview a paused security schedule alongside a running job.
  # matrix monitor --bar --json --demo
  # Follow Caffeine on one reachable device. Add --demo for one offline sample.
  # matrix monitor --caffeine --host logos --json
  # Read local CPU, GPU and battery temperatures in Celsius for a panel.
  # matrix monitor --temperatures --json
  # Follow FCT progress and new file changes across hosts. Add --demo for sample jobs.
  # matrix monitor --tab files --json
  # List the commands available on each connected machine, including phones.
  # matrix monitor --tab commands --json
  # In `matrix monitor --tab security`, Outside shows where port knocks
  # arrived and the MAC addresses recorded on the local link. No fix yet
  # lists open reports, then recent security updates in green.
  # The timer waits under resource pressure and defers expensive local builds.
  # Skip scheduled checks for one hour with matrix security-update --pause
  # or four hours with --pause 4. Use --status to check and --resume to end it.
  # Review matrix security-update --log and run matrix security-update by hand
  # if a fix keeps waiting for the binary cache.
  # services.matrix.securityUpdates.enable = true;

  # The system Nix daemon runs local builders separately from pmc.slice.
  # To reduce parallelism further on a small host, override these defaults.
  # nix.settings.max-jobs = 2;
  # nix.settings.cores = 4;
  # systemd.services.nix-daemon.serviceConfig = {
  #   CPUQuota = "800%";
  #   MemoryHigh = "25%";
  #   MemoryMax = "40%";
  #   MemorySwapMax = "4G";
  # };

  # The main user: its name and password from the vault (the item
  # host-<name>), its full name from its vault note host-<name>. A plain password
  # lands in /nix/store as it is, where every program on the machine can
  # read it: fine on a machine only you use. A machine on the open internet
  # takes hashedPassword instead (`mkpasswd -m yescrypt`).
  users.users.${user} = {
    isNormalUser = true;
    description = me.fullName or "";   # the full name, from its vault note
    # networkmanager: change Wi-Fi. wheel: may use sudo. adbusers: may talk
    # to Android phones over USB (below).
    extraGroups = [ "networkmanager" "wheel" "adbusers" ];
    shell = pkgs.zsh;
    # Its services run without a login: user services start at boot and
    # survive logout, like system services.
    linger = true;
    password = vault."host-<name>".password;
    # uid = 1001;   (a fixed user id, when a drive's mount options need one)
  };
  programs.zsh.enable = true;   # the user's shell, enabled system-wide too

  # Android phones over USB: systemd's 70-uaccess.rules marks every adb and
  # fastboot device (ID_DEBUG_APPLIANCE) but gives it only to whoever sits
  # at the screen, so over SSH adb gets "Access denied". The adbusers group
  # (gone from NixOS with programs.adb) may open them too, from any login.
  users.groups.adbusers = { };
  services.udev.extraRules = ''
    SUBSYSTEM=="usb", ENV{ID_DEBUG_APPLIANCE}=="android", MODE="0660", GROUP="adbusers"
  '';

  # Time, language, keyboard: menus and messages in English; dates, numbers,
  # money and paper sizes the Turkish way (every LC_* but the language).
  time.timeZone = "Europe/Istanbul";
  i18n.defaultLocale = "en_US.UTF-8";
  i18n.extraLocaleSettings = lib.genAttrs [
    "LC_ADDRESS" "LC_IDENTIFICATION" "LC_MEASUREMENT" "LC_MONETARY" "LC_NAME"
    "LC_NUMERIC" "LC_PAPER" "LC_TELEPHONE" "LC_TIME"
  ] (_: "tr_TR.UTF-8");
  console.keyMap = "trq";
  services.xserver.xkb = lib.mkIf config.services.xserver.enable { layout = "tr"; variant = ""; };   # a desktop's keyboard

  # Boot: systemd-boot, on UEFI.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  # Nix and packages.
  nix.package = pkgs.nix;
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  nixpkgs.config.allowUnfree = true;   # Nvidia, Discord, Steam, …
  # Small tools for root and every user; everything else belongs in a
  # home-manager profile. moreutils is here for `sponge`, which the
  # fingerprint (gxfp) setup steps use to write the vault in place.
  environment.systemPackages = with pkgs; [ git vim neovim unzip curl wget htop moreutils ];
  # Lets downloaded, non-Nix programs run (Mason's language servers in nvim,
  # prebuilt SDK tools). These two libraries are what they need.
  programs.nix-ld.enable = true;
  programs.nix-ld.libraries = with pkgs; [ stdenv.cc.cc.lib zlib ];
  programs.ssh.startAgent = true;   # one SSH agent per login, so a key is typed once per session

  # Network: random MAC addresses on Wi-Fi and cable, so networks cannot
  # track this machine across visits.
  networking.networkmanager = {
    enable = true;
    wifi.macAddress = "random";
    ethernet.macAddress = "random";
  };
  # The ports the user's home-manager apps ask for (KDE Connect, Syncthing,
  # …, modules/home-manager/firewall.nix): a home-manager module cannot open
  # the firewall itself.
  networking.firewall = {
    inherit (config.home-manager.users.${user}.networking.firewall)
      allowedTCPPorts allowedUDPPorts allowedTCPPortRanges allowedUDPPortRanges;
  };

  # Home-manager runs for the main user; its apps, services and profiles are
  # in home-manager.users.${user} at the end.
  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    backupFileExtension = "backup-$(date +%Y%m%d)";
    extraSpecialArgs = { inherit inputs system pkgs-unstable hostName; };
  };
'''.strip("\n").split("\n")


# --------------------------------------------------------------------------
# templates/TEMPLATE.nix
# --------------------------------------------------------------------------

def host_template():
    o = [
        "# templates/TEMPLATE.nix — every module this repo has, and its settings.",
        "#",
        "# How to use it:",
        "#   1. Copy this file to hosts/<name>/default.nix, and make its vault note",
        "#      host-<name> (setup-vault-hosts.sh, or in Bitwarden with the fields",
        "#      of the others). Replace <name> throughout this copy.",
        "#   2. Uncomment the imports this machine uses: an imported module is on,",
        "#      and brings what it needs with it.",
        "#   3. Uncomment a setting only to change it, and only for an imported",
        "#      module. Every line shows the default.",
        "#   4. Run scripts/migrate-hosts.py <name> and verify the vault settings before removing the folder.",
        "#",
        "# Made by scripts/gen-template.sh from the modules themselves — run it",
        "# again after changing a module, instead of editing this file by hand.",
        "# <from secrets> means the default is a private value from the vault, hidden here.",
        "{ config, pkgs, lib, inputs, system, pkgs-unstable, hostName, ... }@args:",
        "",
        "let",
        '  net = (import ../../matrix/helpers/network-helper.nix { }).forHost "<name>";',
        '  user = vault."host-<name>".user;   # the main user: the user of this machine\'s vault item',
        '  home = args.matrixPaths.home or "/home/${user}";',
        "  vault = import ../../matrix/helpers/vault.nix { };   # the vault: vault.<item>.<field> (nx-vault list)",
        '  me = vault."host-<name>";   # this machine\'s data: its vault note (setup-vault-hosts.sh makes it)',
        "  hostData = import ../../matrix/helpers/host-data.nix { };   # every machine's data, from their vault notes",
        '  homeOf = args.matrixPaths.homeOf or (machine: "/home/${hostData.${machine}.user.name}");   # another machine\'s home, from its vault note',
        "in",
        "{",
        "  imports = [",
        "    # Keep hibernation in /etc/nixos/hardware-configuration.nix and disko layouts in /etc/nixos/disk.nix.",
        "",
        rule("    ", "Every machine"),
        "    ../../modules/system/rules/sudo-rules.nix   # passwordless sudo: no rules until services.sudo.rules names sets",
        "    ../../matrix/system/nx-vault                # the vault, fetched before every build (vault.<item> above)",
        "    ../../matrix/system/machine.nix             # what kind of machine this is (matrix.machine below)",
    ]
    for title in ("Matrix system (matrix/system)", "Hardware", "System apps", "System services", "Server apps"):
        o += imports("    ", title, in_group(title))
    o += [
        "  ];",
        "",
        '  networking.hostName = "<name>";                         # also picks its vault note host-<name>',
        "",
    ]
    o += EVERY_MACHINE_SETTINGS
    o += [
        "",
        rule("  ", "Settings of the system modules"),
    ]
    for title in ("Matrix system (matrix/system)", "Hardware", "System apps", "System services", "Server apps"):
        o += settings("  ", in_group(title))
    o += [
        "",
        rule("  ", "The user (home-manager)"),
        "  home-manager.users.${user} = {",
        "    imports = [",
        "      ../../modules/home-manager/firewall.nix                # the ports its apps ask for (opened above)",
    ]
    for title in ("Matrix system (matrix/home)", "Apps", "Services", "Desktop and programs", "Package sets (profiles/home)"):
        o += imports("      ", title, in_group(title))
    o += [
        "    ];",
        "",
        "    home.username = user;",
        "    home.homeDirectory = home;",
        '    home.stateVersion = "25.05";',
        "    programs.home-manager.enable = true;   # the `home-manager` command",
        "",
        rule("    ", "Settings of the home-manager modules"),
    ]
    for title in ("Every user", "Matrix system (matrix/home)", "Apps", "Services", "Desktop and programs"):
        o += settings("    ", in_group(title))
    o += [
        "  };",
        "",
        "  # The NixOS release first installed on this machine. Never change it.",
        '  system.stateVersion = "25.05";',
        "}",
    ]
    return "\n".join(o) + "\n"


# --------------------------------------------------------------------------
# The option list at the end of a module TEMPLATE.nix
# --------------------------------------------------------------------------

def category_list(title, prefixes, kind, what):
    mods = [m for m in MODULES if m["kind"] == kind and any(m["path"].startswith(p) for p in prefixes)]
    o = [GEN_BEGIN,
         "#",
         "# Every %s and its settings, with their defaults and what they do." % what,
         "# A module is on once a host imports it (the path in its header); a setting",
         "# is written in that host only to change it. templates/TEMPLATE.nix shows them",
         "# all in place.",
         "#"]
    for m in mods:
        opts = sorted(OPTIONS.get(m["path"], []), key=lambda x: x["path"])
        o.append(module_rule("", m["path"]))
        o.append("# " + clean(m["desc"]))
        for opt in opts:
            for l in option_lines("", opt["path"], opt):
                o.append(l if l.startswith("#") else "# " + l)
        o.append("#")
    o.append(GEN_END)
    return "\n".join(o) + "\n"


def splice(path, text):
    """Replace the generated list at the end of a module TEMPLATE.nix."""
    full = os.path.join(REPO, path)
    old = open(full).read()
    if GEN_BEGIN in old:
        old = old[: old.index(GEN_BEGIN)].rstrip("\n") + "\n"
    open(full, "w").write(old.rstrip("\n") + "\n\n" + text)


open(os.path.join(REPO, "templates/TEMPLATE.nix"), "w").write(host_template())
splice("modules/server/TEMPLATE.nix",
       category_list("Server apps", ["modules/server/"], "nixos", "server app (modules/server)"))
splice("modules/system/services/TEMPLATE.nix",
       category_list("System services", ["modules/system/services/", "modules/system/mounts/", "modules/system/rules/"],
                     "nixos", "system service (modules/system/services, mounts, rules)"))
splice("modules/home-manager/apps/TEMPLATE.nix",
       category_list("Apps", ["modules/home-manager/apps/"], "hm", "user app (modules/home-manager/apps)"))
missing = sorted({o["path"] for k in ("nixos", "hm") for o in DUMP[k]
                  if visible(o) and not owner_of(o, k)})
print("wrote templates/TEMPLATE.nix and the lists in 3 module templates"
      + ("" if not missing else "; no module found for: " + ", ".join(missing[:10])))
