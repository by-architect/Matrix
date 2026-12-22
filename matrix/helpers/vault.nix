# vault — the Bitwarden vault, as vault.<item>.<field>: the secrets a module or host needs, from one place.
#
# How it works:
#   1. nx-vault (matrix/system/nx-vault) fetches every item of the vault before each build (nx-rebuild-*,
#      install.sh) into /run/matrix-vault/vault.json, in memory only. This file reads that copy.
#   2. vault.<item> is the item with that name in the vault, and every item has the same field names:
#        user  mail  password  key  pub  id  host  port  url  urls  expire  generate  totp  notes
#      whatever the item calls them itself (nx-vault's COMMON says which name counts as which: "API key",
#      "Token" and "Client secret" are all key), and name, kind (login, note, card, identity, ssh) and folder.
#      A card has cardholder, brand, number, expMonth, expYear and code (its expire: its month's last day).
#      An SSH key item has key (the private key), pub and fingerprint. Its other fields keep their own names, in
#      camelCase ("Recovery code" is recoveryCode). port is a number; expire is "YYYY-MM-DD", "never" or
#      "unknown". A field the item does not have is missing: `vault.mega1.port or 443`. A long value split over
#      several fields of the item (<name>#1, <name>#2, …) is one value here.
#   3. vault.blocks.<name>: several accounts of one service used together, as one list, like the Mega
#      accounts of one cloud disk: the items that share one name (six logins called mega.nz, in the order of
#      their user), or the items <name>1, <name>2, … (or <name>-1, …), in order. One added to the vault joins
#      its block at the next build. vault.<name> itself, for a shared name, stops the build: which one?
#      vault."<name>/<user>" is one of them, by its user: vault."github.com/example-user".
#   4. vault.expiries: the name, expire and generate of each item that says when it expires (never the secret),
#      for `matrix health check-secrets`. vault.fetched and vault.server: when, and from which vault, the copy
#      came. vault.json "<item>" "<field>": a list kept as JSON in one field (the Wi-Fi networks, the sudo rules),
#      read as Nix. vault.items.<item> reaches an item whose name is one of these.
#   5. Reading it needs --impure (every build here has it, for /etc/nixos/hardware-configuration.nix). A build
#      that reads the vault without a copy (a plain nixos-rebuild, not nx-rebuild-*) stops and says why.
#      `import …/vault.nix { optional = true; }` has no items then, for what can do without the vault.
#   Two items with one name are an error only where vault.<name> is read; vault.blocks.<name> has them all.
#
# Use it:      vault = import …/matrix/helpers/vault.nix { };   then vault.mega1.password
# It needs nothing passed in (not even lib), so any file can import it.
{ optional ? false }:

