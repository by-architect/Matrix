# mail-dns-script — the shell behind `mail-dns` (./default.nix).
#
# ./default.nix bakes in the mail server's name, its domains, the DKIM key
# folder and the public network card; this is the rest, help included. Plain
# text out, no colors. Returns the script text.
{ ... }:

''
  # Every record a mail domain here needs, one row each: what DNS says about
  # it now, then its name, type and value:
  #
  #   ✔  in place
  #   ≠  there, with another value (what is there is shown under the list)
  #   ✘  missing
  #
  # Lookups go through this machine's own resolver (kresd), which asks each
  # domain's name servers itself, so a new record shows once any old answer
  # for that name has left its cache.

  usage() {
    cat <<EOF
  mail-dns — the DNS records every mail domain here needs, and which of them are in place.

  Usage: mail-dns [--plain] [domain]

    mail-dns           every record of every domain, each checked: ✔ in place, ≠ another value, ✘ missing
    mail-dns <domain>  one domain's records (a mail domain or a handed-on one, like SimpleLogin's)
    --plain            only the records, one per line (name, type, value), unchecked
    -h, --help         show this help

  Add them where the domain's DNS is run (the registrar, or Hetzner DNS); reverse DNS in the Hetzner Console.
  The checks ask this machine's own resolver, so a record just added can take a few minutes to show.
  The DKIM keys are in $DKIM_DIR: <domain>.$DKIM_SELECTOR.txt is the record, .key the private key.
  EOF
  }

  # -h anywhere asks for the help; after "--" nothing does.
  for arg in "$@"; do
    case "$arg" in
      --) break ;;
      -h | --help) usage; exit 0 ;;
    esac
  done

  plain=0
  only=""
  for arg in "$@"; do
    case "$arg" in
      --plain) plain=1 ;;
      -*) echo "mail-dns: unknown option $arg (see mail-dns --help)" >&2; exit 2 ;;
      *) only="$arg" ;;
    esac
  done

  read -r -a domains <<< "$MAIL_DOMAINS"
  # The domains handed to another program (SimpleLogin's aliases), each
  # "domain,mx,web" (web 1: a web page here too).
  read -r -a relays <<< "$RELAY_DOMAINS"
  if [ -n "$only" ]; then
    known=0
    picked=()
    for d in "''${domains[@]}"; do
      if [ "$d" = "$only" ]; then known=1; fi
    done
    for r in "''${relays[@]}"; do
      if [ "''${r%%,*}" = "$only" ]; then known=1; picked=("$r"); fi
    done
    if [ "$known" = 0 ]; then
      all="$MAIL_DOMAINS"
      for r in "''${relays[@]}"; do all="$all ''${r%%,*}"; done
      echo "mail-dns: $only is not a domain of this server (it has: $all)" >&2
      exit 2
    fi
    if [ "''${#picked[@]}" -gt 0 ]; then
      domains=()
      relays=("''${picked[@]}")
    else
      domains=("$only")
      relays=()
    fi
  fi

  # --- this machine's public addresses -----------------------------------------

  public_address() {
    local -a card=()
    if [ -n "$PUBLIC_INTERFACE" ]; then card=(dev "$PUBLIC_INTERFACE"); fi
    ip "$1" -o addr show "''${card[@]}" scope global 2>/dev/null \
      | awk '{ sub(/\/.*/, "", $4); print $4; exit }'
  }
  ipv4="$(public_address -4)"
  ipv6="$(public_address -6)"

  # --- the DKIM record ---------------------------------------------------------
  # rspamadm writes it as a zone file line, the value in quoted pieces; glued
  # back together they are the TXT value. Made when Rspamd first starts.

  dkim_value() {
    local file="$DKIM_DIR/$1.$DKIM_SELECTOR.txt"
    if [ -r "$file" ]; then grep -o '"[^"]*"' "$file" | tr -d '"\n'; fi
  }

  # --- the records -------------------------------------------------------------
  # One line each, fields joined by US (0x1f): name, type, value.

  US=$'\x1f'
  record() { printf '%s%s%s%s%s\n' "$1" "$US" "$2" "$US" "$3"; }

  server_records() {
    if [ -n "$ipv4" ]; then record "$MAIL_HOST" A "$ipv4"; fi
    if [ -n "$ipv6" ]; then record "$MAIL_HOST" AAAA "$ipv6"; fi
  }

  # Each domain is reached at its own mail.<domain>, pointing here.
  domain_records() {
    local d="$1" dkim host="mail.$1"
    dkim="$(dkim_value "$d")"
    if [ "$host" != "$MAIL_HOST" ]; then
      if [ -n "$ipv4" ]; then record "$host" A "$ipv4"; fi
      if [ -n "$ipv6" ]; then record "$host" AAAA "$ipv6"; fi
    fi
    record "$d" MX "10 $host."
    record "$d" TXT "v=spf1 mx -all"
    record "$DKIM_SELECTOR._domainkey.$d" TXT "''${dkim:-(made when the mail server first starts: run mail-dns again then)}"
    record "_dmarc.$d" TXT "v=DMARC1; p=none"
    if [ "$AUTOCONFIG" = 1 ]; then record "autoconfig.$d" CNAME "$host."; fi
    record "_submissions._tcp.$d" SRV "0 1 465 $host."
    record "_imaps._tcp.$d" SRV "0 1 993 $host."
  }

  # A domain handed to another program: mail comes in for it and goes out
  # from it, but nobody logs in, so no names for the apps. Its MX is a name
  # that already points here.
  relay_records() {
    local d mx web dkim
    IFS=, read -r d mx web <<< "$1"
    dkim="$(dkim_value "$d")"
    if [ "$web" = 1 ]; then
      if [ -n "$ipv4" ]; then record "$d" A "$ipv4"; fi
      if [ -n "$ipv6" ]; then record "$d" AAAA "$ipv6"; fi
    fi
    record "$d" MX "10 $mx."
    record "$d" TXT "v=spf1 mx -all"
    record "$DKIM_SELECTOR._domainkey.$d" TXT "''${dkim:-(made when the mail server first starts: run mail-dns again then)}"
    record "_dmarc.$d" TXT "v=DMARC1; p=none"
  }

  # --- plain: the records only -------------------------------------------------

  if [ "$plain" = 1 ]; then
    {
      server_records
      for d in "''${domains[@]}"; do domain_records "$d"; done
      for r in "''${relays[@]}"; do relay_records "$r"; done
    } | tr "$US" '\t'
    if [ -n "$ipv4" ]; then printf '# reverse DNS: %s\tPTR\t%s.\n' "$ipv4" "$MAIL_HOST"; fi
    if [ -n "$ipv6" ]; then printf '# reverse DNS: %s\tPTR\t%s.\n' "$ipv6" "$MAIL_HOST"; fi
    exit 0
  fi

  # --- what DNS says -----------------------------------------------------------

  # Answers one per line, lower case, TXT pieces glued.
  lookup() {
    { dig +short +time=3 +tries=2 "$@" 2>/dev/null || true; } \
      | sed 's/" "//g; s/"//g' | tr '[:upper:]' '[:lower:]'
  }

  # How one record stands: $status is ok, differs or missing, and $found what
  # DNS has for it. Sets them rather than printing, so it runs in this shell.
  status=""
  found=""
  verdict() {
    local name="$1" type="$2" want got
    want="$(printf '%s' "$3" | tr '[:upper:]' '[:lower:]')"
    case "$type" in
      PTR) got="$(lookup -x "$name")" ;;
      *) got="$(lookup "$type" "$name")" ;;
    esac
    case "$type" in
      TXT)
        # Only the record of this kind: a domain has other TXT records too.
        case "$want" in
          v=spf1*) got="$(grep '^v=spf1' <<< "$got" || true)" ;;
          v=dmarc1*) got="$(grep '^v=dmarc1' <<< "$got" || true)" ;;
          *) got="$(grep '^v=dkim1' <<< "$got" || true)" ;;
        esac
        ;;
      CNAME)
        # An A record to this machine does as well as the CNAME.
        if [ -z "$got" ] && [ -n "$ipv4" ] && lookup A "$name" | grep -qxF "$ipv4"; then
          got="$want"
        fi
        ;;
    esac
    found="$(paste -sd ' ' <<< "$got")"
    if [ -z "$got" ]; then status=missing; return 0; fi
    status=differs
    case "$type" in
      MX)
        # Any priority, so long as the name asked for is one of them.
        if awk '{ print $NF }' <<< "$got" | grep -qixF "$(awk '{ print $NF }' <<< "$want")"; then status=ok; fi
        ;;
      SRV)
        if awk '{ print $(NF-1), $NF }' <<< "$got" | grep -qxF "$(awk '{ print $(NF-1), $NF }' <<< "$want")"; then
          status=ok
        fi
        ;;
      TXT)
        case "$want" in
          # Any policy: p=none is where it starts; p=quarantine once
          # mail-tester and the reports look clean.
          v=dmarc1*) status=ok ;;
          v=dkim1*)
            if [ "''${want##*p=}" = "''${got##*p=}" ]; then status=ok; fi
            ;;
          *)
            if [ "$(tr -s ' ' <<< "$got")" = "$want" ]; then status=ok; fi
            ;;
        esac
        ;;
      *)
        if grep -qixF "$want" <<< "$got"; then status=ok; fi
        ;;
    esac
  }

  missing_count=0
  # One list: the title, a row per record (mark, name, type, value; the
  # names padded to one width), then what differs, then the long values in
  # full (the rows shorten them). No records: only the empty line.
  show() {
    local title="$1" name type value mark shown line i width=4
    local -a names=() types=() values=() notes=() long=()
    while IFS="$US" read -r name type value; do
      [ -n "$name" ] || continue
      names+=("$name")
      types+=("$type")
      values+=("$value")
      if [ "''${#name}" -gt "$width" ]; then width="''${#name}"; fi
    done
    if [ "''${#names[@]}" -eq 0 ]; then echo; return 0; fi
    printf '%s\n' "$title"
    printf '     %-*s  %-5s  %s\n' "$width" NAME TYPE VALUE
    for i in "''${!names[@]}"; do
      name="''${names[$i]}"
      type="''${types[$i]}"
      value="''${values[$i]}"
      verdict "$name" "$type" "$value"
      case "$status" in
        ok) mark="✔" ;;
        differs)
          mark="≠"
          notes+=("$name $type is now: $found")
          missing_count=$((missing_count + 1))
          ;;
        *)
          mark="✘"
          missing_count=$((missing_count + 1))
          ;;
      esac
      shown="$value"
      if [ "''${#value}" -gt 60 ]; then
        shown="''${value:0:40}…''${value: -12}"
        long+=("$name $type, all on one line:" "  $value")
      fi
      printf '  %s  %-*s  %-5s  %s\n' "$mark" "$width" "$name" "$type" "$shown"
    done
    for line in "''${notes[@]}"; do printf '  %s\n' "$line"; done
    for line in "''${long[@]}"; do printf '%s\n' "$line"; done
    echo
  }

  if [ -n "$PLACEHOLDERS" ]; then
    echo "Placeholders: $PLACEHOLDERS. Put the real domains into the vault item matrix-mail-server (make-mail-account.sh, in the project's scripts folder, does it) and rebuild; until then these records are only an example." >&2
    echo
  fi

  # Fed by process substitution, not a pipe: show counts what is missing,
  # and a pipe would run it in a subshell that forgets the count.
  show "the server: $MAIL_HOST" < <(
    server_records
    if [ -n "$ipv4" ]; then record "$ipv4" PTR "$MAIL_HOST."; fi
    if [ -n "$ipv6" ]; then record "$ipv6" PTR "$MAIL_HOST."; fi
  )

  for d in "''${domains[@]}"; do
    show "$d" < <(domain_records "$d")
  done
  for r in "''${relays[@]}"; do
    show "''${r%%,*} (handed on: aliases)" < <(relay_records "$r")
  done

  if [ "$missing_count" = 0 ]; then
    echo "Every record is in place. Test it: send a mail to an address from https://www.mail-tester.com"
  else
    printf '%s\n' \
      "Add the ✘ and ≠ ones where each domain's DNS is run (the registrar's panel, or Hetzner DNS)." \
      "PTR is the reverse DNS of this server's addresses: Hetzner Console → the server → Networking →" \
      "the address's ⋯ menu → Edit Reverse DNS. The two SRV records are optional (few apps ask them)." \
      "Let's Encrypt asks for the certificate by itself once $MAIL_HOST and every mail.<domain> point here" \
      "(one certificate for all of them: a missing one holds it up) and port 80 is open."
  fi
''
