# Select the same logins as private-settings.nix. Keep mailbox passwords,
# the Synapse password and the rest of the vault away from the service.
def required: if type == "string" and length > 0 then . else error("Missing setting") end;
.items as $items |
($items["matrix-system-accounts"].settings | fromjson) as $accounts |
($items["matrix-system-services"].settings | fromjson) as $services |
($items[$accounts.primaryItem] // $items[$accounts.legacyNames[$accounts.primaryItem]]) as $cloud |
($items["matrix-key-tailscale"].tailnet // "") as $suffix |
($host + if $suffix == "" then "" else "." + $suffix end) as $server |
{
  nextcloud: {
    base_url: ("http://" + ($items["matrix-host-" + $host].ip | required) + ":" + $port),
    user: ($cloud.user | required),
    password: ($cloud.password | required)
  },
  matrix: {
    url: ("http://127.0.0.1:" + $matrixPort),
    me: ("@" + ($items["matrix-server-admin"].user | required) + ":" + $server),
    bot: (if $bot | startswith("@") then $bot else "@" + $bot + ":" + $server end),
    mailboxes: ($accounts.mailboxes | map_values(
      ($items[.] // $items[$accounts.legacyNames[.]]).mail | required))
  },
  github: {
    token: ($items[$accounts.gitItem].key | required),
    owners: $services.githubOwners
  },
  gitlab: {
    host: ($items["gitlab.com"].host | required),
    token: ($items["gitlab.com"].key | required)
  }
}
