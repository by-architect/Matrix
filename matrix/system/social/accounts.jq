# Select the same logins as private-settings.nix. Keep the passwords of other
# mailboxes, the Synapse password and the rest of the vault away from the service.
def required: if type == "string" and length > 0 then . else error("Missing setting") end;
def followed($alias; $mail):
  ($mail | ascii_downcase) as $mail |
  any($follow[] | ascii_downcase; . == ($alias | ascii_downcase) or . == $mail or . == ($mail | split("@")[0]));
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
    bot: (if $bot | startswith("@") then $bot else "@" + $bot + ":" + $server end)
  },
  mailboxes: ($accounts.mailboxes | with_entries(
    .key as $alias | .value = (
      ($items[.value] // $items[$accounts.legacyNames[.value]]) as $login |
      ($login.mail | required) as $mail |
      {address: $mail} + if followed($alias; $mail) then {
        host: ($login.imapHost | required),
        port: ($login.imapPort // 993),
        ssl: ($login.imapSsl != false),
        password: ($login.key // $login.password | required)
      } else {} end))),
  github: {
    token: ($items[$accounts.gitItem].key | required),
    owners: $services.githubOwners
  },
  gitlab: {
    host: ($items["gitlab.com"].host | required),
    token: ($items["gitlab.com"].key | required)
  },
  buymeacoffee: ($items["buymeacoffee.com"].key as $token |
    if $token then {token: $token} else null end)
}
