# host-data — machine settings from the vault notes named matrix-host-<name>.
#
# How it works:
#   1. The machines are the ones with a host file, hosts/<name>/default.nix (machines.nix). One whose vault has no
#      note matrix-host-<name> yet is left out.
#   2. Each note has the same fields, empty where the machine has none (setup-vault-hosts.sh in the project's
#      scripts makes them): description, user, fullName, ip, sshPort, public, adbKey, adbPort, hostKeyPub,
#      interface, ipv4, ipv6. The result has these fields.
#        { hostName; description; user = { name; description; }; ssh = { ip; port; hostKeyPub; };
#          public; adb = { publicKey; port; }; network = { interface; ipv4; ipv6; }; }
#      What a machine has none of is left out (public only when true).
#
# Use it:      (import …/matrix/helpers/host-data.nix { }).<name>.ssh.ip
{ }:

let
  vault = import ./vault.nix { };
  names = builtins.attrNames (import ./machines.nix { });
  noteOf = name: vault."matrix-host-${name}" or null;

  # Only the attributes that hold something (this file takes no lib, so any file can import it).
  given = attrs: builtins.listToAttrs (map (name: { inherit name; value = attrs.${name}; })
    (builtins.filter (name: attrs.${name} != null) (builtins.attrNames attrs)));

  data = name: note:
    let
      adb = given { publicKey = note.adbKey or null; port = note.adbPort or null; };
      network = given { interface = note.interface or null; ipv4 = note.ipv4 or null; ipv6 = note.ipv6 or null; };
    in
    { hostName = name; }
    // given { description = note.description or null; }
    // { user = given { name = note.user or null; description = note.fullName or null; }; }
    // { ssh = given { ip = note.ip or null; port = note.sshPort or null; hostKeyPub = note.hostKeyPub or null; }; }
    // (if note.public or false then { public = true; } else { })
    // (if adb != { } then { inherit adb; } else { })
    // (if network != { } then { inherit network; } else { });
in
builtins.listToAttrs (map (name: { inherit name; value = data name (noteOf name); })
  (builtins.filter (name: noteOf name != null) names))
