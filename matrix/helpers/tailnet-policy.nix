# tailnet-policy — the tailnet's access rules (Tailscale's policy file), made from each machine's
# matrix.machine.access (its host file), for the admin console's Access controls.
# show-tailscale-policy.sh in the project's scripts folder prints it.
#
# How it works:
#   1. A machine that reaches every machine (access "all") is logged in as you (autogroup:member): it
#      reaches every machine, guests too, as on a tailnet with no rules.
#   2. Any other machine is a guest, tagged tag:<its name> (matrix/system/tailscale.nix): it
#      reaches only what its access names: a guest by its tag, any other machine by its address (hosts). A
#      machine that reaches none gets no rule: it answers the others, and starts nothing toward them. The
#      machines that reach a guest get in by their own rule, so the access goes one way.
#   3. Each guest's tag belongs to the tailnet's admins (tagOwners), so a key made in the admin console can
#      carry it: that key, tagged, is what a guest logs in with (its tailscale.key).
#   4. A machine on the open internet (osiris) reaches none: it is not named here unless a guest may reach
#      it, and logged in with a member's key it is one of yours to the tailnet (autogroup:member).
#
# Tailscale accepts no rule that names nothing, so a machine whose access names no machine gets none.
{ }:

let
  net = import ./network-helper.nix { };
  named = attrs: builtins.attrValues (builtins.mapAttrs (name: h: h // { inherit name; }) attrs);
  machines = named net.hosts;
  members = builtins.filter (h: h.tailscale == "member") machines;
  guests = builtins.filter (h: h.tailscale == "guest") machines;

  # What a machine's access names, as rule targets: a guest by its tag, any other by its name in hosts.
  targets = h:
    if h.access == "all" then [ "*:*" ]
    else map
      (name: if (net.hosts.${name} or { tailscale = "member"; }).tailscale == "guest" then "tag:${name}:*" else "${name}:*")
      h.access;
  addressed = builtins.filter (name: !((net.hosts.${name} or { tailscale = "member"; }).tailscale == "guest"))
    (builtins.concatMap (h: if h.access == "all" then [ ] else h.access) guests);

  rule = h: src:
    let dst = targets h; in
    if dst == [ ] then [ ] else [ { action = "accept"; inherit src dst; } ];
in
{
  tagOwners = builtins.listToAttrs (map (h: { name = h.tag; value = [ "autogroup:admin" ]; }) guests);

  # The machines the rules name by address: the members, and every machine a guest may reach that is not a
  # guest itself.
  hosts = builtins.listToAttrs (map
    (name: { inherit name; value = (net.hosts.${name} or net.publicHosts.${name}).ip; })
    (map (h: h.name) members ++ builtins.filter (name: !(builtins.any (h: h.name == name) members)) addressed));

  acls = (if members == [ ] then [ ] else rule (builtins.head members) [ "autogroup:member" ])
    ++ builtins.concatMap (h: rule h [ h.tag ]) guests;
}
