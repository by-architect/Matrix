# adblock-script — the qutebrowser userscript behind the runner's Adblock
# commands: `spawn --userscript matrix-adblock <what>`.
#
#   on        blocking on everywhere (a site with its own choice keeps it)
#   off       blocking off everywhere (likewise)
#   site-on   blocking on for this site: the page's host and every host below
#   site-off  blocking off for this site
#   status    whether it blocks here and everywhere, the sites with their own
#             choice, and how old the lists are
#
# The choices go to matrix-adblock.json in qutebrowser's data folder, which the
# Python at the end of config.py reads at every start (adblock.nix). Here they
# are also set at once with `set -t` (until qutebrowser closes), and the page
# loads again when that changes what it blocks.
#
# A site without a choice of its own gets the one of the nearest site above it
# that has one (news.example.com gets example.com's), else the everywhere one.
# It keeps a choice of its own only while that differs from what it would get.
#
# adblock.nix builds it with writeShellApplication (`set -euo pipefail`), with
# jq and coreutils on PATH.
# Inside the string, '' is written ''' and ${ is written ''${.
{ ... }:

''
what=''${1:-status}

if [ -z "''${QUTE_FIFO:-}" ]; then
    echo "matrix-adblock: start it from qutebrowser: :spawn --userscript matrix-adblock $what" >&2
    exit 2
fi

# One qutebrowser command per line.
qute() {
    printf '%s\n' "$*" >>"$QUTE_FIFO"
}

fail() {
    qute "message-error Adblock: $*"
    exit 1
}

case $what in
    on | off | site-on | site-off | status) ;;
    *) fail "unknown action $what (on, off, site-on, site-off or status)" ;;
esac

data=''${QUTE_DATA_DIR:-''${XDG_DATA_HOME:-$HOME/.local/share}/qutebrowser}
file=$data/matrix-adblock.json

# The saved choices: { "enabled": false, "sites": { "example.com": true } }.
state='{}'
if [ -s "$file" ] && jq -e 'type == "object"' "$file" >/dev/null 2>&1; then
    state=$(<"$file")
fi

save() {
    local tmp
    mkdir -p "$data"
    tmp=$(mktemp "$file.XXXXXX")
    printf '%s\n' "$1" >"$tmp"
    mv -f "$tmp" "$file"
}

onoff() {
    if [ "$1" = true ]; then
        echo on
    else
        echo off
    fi
}