let
  given = builtins.getEnv "MATRIX_VAULT_FILE";   # tests; a build under sudo has no such variable
  file = if given != "" then given else "/run/matrix-vault/vault.json";
  # Pure evaluation has no clock, and may read no file outside the flake.
  impure = builtins ? currentTime;
  found = impure && builtins.pathExists file;
  data = if found then builtins.fromJSON (builtins.readFile file) else { };
  # Copies before version 2 (blocks of names, not of items) do not hold what this code reads.
  current = (data.version or 0) >= 2;
  present = found && current;

  # A copy from an nx-vault before version 3 (the one a machine has installed until it is built with a newer
  # one, and which every nx-rebuild-* there fetches with) has a long value's pieces as fields <name>1, <name>2, …
  # (name#1, name#2, … in camelCase). They are joined here as nx-vault joins them now, and a field named
  # … port (imapPort) is a number, as nx-vault makes it now.
  joinPieces = value:
    let
      ports = builtins.listToAttrs (map (n: { name = n; value = builtins.fromJSON value.${n}; })
        (builtins.filter (n: builtins.match ".*[pP]ort" n != null && builtins.isString value.${n}
          && builtins.match "[0-9]+" value.${n} != null) (builtins.attrNames value)));
      piece = n: builtins.match "(.*[A-Za-z])1" n;
      bases = builtins.filter (b: b != null && !(value ? ${b}) && value ? "${b}2")
        (map (n: let m = piece n; in if m == null then null else builtins.head m) (builtins.attrNames value));
      last = base: i: if value ? "${base}${toString (i + 1)}" then last base (i + 1) else i;
      joined = base: builtins.concatStringsSep "" (builtins.genList (i: value."${base}${toString (i + 1)}") (last base 1));
    in
    value // ports // builtins.listToAttrs (map (base: { name = base; value = joined base; }) bases);
  old = (data.version or 0) < 3;

  item = name: value:
    if value ? _duplicates
    then throw "vault: ${toString value._duplicates} items in the vault are called \"${name}\": rename all but one, or take them all as vault.blocks.\"${name}\"."
    else if old then joinPieces value
    else value;
  # A machine can rebuild before, during or after the rename, even from an older backup.
  # Leave the actual cache, expiry list and browser logins alone. Resolve aliases only at lookup time.
  # The private alias list preserves older mail and server login names during migration.
  sharedNames = import ../system/nx-vault/vault-script.nix { namesOnly = true; };
  accountSettings = data.items."matrix-system-accounts".settings or "{}";
  privateNames = (builtins.fromJSON accountSettings).legacyNames or { };
  allowed = name:
    builtins.match "(mail|server)-[A-Za-z0-9_-]+" name != null
    && builtins.match "matrix-(mail|server)-[a-z0-9_-]+" privateNames.${name} != null
    && !(sharedNames ? ${name}) && !(builtins.elem privateNames.${name} (builtins.attrValues sharedNames));
  names = sharedNames // builtins.listToAttrs (map (name: { inherit name; value = privateNames.${name}; })
    (builtins.filter allowed (builtins.attrNames privateNames)));
  withNames = raw:
    let
      groups = builtins.groupBy (n: names.${n} or n) (builtins.attrNames raw);
      resolve = name: matches:
        if builtins.length matches == 1 then raw.${builtins.head matches}
        else throw "vault: conflicting names for ${name}. Check the old and new items in Vaultwarden.";
      currentNames = builtins.mapAttrs resolve groups;
      aliases = builtins.filter (n: currentNames ? ${names.${n}}) (builtins.attrNames names);
    in currentNames // builtins.listToAttrs (map (n: { name = n; value = currentNames.${names.${n}}; }) aliases);
  items = withNames (builtins.mapAttrs item (data.items or { }));

  helpers = {
    inherit items;
    available = present;
    # A field that holds a list as JSON (the Wi-Fi networks, the sudo rules: what is private but is no single
    # secret), read as Nix. `nx-vault set <item> <field>` stores one. A missing item or field stops the build and
    # says so, so nothing is built with an empty list by mistake.
    json = name: field:
      let v = items.${name} or null; in
      if v != null && v ? ${field} then builtins.fromJSON v.${field}
      else throw "vault: there is no item \"${name}\" with a field \"${field}\" (a list kept as JSON). Store it with: nx-vault set ${name} ${field}   (the JSON on stdin), then run nx-vault pull.";
    blocks = withNames (data.blocks or { });
    expiries = data.expiries or [ ];
    fetched = data.fetched or null;
    server = data.server or null;
  };

  # This checkout's nx-vault program is the text of its vault-script.nix.
  readProgram = "nix-instantiate --store dummy:// --eval --strict --raw --argstr file "
    + "${toString ../system/nx-vault/vault-script.nix} -E '{ file }: import (/. + file) { }' > /tmp/nx-vault.py";
  fetch = "${readProgram} && NX_VAULT_TOOL=/tmp/nx-vault.py nx-vault pull";
  # Where nx-vault is not installed yet: the program run by a Python that has its libraries (cryptography,
  # argon2-cffi), from the nixpkgs this checkout's flake.lock pins (the store copy, or one download).
  pinned = (builtins.fromJSON (builtins.readFile ../../flake.lock)).nodes.nixpkgs.locked.rev;
  bootstrap = "${readProgram} && nix --extra-experimental-features 'nix-command flakes' shell --impure --expr "
    + "'(builtins.getFlake \"github:NixOS/nixpkgs/${pinned}\").legacyPackages.\${builtins.currentSystem}"
    + ".python3.withPackages (ps: [ ps.cryptography ps.argon2-cffi ])' --command python3 -I /tmp/nx-vault.py pull";
  why =
    if !impure
    then "the build is not --impure, so it may not read ${file}."
    else if found
    then "its copy (${file}) was made by an older nx-vault. Fetch it again with this checkout's: ${fetch}"
    else "there is no copy of it: ${file}. nx-rebuild-* and install.sh fetch it first (matrix vault pull); "
      + "a plain nixos-rebuild does not. Run matrix vault pull (nx-vault pull where there is no matrix command), "
      + "or build with nx-rebuild-*. On a machine not yet "
      + "built with nx-vault: ${bootstrap}";
in
if present || optional
then items // helpers
else throw "vault: this build reads the vault (vault.<item> in a module or host), but ${why}"
