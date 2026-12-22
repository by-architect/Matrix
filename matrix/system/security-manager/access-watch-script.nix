# access-watch-script — security-manager's access watcher (./default.nix): who
# got in, or got more rights, in a way that is not one of yours.
#
# SSH lets in only your machines, by their tailnet address, with your keys
# (matrix/system/ssh.nix), so a login that is not that should never
# happen; this says so at once if one ever does:
#
#   an SSH login from an address that is none of your machines
#   an SSH login with a key that is none of the keys this build lets in
#   an SSH login as root, or with a password (both are switched off)
#   sudo tried by a user that may not use it
#   a user account or group made, removed or changed, a password changed,
#   someone added to a group (wheel: may use sudo from then on)
#
# Your own machines' logins (ssh-link, matrix, the agent tools, rsync) are
# not written: they are in `matrix log login` already. Each finding is an
# alert (fail for a login or sudo, warn for an account change), which the
# "Matrix" room notifies at once. The journal is followed from where the last
# run stopped (follow-lib). Needs STATE_DIR, KNOWN_ADDRESSES (JSON: names by
# address, and ranges) and KNOWN_KEYS (one SHA256 fingerprint per line) from
# the preamble. Returns the script text.
{ ... }:

''
  set -uo pipefail

  CURSOR_FILE="$STATE_DIR/access.cursor"
  US=$'\x1f'

  # The programs whose lines can say any of the above: sshd (OpenSSH 9.8 and
  # later logs as sshd-session and sshd-auth), sudo, and shadow's account
  # tools. Matched by identifier, which the journal indexes, so this reads
  # their lines only.
  follow_journal "$CURSOR_FILE" \
      -t sshd -t sshd-session -t sshd-auth -t sudo \
      -t useradd -t userdel -t usermod -t groupadd -t groupdel -t groupmod \
      -t gpasswd -t chpasswd -t chage -t newusers -t passwd \
    | jq --unbuffered -r \
        --slurpfile known "$KNOWN_ADDRESSES" \
        --rawfile keys "$KNOWN_KEYS" '
        def ip4: split(".") | map(tonumber) | .[0] * 16777216 + .[1] * 65536 + .[2] * 256 + .[3];
        def is_ip4: test("^[0-9]{1,3}([.][0-9]{1,3}){3}$");
        # 1.2.3.4 in 1.2.0.0/16
        def in_range($cidr):
          ($cidr | split("/")) as $p
          | (($p[1] // "32") | tonumber) as $bits
          | (if $bits >= 32 then 1 else pow(2; 32 - $bits) end) as $size
          | is_ip4 and ($p[0] | is_ip4)
            and ((ip4 / $size | floor) == ($p[0] | ip4 / $size | floor));
        def name_of($ip):
          ($known[0].names[$ip] // (if any($known[0].ranges[]?; . as $r | $ip | in_range($r))
                                    then "an allowed address" else null end));

        ($keys | split("\n") | map(select(test("^SHA256:")))) as $fingerprints
        | (.MESSAGE // "" | if type == "string" then . else "" end) as $m
        | (.SYSLOG_IDENTIFIER // "" | if type == "string" then . else "" end) as $prog
        | ((.__REALTIME_TIMESTAMP // "0") | tonumber? // 0 | . / 1000000 | floor) as $t
        | (if ($prog | test("^sshd")) and ($m | test("^Accepted ")) then
             ($m | capture("^Accepted (?<method>\\S+) for (?<user>\\S+) from (?<ip>\\S+) port [0-9]+( ssh2)?(: (?<type>\\S+) (?<fp>SHA256:\\S+))?")
                 // null) as $a
             | if $a == null then null
               else name_of($a.ip) as $from
                 | [ (if $a.user == "root" then "as root" else empty end),
                     (if $a.method != "publickey" then "with a password (\($a.method))" else empty end),
                     (if $from == null then "from \($a.ip), which is none of your machines" else empty end),
                     (if $a.method == "publickey" and ($fingerprints | length) > 0
                         and (($a.fp // "") as $fp | $fingerprints | index([$fp]) | not)
                      then "with a key that is none of yours (\($a.fp // "no fingerprint"))" else empty end) ] as $why
                 | if ($why | length) == 0 then null
                   else ["fail", $a.user,
                         "via=ssh from=\($a.ip) method=\($a.method)\(if $a.fp then " key=\($a.fp)" else "" end)",
                         "SSH login as \($a.user)\(if $from != null then " from \($from)" else "" end): \($why | join("; "))"]
                   end
               end
           elif $prog == "sudo" and ($m | test("user NOT in sudoers")) then
             ($m | capture("^\\s*(?<user>\\S+) : .*COMMAND=(?<cmd>.*)$") // { user: "someone", cmd: "" }) as $s
             | ["fail", $s.user, "via=sudo command=\($s.cmd)",
                "\($s.user) may not use sudo, and tried to run: \($s.cmd)"]
           elif ($prog == "passwd" or $prog == "chpasswd") and ($m | test("password changed for ")) then
             ($m | capture("password changed for (?<user>\\S+)") // { user: "someone" }) as $p
             | ["warn", $p.user, "via=\($prog)", "The password of \($p.user) was changed"]
           elif ($prog | test("^(useradd|userdel|usermod|groupadd|groupdel|groupmod|gpasswd|chpasswd|chage|newusers)$"))
                and ($m | test("^pam_") | not) then
             (if ($m | test("(^| )(group|to group|shadow group) .?wheel.?( |$)")) then "fail" else "warn" end) as $level
             | [$level, "", "via=\($prog)",
                "A user account changed (\($prog)): \($m)\(if $level == "fail" then " — wheel may use sudo" else "" end)"]
           else null end) as $f
        | [(.__CURSOR // ""), ($t | tostring)] + (if $f == null then ["", "", "", ""] else $f end)
        | map(tostring | gsub("[\u001f\n]"; " ")) | join("\u001f")' 2> /dev/null \
    | while IFS="$US" read -r cursor t status name data text; do
        if [ -n "$status" ]; then
          log_output --journal --tag matrix-security-manager-access \
            --service security-manager --command access --status "$status" \
            --name "$name" --data "$data" --log "$text$(late_note "$t")" --alert
        fi
        journal_handled "$CURSOR_FILE" "$cursor"
      done
''
