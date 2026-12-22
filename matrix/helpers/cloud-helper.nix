# cloud-helper — the cloud disks, from the "rclone" list in the host file: the sections of rclone.conf and the
# disks to mount, which the host file gives the rclone app (programs.rclone) and the mounts (services.cloud-mounts).
#
# How it works:
#   1. Each item in the list is one disk, mounted at /mnt/cloud-<title>
#      (modules/system/mounts/cloud.nix):
#        { "title": "drive", "settings": { "type": "drive", … } }
#            one account: a disk of its own; a "pass" in it is written as
#            `rclone obscure -` prints it, never plain
#        { "title": "mega", "accounts": [ { "title": "mega-1", "settings": { … } },
#                                         { "title": "mega-2", "settings": { … } } ] }
#            several accounts as one disk: every account's files in one
#            folder, and all their free space together (an rclone union)
#        { "title": "mega", "type": "mega", "vault": "mega" }
#            the accounts are in the vault (matrix/helpers/vault.nix), so
#            the list holds no secret: "vault" names a block of items (all
#            the logins called mega.nz, or mega1, mega2, …: one disk of them
#            all; one added to the vault joins the disk at the next build), or
#            one item (a disk of its own), or a list of items ([ "mega1",
#            "mega3" ]). Each account is its item's user and password, named
#            <title>-1, <title>-2, … in rclone.conf; "type" is rclone's.
#   2. In a disk of several accounts each new file goes, whole, to the
#      account with the most free space: a file is never split across
#      accounts. The group's own "settings" (optional) change how it picks,
#      with rclone's union options: { "create_policy": "lfs" }.
#   3. `remotes`: every section of rclone.conf, as { title, settings,
#      plainPass } — each account, and one union section for each group. A
#      password from the vault is in it as it is (plainPass): the modules
#      obscure it, the way rclone reads it, when they copy rclone.conf into
#      place.
#   4. `disks`: the title of each disk to mount. An account inside a group
#      is in rclone.conf but is never mounted on its own.
#
# Use it in a host file:
#   cloud = import ../../matrix/helpers/cloud-helper.nix { rclone = megaDisk; };   (in its let; megaDisk is the list)
#   services.cloud-mounts = { sections = cloud.remotes; disks = cloud.disks; inherit user; };
#   home-manager.users.${user}.programs.rclone.sections = cloud.remotes;
# It needs nothing else passed in (not even `lib`).
{ rclone }:

let
  # Read only when an entry names the vault.
  vault = import ./vault.nix { };

  isGroup = item: item ? accounts;

  # An entry whose accounts are vault items, as the same account or group
  # the others are (1 above).
  fromVault = entry:
    let
      vaultItem = name: vault.items.${name} or (throw
        "cloud-helper: ${entry.title} in the rclone list takes the vault item \"${name}\", which the vault does not have");
      members =
        if builtins.isList entry.vault then map vaultItem entry.vault
        else vault.blocks.${entry.vault} or [ (vaultItem entry.vault) ];
      single = !(builtins.isList entry.vault) && !(vault.blocks ? ${entry.vault});
      account = title: v: {
        inherit title;
        plainPass = true;
        settings = {
          inherit (entry) type;
          user = v.user or v.mail or (throw "cloud-helper: the vault item ${v.name} (${entry.title} in the rclone list) has no user");
          pass = v.password or (throw "cloud-helper: the vault item ${v.name} (${entry.title} in the rclone list) has no password");
        };
      };
      one = account entry.title (builtins.head members);
    in
    if !(entry ? type) then throw "cloud-helper: ${entry.title} in the rclone list takes its accounts from the vault, and needs \"type\" (rclone's, like \"mega\")"
    else if single then one // { settings = one.settings // (entry.settings or { }); }
    else {
      inherit (entry) title;
      settings = entry.settings or { };
      # Accounts in rclone.conf as <disk>-1, <disk>-2, …: the items of a block may share one name.
      accounts = builtins.genList (i: account "${entry.title}-${toString (i + 1)}" (builtins.elemAt members i))
        (builtins.length members);
    };

  # rclone reads "pass" only as `rclone obscure` writes it (URL-safe base64,
  # 16 bytes of IV first); a plain password fails at mount time with "is it
  # obscured?". Caught here instead, while building.
  obscured = pass: builtins.match "[A-Za-z0-9_-]{24,}" pass != null;

  # One account, on its own or inside a group. One from the vault has its
  # password as it is; the modules obscure it (3 above).
  account = item:
    if !(item ? title && item ? settings && !(isGroup item))
    then throw "cloud-helper: every account in the rclone list needs a title and settings, and a group cannot hold another group (${item.title or "an item without a title"})"
    else if item.settings ? pass && !(item.plainPass or false) && !(obscured item.settings.pass)
    then throw "cloud-helper: the pass of ${item.title} in the rclone list is not obscured; write the output of `rclone obscure -` (it reads the password from stdin)"
    else item;

  # An item of the list: one account, or a group of them.
  disk = item:
    if !(item ? title) then throw "cloud-helper: an item in the rclone list has no title"
    else if item ? vault then disk (fromVault item)   # an account or a group, as written out
    else if !(isGroup item) then account item
    else if item.accounts == [ ] then throw "cloud-helper: the group ${item.title} in the rclone list has no accounts"
    else item // { accounts = map account item.accounts; };

  items = map disk rclone;

  # A group's own section: its accounts as one union remote.
  union = group: {
    inherit (group) title;
    settings =
      { create_policy = "mfs"; }   # each new file goes to the account with the most free space
      // (group.settings or { })
      // {
        type = "union";
        upstreams = builtins.concatStringsSep " " (map (a: "${a.title}:") group.accounts);
      };
  };

  remotes = builtins.concatMap
    (item: if isGroup item then item.accounts ++ [ (union item) ] else [ item ])
    items;

  # rclone.conf has one section per name, so a name may not come twice.
  titles = map (r: r.title) remotes;
  repeated = builtins.filter (t: builtins.length (builtins.filter (x: x == t) titles) > 1) titles;
  checked = value:
    if repeated == [ ] then value
    else throw "cloud-helper: the name ${builtins.head repeated} is used twice in the rclone list; every account and group needs its own";

  # A section as the modules take it (3 above): nothing else from the list.
  section = remote: {
    inherit (remote) title settings;
    plainPass = remote.plainPass or false;
  };
in
{
  remotes = checked (map section remotes);
  disks = checked (map (item: item.title) items);
}
