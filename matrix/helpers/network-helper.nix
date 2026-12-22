# network-helper — every machine's address, read once from the vault, and which
# machines may reach which (matrix.machine.access in each host file).
#
# How it works:
#   1. Reads each machine's vault note matrix-host-<name> (NixOS machines and the phones), through
#      ./host-data.nix.
#   2. Gives each machine one clear record:
#        ip       its Tailscale address (100.x.y.z) — the address to use
#        dns      its MagicDNS name, <name>.<tailnet>.ts.net
#        sshPort  the port its SSH server listens on
#        user     the login user on that machine
#        home     that user's home folder (null on the phone)
#        nixos    true when this flake builds it as NixOS (hosts/<name>/default.nix exists,
#                 with matrix.machine.system = "nixos")
#        seraph   true for a phone this flake configures: the same, with
#                 matrix.machine.system = "android"
#        system   its matrix.machine.system: "nixos", "android" (a phone) or "nix"
#        machine  its whole matrix.machine (system, architecture, batteryExist,
#                 consumableNetwork, sync), from its host file (machines.nix)
#        description  its "description" ("Main Server"), or ""
#        access   the machines it may reach: "all", or a list of names (7 below)
#        sshKey   the key pair it logs in with, the vault's matrix-ssh-<sshKey>: "main" when it
#                 reaches all, its own name otherwise; keyPair: that pair, or null
#        tailscale  "member" (logged in as you: it reaches all) or "guest" (tagged tag:<name>)
#        adbKey   its adb's public key (adb.publicKey), or null
#   3. Also names the two local addresses: localhost (127.0.0.1, this
#      machine only) and anyAddress (0.0.0.0, every network card).
#   4. hostKeys: each machine's SSH host key ("<type> <key>"), for
#      known_hosts. A machine whose key pair is in the vault (the item
#      matrix-ssh-<sshKey>: matrix-ssh-main for the machines that reach all) uses that
#      key, on NixOS and on a Nixup phone alike (see matrix/system/ssh.nix);
#      one with a host key of its own (ssh.hostKeyPub in its file, a test
#      phone's) is known by that; another one keeps the key already recorded
#      for its address in matrix-ssh-main's known hosts, so a new port does not make
#      it a stranger.
#
#   5. forHost <name>: all of the above plus `self`, that machine's own
#      record, and its links by access (7 below): `reachable`, `reachedBy`
#      and `peers`.
#
#   6. A machine on the open internet (public: true in its vault note
#      matrix-host-<name>, like osiris) is left out of `hosts`, and
#      reaches none. Every list of trusted machines is built from `hosts` (who
#      may log in over SSH, whose host key is matrix-ssh-main's, the /mnt/ssh-*
#      mounts, what matrix watches, Syncthing's devices), so nothing broken
#      on that machine reaches the others through them. It still gets its
#      own record as `self`, and `publicHosts` lists them for whoever needs to
#      reach one.
#
#   7. Access (matrix.machine.access in each host file): "all" (every
#      machine), "none", or a list of machines by name. Machine A may reach
#      machine B when B is in A's access: A may log in to B over SSH, mount
#      its home, run a sync pair with it, use adb on it, watch it with
#      matrix. B lets in only the machines that may reach it.
#        reachable  the machines this one may reach (outgoing: ssh's config
#                   and known_hosts, the mounts, ssh-link, matrix, sync pairs)
#        reachedBy  the machines that may reach this one (incoming: who may
#                   log in, whose adb key is trusted, the firewall)
#        peers      both ways at once (Syncthing, which links two machines
#                   both ways)
#        canReach a b   true when machine a may reach machine b (by name)
#        hostAt url     the machine a URL or address points at, or null:
#                   for a check that a service a module connects to is on a
#                   machine its host may reach
#      All three are taken from `hosts`. A machine on the open internet
#      (osiris) is reached by the machines that reach all or name it
#      (canReach; it is not in `reachable`, which lists `hosts`), and reaches
#      none. A machine that reaches all joins the tailnet logged in as you;
#      any other is a guest, tagged tag:<name>, and the tailnet's access rules
#      (tailnet-policy.nix) let it reach only what its access names, while the
#      machines that reach it get in. A machine with no host file reaches none.
#
# Every module imports it the same way, with the machine it runs on:
#   net = (import …/matrix/helpers/network-helper.nix { }).forHost config.networking.hostName;
#   net.self.ip / net.self.user / net.self.home   this machine
#   net.hosts.mjolnir.ip                          another machine
#   net.reachable                                 the machines this one may reach
{ }:

