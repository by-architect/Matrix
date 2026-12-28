# known-hosts-import — files the host keys this user accepted by hand into the
# vault, so every machine trusts them after its next rebuild (./default.nix).
# Run by the known-hosts-import unit.
#
#   known-hosts-import <known_hosts> <known_hosts.managed> <item> <field>
#
# A key accepted by hand is a line of ~/.ssh/known_hosts that the last
# rebuild did not write (~/.ssh/known_hosts.managed holds what it wrote).
# The vault is fetched first (nx-vault pull), so what another machine filed
# meanwhile stays; then the whole list is stored again (nx-vault set): one
# field, every line as JSON. Lines already filed are left alone; nothing is
# ever removed.
# Inside this Nix string, '' is written ''' and ${ is written ''${.
{ pkgs }:

pkgs.writeText "known-hosts-import.py" ''
import json, os, pathlib, subprocess, sys

known, managed = (pathlib.Path(p) for p in sys.argv[1:3])
item, field = sys.argv[3:5]
VAULT_COPY = os.environ.get("MATRIX_VAULT_FILE") or "/run/matrix-vault/vault.json"
VAULT_ACCESS = os.environ.get("MATRIX_VAULT_ACCESS") or "/var/lib/matrix-vault/access.json"
NX_VAULT = "/run/current-system/sw/bin/nx-vault"


def lines(path):
    try:
        text = path.read_text()
    except FileNotFoundError:
        return []
    return [line.strip() for line in text.splitlines()
            if line.strip() and not line.lstrip().startswith("#")]


def nx_vault(*args, stdin=None):
    return subprocess.run([NX_VAULT, *args], input=stdin, text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT)


written = set(lines(managed))
accepted = [line for line in lines(known) if line not in written]
if not accepted:
    sys.exit(0)
if not os.path.exists(VAULT_ACCESS):
    print(f"known-hosts: nx-vault is not set up on this machine (nx-vault setup); "
          f"{len(accepted)} key(s) stay in {known} only")
    sys.exit(0)

# The vault first: a key another machine filed since the last fetch stays.
pulled = nx_vault("pull")
if pulled.returncode != 0:
    print("known-hosts: the vault did not answer, so nothing is filed yet; tried again soon: "
          + pulled.stdout.strip().replace("\n", " ")[-300:])
    sys.exit(1)
try:
    copy = json.loads(pathlib.Path(VAULT_COPY).read_text())
except (OSError, ValueError) as error:
    print(f"known-hosts: cannot read the vault's copy {VAULT_COPY}: {error}")
    sys.exit(1)
items = copy["items"]
names = ("ssh-known_hosts", "matrix-ssh-known-hosts", "known-hosts")
matches = [items[n] for n in (names if item in names else (item,)) if n in items]
if len(matches) > 1 or any("_duplicates" in entry for entry in matches):
    sys.exit("known-hosts: conflicting vault items. Resolve them before saving keys.")
kept = matches[0].get(field) if matches else None
hosts = json.loads(kept) if kept else []
new = [line for line in dict.fromkeys(accepted) if line not in hosts]
if not new:
    sys.exit(0)
hosts.extend(new)

rendered = json.dumps(hosts, ensure_ascii=False)
json.loads(rendered)  # never store what cannot be read back
stored = nx_vault("set", item, field, "--expire", "never", stdin=rendered)
if stored.returncode != 0:
    print("known-hosts: nx-vault set failed; tried again soon: " + stored.stdout.strip().replace("\n", " ")[-300:])
    sys.exit(1)

names = ", ".join(sorted({line.split()[0] for line in new}))
print(f"known-hosts: filed {len(new)} key(s) into the vault ({item}): {names}; "
      "every machine trusts them after its next rebuild")
''
