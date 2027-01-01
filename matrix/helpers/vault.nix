# vault — the Bitwarden vault, as vault.<item>.<field>: the secrets a module or host needs, from one place.
#
# How it works:
#   1. matrix build, matrix update and install.sh use nx-vault to fetch the vault into
#      /run/matrix-vault/vault.json, in memory only. This file reads that copy.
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
#      that reads the vault without a copy (a plain nixos-rebuild) stops and says why.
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

  # A copy from an nx-vault before version 3 has a long value's pieces as fields <name>1, <name>2, …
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
  # Item names start with what the item is: host- login- ssh- server- service- key- config-. A machine can
  # rebuild before, during or after the rename, even from an older backup, so every older name still finds its
  # item here. The cache itself, the expiry list and the browser's logins keep the real names.
  sharedNames = import ../system/nx-vault/vault-script.nix { namesOnly = true; };
  accountSettings = data.items."config-accounts".settings or data.items."matrix-system-accounts".settings or "{}";
  givenNames = (builtins.fromJSON accountSettings).legacyNames or { };
  # The private alias list keeps the older mail and server login names, which are not in this repository.
  privateNames = builtins.listToAttrs (map (name: { inherit name; value = givenNames.${name}; })
    (builtins.filter (name:
      builtins.match "(mail|server)-[A-Za-z0-9_-]+" name != null
      && builtins.match "(matrix|login)-(mail|server)-[a-z0-9_-]+" givenNames.${name} != null
      && !(sharedNames ? ${name}) && !(sharedNames ? ${givenNames.${name}})) (builtins.attrNames givenNames)));
  canonical = name:
    let
      given = privateNames.${name} or name;
      shared = sharedNames.${given} or given;
      part = builtins.match "matrix-(host|server|mail)-(.+)" shared;
      kind = builtins.head part;
    in
    if part == null then shared
    else (if kind == "host" then "host-" else "login-${kind}-") + builtins.elemAt part 1;
  withNames = raw:
    let
      groups = builtins.groupBy canonical (builtins.attrNames raw);
      resolve = name: matches:
        if builtins.length matches == 1 then raw.${builtins.head matches}
        else throw "vault: conflicting names for ${name}. Check the old and new items in Vaultwarden.";
      currentNames = builtins.mapAttrs resolve groups;
      olderNames = name:
        let
          host = builtins.match "host-(.+)" name;
          login = builtins.match "login-((server|mail)-.+)" name;
        in
        if host != null then [ "matrix-${name}" ]
        else if login != null then [ "matrix-${builtins.head login}" ]
        else [ ];
      aliases = builtins.filter (n: canonical n != n && currentNames ? ${canonical n})
        (builtins.attrNames sharedNames ++ builtins.attrNames privateNames
          ++ builtins.concatMap olderNames (builtins.attrNames currentNames));
    in currentNames // builtins.listToAttrs (map (n: { name = n; value = currentNames.${canonical n}; }) aliases);

  # A secret made for a server, a service or an app is the item's key. One still kept as a login's password reads
  # the same, and a login item called key-… or server-… gives its key as password too.
  withKey = name: value:
    if builtins.match "(key|server|service)-.*" (canonical name) == null then value
    else if value ? key then { password = value.key; } // value
    else if value ? password then value // { key = value.password; }
    else value;
  # A machine's own login is in its item host-<name>. Until it is moved there it is the item login-<name>.
  legacyLogin = raw: machine:
    let
      names = builtins.filter (n: raw ? ${n}) [ "matrix-login-${machine}" "login-${machine}" ];
      login = if builtins.length names == 1 then raw.${builtins.head names} else { };
    in if login._archived or false then { } else login;
  withLogin = raw: name: value:
    let
      host = builtins.match "host-(.+)" (canonical name);
      machine = builtins.head host;
      login = legacyLogin raw machine;
      moved = builtins.listToAttrs (map (n: { name = n; value = login.${n}; })
        (builtins.filter (n: login ? ${n}) [ "user" "password" "hashedPassword" ]));
    in
    if host == null then value else moved // value;
  # Keys with an item of their own. Until they are moved there they are fields of the website's login.
  ownKeys = {
    "key-github" = (builtins.fromJSON accountSettings).gitItem or "github.com";
    "key-gitlab" = "gitlab.com";
    "key-openrouter" = "openrouter.ai";
    "key-artificialanalysis" = "artificialanalysis.ai";
    "key-deezer" = "deezer.android.app";
  };
  withOwnKeys = raw:
    let
      missing = builtins.filter (n: !(raw ? ${n}) && raw ? ${ownKeys.${n}}) (builtins.attrNames ownKeys);
      keyOf = n:
        let login = raw.${ownKeys.${n}}; in
        builtins.listToAttrs (map (f: { name = f; value = login.${f}; })
          (builtins.filter (f: login ? ${f}) [ "key" "host" "expire" "generate" ])) // { name = n; };
    in
    builtins.listToAttrs (map (n: { name = n; value = keyOf n; }) missing) // raw;
  opened = builtins.mapAttrs item (data.items or { });
  named = withNames (withOwnKeys (builtins.mapAttrs (name: value: withLogin opened name (withKey name value)) opened));

  # matrix config stores references, never copies of keys. Use the cipher's
  # _id for an ID lookup, not the custom field "id" (often an OAuth client ID).
  configKey = field: ref:
    let
      keyName = name: builtins.match "key-.+" name != null;
      matches = builtins.filter (n: keyName (canonical n) && (data.items.${n}._id or null) == ref)
        (builtins.attrNames (data.items or { }));
      name = if !builtins.isString ref then throw "matrix config: expected a key reference"
        else if keyName ref then ref else if builtins.length matches == 1 then builtins.head matches
        else throw "matrix config: expected a key- item name or its unique vault ID";
      key = named.${name} or { };
      # Public halves can be installed with mode 0644. Never fall back to
      # the private half when the referenced item has no public key.
      value = if builtins.elem field [ "publicKey" "allowedSigningKey" "adbKey" ]
        then key.pub or "" else key.key or "";
    # An option declared with its own -vault suffix consumes the item at
    # runtime. Only its canonical name may enter the system derivation.
    in if builtins.match ".*-vault" field != null then
      if !(named ? ${name}) || key._archived or false || key ? _duplicates then
        throw "matrix config: a referenced vault item is missing, ambiguous or archived"
      else canonical name
    else if key._archived or false || !builtins.isString value || value == "" then
      throw "matrix config: a referenced key is missing, empty or archived"
    else value;

  # Keep every existing reader of host-<name> (including network-helper and
  # the host files) on the same view. Older notes still supply omitted fields.
  hostSettings = name: builtins.fromJSON (named."host-${name}".settings or "{}");
  hostEnabled = name: (hostSettings name).enabled or true;
  # Only a migrated Matrix note can introduce a machine. Ignore unrelated
  # notes, aliases, and old partial overlays during inventory discovery.
  hostNames = builtins.concatMap (n:
    let
      match = builtins.match "host-([a-zA-Z0-9_][a-zA-Z0-9_.-]*)" n;
      host = builtins.head match;
      note = named.${n};
    in if match != null && (note.kind or "") == "note" && !(note._archived or false)
      && builtins.match "Matrix(/.*)?" (note.folder or "") != null
      && ((hostSettings host).version or 1) == 2 && hostEnabled host then [ host ] else [ ]
  ) (builtins.attrNames named);
  # nx-vault writes the trusted main/host module next to its private cache.
  # Refuse a stale file if a pull was interrupted between the two writes.
  hostImports = name:
    let
      source = (hostSettings name).hostNix or "";
      path = /. + "${file}.${name}.nix";
    in if source == "" then [ ]
       else if !(builtins.pathExists path) || builtins.readFile path != source then
         throw "matrix config: refresh the main/host module with matrix vault pull"
       else [ path ];
  configured = name: item:
    let
      match = builtins.match "host-(.+)" (canonical name);
      settings = hostSettings (builtins.head match);
      user = settings.user or { };
      host = settings.host or { };
      adb = host.adbKey-vault or null;
      migrated = (settings.version or 1) == 2;
      # Resolve the host's own reference before applying settings, including
      # any inherited login. Never let a module read a host note as a key.
      credential = field:
        let
          ref = user."${field}-vault" or null;
          value = item.${field} or "";
        in if ref == null then { } else {
          ${field} = if migrated || ref != canonical name then configKey field ref
            else if item._archived or false || !builtins.isString value || value == "" then
              throw "matrix config: the host login field ${field} is missing, empty or archived"
            else value;
        };
      pick = attrs: keys: builtins.intersectAttrs
        (builtins.listToAttrs (map (n: { name = n; value = null; }) keys)) attrs;
      # Old values remain available for rollback, never as an implicit
      # fallback to a previous password after a migrated key is changed.
      base = if migrated then builtins.removeAttrs item [ "password" "hashedPassword" ] else item;
    in if match == null then item else base
      // pick host [
        "description" "ip" "sshPort" "public" "adbKey" "adbPort" "hostKeyPub" "interface" "ipv4" "ipv6"
      ]
      // (if host ? adbKey-vault then {
        adbKey = if adb == null then null else configKey "adbKey" adb;
      } else { })
      // pick user [ "fullName" ]
      // (if user ? name then { user = user.name; } else { })
      // credential "password"
      // credential "hashedPassword";
  items = builtins.mapAttrs configured named;

  helpers = {
    inherit items configKey hostSettings hostImports hostNames hostEnabled;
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
    else "there is no copy at ${file}. Run matrix vault pull (or nx-vault pull) before a manual rebuild. "
      + "matrix build, matrix update and install.sh fetch the vault automatically. On a machine not yet "
      + "built with nx-vault: ${bootstrap}";
in
if present || optional
then items // helpers
else throw "vault: this build reads the vault (vault.<item> in a module or host), but ${why}"