let
  # Every machine's matrix.machine, read out of its host file (./machines.nix).
  machines = import ./machines.nix { };
  noMachine = {
    system = "nixos"; architecture = "x86_64"; batteryExist = false; consumableNetwork = false;
    sync = { continueOnMobileData = true; continueOnBattery = true; minBatteryPercent = 0; };
  };

  # The vault (matrix/helpers/vault.nix), fetched before every build:
  # the tailnet's name, and each machine's SSH key pair.
  vault = import ./vault.nix { };
  lines = text: builtins.filter (l: builtins.isString l && l != "") (builtins.split "\n" text);
  # A key pair: the vault's item matrix-ssh-<sshKey>, as lines, the shape
  # the code below reads: id_rsa (only to tell there is one), id_rsa_pub,
  # authorized_keys and known_hosts. null when the vault has none.
  keyPairOf = key:
    let v = vault.items."matrix-ssh-${key}" or vault.items."ssh-${key}" or null; in
    if v == null || !(v ? key) then null
    else { id_rsa = lines v.key; id_rsa_pub = lines v.pub; }
      // (if v ? authorizedKeys then { authorized_keys = lines v.authorizedKeys; } else { })
      // (if v ? knownHosts then { known_hosts = lines v.knownHosts; } else { });

  # The tailnet's DNS suffix, e.g. "tail1234.ts.net": the vault's matrix-key-tailscale
  # item, field tailnet. Shared by every host.
  tailnet = vault."matrix-key-tailscale".tailnet or "";

  # Only the attributes whose names pass `keep`, as lib.filterAttrs (this
  # file takes no lib, so any file can import it).
  pick = keep: attrs: builtins.listToAttrs (map (name: { inherit name; value = attrs.${name}; })
    (builtins.filter (name: keep name attrs.${name}) (builtins.attrNames attrs)));
  joinNames = names: builtins.concatStringsSep ", " names;

  # Every machine's data, from its vault note matrix-host-<name> (./host-data.nix), by its name.
  hostData = import ./host-data.nix { };
  publicNames = builtins.filter (name: hostData.${name}.public or false) (builtins.attrNames hostData);

  # ---- Access (7 above) --------------------------------------------------------
  # The machines one may reach: its host file's matrix.machine.access, "all" or a list of names ("none" is
  # the empty list). A machine with no host file reaches none.
  accessOf = name:
    let
      access = (machines.${name} or { }).access or "none";
      where = "hosts/${name}/default.nix (matrix.machine.access)";
    in
    if access == "all" then "all"
    else if access == "none" then [ ]
    else if builtins.isList access then
      let unknown = builtins.filter (other: !(hostData ? ${other})) access; in
      if unknown == [ ] then access
      else throw "${where}: ${name} may reach ${joinNames unknown}, which has no host file added to git (the flake build needs it), or no note matrix-host-<name> in the vault (setup-vault-hosts.sh makes one)."
    else throw "${where}: access is \"all\", \"none\" or a list of machines, not ${builtins.toJSON access}.";

  record = name:
    let
      h = hostData.${name};
      built = builtins.pathExists (../../hosts + "/${name}/default.nix");
      machine = machines.${name} or noMachine;
      android = machine.system == "android";
    in {
      ip = h.ssh.ip;
      dns = if tailnet != "" then "${name}.${tailnet}" else name;
      sshPort = h.ssh.port or 22;
      user = h.user.name;
      home = if android then null else "/home/${h.user.name}";
      nixos = built && machine.system == "nixos";
      # A phone configured by Seraph (matrix.machine.system = "android"): its sshd has its key pair's host key too.
      seraph = built && android;
      # On the open internet: not one of the trusted machines (6 above).
      public = h.public or false;
      system = machine.system;
      inherit machine;
      description = h.description or "";
      # The machines it may reach: "all", or a list of names (7 above).
      access = accessOf name;
      # The key pair it logs in with and is known by, the vault's matrix-ssh-<sshKey>: matrix-ssh-main for a machine that
      # reaches all, one of its own (matrix-ssh-<name>) for any other, so it never holds the key every machine
      # trusts. null when the vault has none (a machine that reaches none needs none).
      sshKey = if accessOf name == "all" then "main" else name;
      keyPair = keyPairOf (if accessOf name == "all" then "main" else name);
      # How it joins the tailnet: logged in as you when it reaches all, else a guest tagged tag:<name>.
      tailscale = if accessOf name == "all" then "member" else "guest";
      tag = "tag:${name}";
      # A host key of its own, "<type> <key>" (a machine with no key pair).
      hostKeyPub = h.ssh.hostKeyPub or null;
      # Its adb's public key (~/.android/adbkey.pub), which the phones it may reach trust; null: none.
      adbKey = h.adb.publicKey or null;
    };
  allHosts = builtins.mapAttrs (name: _: record name) hostData;
  hosts = builtins.removeAttrs allHosts publicNames;
  publicHosts = builtins.removeAttrs allHosts (builtins.attrNames hosts);

  # Machine `from` may reach machine `to` (7 above): another machine, `from` one of the trusted ones
  # (not public), and `to` in its access. A machine on the open internet reaches none itself.
  canReach = from: to:
    from != to && hosts ? ${from} && allHosts ? ${to}
    && (hosts.${from}.access == "all" || builtins.elem to hosts.${from}.access);

  # The public keys of a machine's key pair, a line each: its authorized_keys, or its public key alone.
  keyLines = h:
    if h.keyPair == null then [ ]
    else builtins.filter (line: line != "")
      (h.keyPair.authorized_keys or [ (builtins.concatStringsSep "" h.keyPair.id_rsa_pub) ]);
  # The SSH keys a machine lets in: those of every machine that may reach it (its own too, when it
  # reaches all).
  authorizedKeysOf = name:
    if !(hosts ? ${name}) then [ ]
    else builtins.foldl' (acc: k: if builtins.elem k acc then acc else acc ++ [ k ]) [ ]
      (builtins.concatMap (other: keyLines hosts.${other})
        (builtins.filter (other: canReach other name || (other == name && hosts.${name}.access == "all"))
          (builtins.attrNames hosts)));

  # "<type> <key>" of a key pair's public key, and every known_hosts line
  # split into [ hosts type key ].
  sshMain = let k = keyPairOf "main"; in if k == null then { } else k;
  firstTwo = line: builtins.concatStringsSep " "
    (builtins.filter (w: w != "") (builtins.genList (i: builtins.elemAt (words line) i) 2));
  words = line: builtins.filter (w: builtins.isString w && w != "") (builtins.split " " line);
  publicKeyOf = keyPair:
    if keyPair != null && keyPair ? id_rsa_pub then firstTwo (builtins.concatStringsSep "" keyPair.id_rsa_pub) else null;
  knownLines = map words (sshMain.known_hosts or [ ]);

  # The keys recorded for an address, under any port: "1.2.3.4" or "[1.2.3.4]:8022".
  recordedKeys = ip: map (w: "${builtins.elemAt w 1} ${builtins.elemAt w 2}")
    (builtins.filter
      (w: builtins.length w >= 3 && builtins.any
        (name: name == ip || builtins.substring 0 (builtins.stringLength "[${ip}]:") name == "[${ip}]:")
        (builtins.filter builtins.isString (builtins.split "," (builtins.head w))))
      knownLines);

  # The machine an address or URL points at ("http://100.64.0.12:8090",
  # "https://mjolnir.<tailnet>.ts.net:8443", "mjolnir"): by its address,
  # MagicDNS name or name. null for an unknown address.
  hostAt = address:
    let
      parts = builtins.match "([a-z+]+://)?([^@/]*@)?([^/:@]+)(:[0-9]+)?(/.*)?" address;
      host = if parts == null then address else builtins.elemAt parts 2;
      found = builtins.filter (name: name == host || allHosts.${name}.ip == host || allHosts.${name}.dns == host)
        (builtins.attrNames allHosts);
    in
    if found == [ ] then null else builtins.head found;

  net = {
    localhost = "127.0.0.1";
    anyAddress = "0.0.0.0";
    inherit tailnet hosts publicHosts canReach hostAt;
    hostKeys = builtins.mapAttrs
      (_: h:
        let
          recorded = recordedKeys h.ip;
          pairKey = publicKeyOf h.keyPair;
        in
        if h.hostKeyPub != null then [ h.hostKeyPub ]
        else if (h.nixos || h.seraph) && pairKey != null then [ pairKey ]
        else builtins.foldl' (acc: k: if builtins.elem k acc then acc else acc ++ [ k ]) [ ] recorded)
      hosts;
  };
in
net // {
  # The same, with `self`: the record of the machine named (its own
  # vault note matrix-host-<name>), and its links by access (7 above).
  forHost = name: net // {
    self = allHosts.${name} or { };
    reachable = pick (other: _: canReach name other) hosts;
    reachedBy = pick (other: _: canReach other name) hosts;
    peers = pick (other: _: canReach name other && canReach other name) hosts;
    # The SSH keys it lets in (4 and 7 above), a line each.
    authorizedKeys = authorizedKeysOf name;
  };
}