# "a.com, b.org" (at most five, then "and N more"): the sites whose own choice
# is $1, true or false.
sites_with() {
    jq -r --argjson v "$1" '
        [(.sites // {}) | to_entries[] | select(.value == $v) | .key] as $s
        | ($s[0:5] | join(", "))
          + (if ($s | length) > 5 then " and \(($s | length) - 5) more" else "" end)
    ' <<<"$state"
}

# A site's URL pattern, the same as config.py makes it: the host and every
# host below it, or just the address for an IP address or a name without a dot.
pattern_of() {
    if [[ $1 =~ ^[0-9.]+$ || $1 != *.* ]]; then
        echo "*://$1/*"
    else
        echo "*://*.$1/*"
    fi
}

# qutebrowser takes the newest of the patterns that match a page. So after
# this site's choice changes, the sites below it with a choice of their own
# get theirs set again, broadest first, and the narrowest site still wins (as
# config.py, which sets them all in that order, has it).
reset_sites_below() {
    local rows sub value
    rows=$(jq -r --arg h "$host" '
        (.sites // {}) | to_entries | map(select(.key | endswith("." + $h)))
        | sort_by(.key | length) | .[] | "\(.key)\t\(.value)"
    ' <<<"$state")
    while IFS=$'\t' read -r sub value; do
        if [ -n "$sub" ]; then
            qute "set -t -u $(pattern_of "$sub") content.blocking.enabled $value"
        fi
    done <<<"$rows"
}

# Everywhere: on unless switched off.
everywhere=$(jq -r 'if .enabled == false then "false" else "true" end' <<<"$state")

# This site: the page's host without www., for web pages only.
host=""
case ''${QUTE_URL:-} in
    http://* | https://*)
        host=''${QUTE_URL#*://}
        host=''${host%%[/?#]*}
        host=''${host##*@}
        host=''${host%:*}
        host=''${host#www.}
        host=''${host,,}
        ;;
esac
case $host in
    *\[* | *\]*) host="" ;;
esac

# For this site: its own choice ("" for none), the nearest site above it with
# a choice ("" for none), and what it gets without one of its own.
pattern=""
choice=""
parent=""
inherited=$everywhere
if [ -n "$host" ]; then
    pattern=$(pattern_of "$host")
    IFS='|' read -r choice parent inherited < <(jq -r --arg h "$host" '
        (.sites // {}) as $s
        | ([$s | to_entries[] | select(.key as $k | $h | endswith("." + $k))]
           | sort_by(.key | length) | last) as $up
        | [ (if $s[$h] == null then "" else ($s[$h] | tostring) end),
            (if $up == null then "" else $up.key end),
            (if $up == null then (.enabled != false) else $up.value end | tostring) ]
        | join("|")
    ' <<<"$state")
fi
# What this page gets now.
here=''${choice:-$inherited}

case $what in
    on | off)
        want=true
        if [ "$what" = off ]; then
            want=false
        fi
        state=$(jq --argjson v "$want" '.enabled = $v' <<<"$state")
        save "$state"
        qute "set -t content.blocking.enabled $want"
        # What this page gets from now on: its site's choices win.
        now=$want
        if [ -n "$choice" ]; then
            now=$choice
        elif [ -n "$parent" ]; then
            now=$inherited
        fi
        if [ "$now" != "$here" ]; then
            qute "reload"
        fi
        text="Adblock: $(onoff "$want") everywhere"
        if [ "$want" = true ]; then
            others=$(sites_with false)
            other=off
        else
            others=$(sites_with true)
            other=on
        fi
        if [ -n "$others" ]; then
            text="$text; still $other for $others"
        fi
        qute "message-info $text"
        ;;

    site-on | site-off)
        if [ -z "$host" ]; then
            fail "this page is not a web site (only http and https pages are)"
        fi
        want=true
        if [ "$what" = site-off ]; then
            want=false
        fi
        if [ "$want" = "$inherited" ]; then
            # What it would get anyway: no choice of its own needed.
            if [ -n "$choice" ]; then
                state=$(jq --arg h "$host" 'del(.sites[$h])' <<<"$state")
                save "$state"
                qute "config-unset -t -u $pattern content.blocking.enabled"
            fi
        else
            state=$(jq --arg h "$host" --argjson v "$want" '.sites[$h] = $v' <<<"$state")
            save "$state"
            qute "set -t -u $pattern content.blocking.enabled $want"
        fi
        reset_sites_below
        if [ "$want" = "$here" ]; then
            qute "message-info Adblock: already $(onoff "$want") for $host"
        else
            qute "reload"
            qute "message-info Adblock: $(onoff "$want") for $host"
        fi
        ;;

    status)
        if [ -n "$host" ]; then
            text="Adblock: $(onoff "$here") for $host"
            if [ -n "$choice" ]; then
                text="$text (its own choice)"
            elif [ -n "$parent" ]; then
                text="$text (as for $parent)"
            fi
            text="$text; $(onoff "$everywhere") everywhere"
        else
            text="Adblock: $(onoff "$everywhere") everywhere"
        fi
        if [ "$everywhere" = true ]; then
            others=$(sites_with false)
            if [ -n "$others" ]; then
                text="$text, off for $others"
            fi
        else
            others=$(sites_with true)
            if [ -n "$others" ]; then
                text="$text, on for $others"
            fi
        fi
        cache=$data/adblock-cache.dat
        if [ -f "$cache" ]; then
            age=$(($(date +%s) - $(stat -c %Y "$cache")))
            if [ "$age" -lt 3600 ]; then
                when="$((age / 60)) min ago"
            elif [ "$age" -lt 172800 ]; then
                when="$((age / 3600)) h ago"
            else
                when="$((age / 86400)) days ago"
            fi
            text="$text; lists updated $when"
        else
            text="$text; no lists yet: use Update the adblock lists"
        fi
        qute "message-info $text"
        ;;
esac
''
