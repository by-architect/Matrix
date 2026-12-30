# Select the same logins as private-settings.nix. Keep the passwords of other
# mailboxes, the Synapse password and the rest of the vault away from the service.
def required: if type == "string" and length > 0 then . else error("Missing setting") end;
.items as $items |
# The first of these names the vault has: a machine can start before or after its items are renamed.
def pick(names): first((names | select(type == "string") | $items[.] | select(. != null)), null);
(pick("config-accounts", "matrix-system-accounts").settings | fromjson) as $accounts |
# Match mail.selected before copying credentials. An alias wins even if it
# also happens to be the local part of a different account.
($accounts.mailboxes | keys | map(ascii_downcase)) as $aliases |
def followed($alias; $mail):
  ($mail | ascii_downcase) as $mail |
  any($follow[] | ascii_downcase; . as $name |
    if $aliases | index($name) then $name == ($alias | ascii_downcase)
    else $name == $mail or $name == ($mail | split("@")[0]) end);
(pick("config-services", "matrix-system-services").settings | fromjson) as $services |
def login($name): ($accounts.legacyNames[$name] // $name) as $now |
  pick($name, $now, ($now | sub("^matrix-(?<k>server|mail)-"; "login-\(.k)-")), ($now | sub("^login-(?<k>server|mail)-"; "matrix-\(.k)-")));
login($accounts.primaryItem) as $cloud |
(pick("key-tailscale", "matrix-key-tailscale").tailnet // "") as $suffix |
($host + if $suffix == "" then "" else "." + $suffix end) as $server |
{
  nextcloud: {
    base_url: ("http://" + (pick("host-" + $host, "matrix-host-" + $host).ip | required) + ":" + $port),
    user: ($cloud.user | required),
    password: ($cloud.password | required)
  },
  matrix: {
    url: ("http://127.0.0.1:" + $matrixPort),
    me: ("@" + (pick("login-server-admin", "matrix-server-admin").user | required) + ":" + $server),
    bot: (if $bot | startswith("@") then $bot else "@" + $bot + ":" + $server end)
  },
  mailboxes: ($accounts.mailboxes | with_entries(
    .key as $alias | .value = (
      login(.value) as $login |
      ($login.mail | required) as $mail |
      {address: $mail} + if followed($alias; $mail) then {
        host: ($login.imapHost | required),
        port: ($login.imapPort // 993),
        ssl: ($login.imapSsl != false),
        password: ($login.key // $login.password | required)
      } else {} end))),
  github: {
    token: (pick("key-github", $accounts.gitItem).key | required),
    owners: $services.githubOwners
  },
  gitlab: {
    host: (pick("key-gitlab", "gitlab.com").host | required),
    token: (pick("key-gitlab", "gitlab.com").key | required)
  },
  buymeacoffee: ((pick("key-buymeacoffee", "buymeacoffee.com").key |
    strings | trim | select(length > 0) | {token: .}) // null)
}
