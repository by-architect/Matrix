# fct-browser-host — the browser add-on's way to hand a download to
# fct-download. The browser starts it for each download (native messaging)
# and reads its one answer. Returns the script text; browser.nix builds it.
{ downloadPath }:

''

  # ---------------------------------------------------------------------------
  # fct-browser-host — one request in, one answer out, on stdin and stdout.
  #
  # Native messaging: each message is its length (4 bytes, this machine's byte
  # order) and then that much JSON. The add-on (browser-extension/) sends
  #
  #   { "url": "https://…", "out": "/home/…/Downloads/file.zip",
  #     "referrer": "…", "userAgent": "…", "cookies": "<Netscape cookie file>",
  #     "from": "Zen" }
  #
  # and gets { "ok": true } once fct-download is started, or
  # { "ok": false, "error": "…" }, and then downloads it itself.
  #
  # stdout is the browser's: nothing but the answer may go there. What goes
  # wrong is said on stderr, which the browser shows in its console.
  #
  # fct-download runs in a transient user unit, not under this program: the
  # browser ends this program as soon as it has the answer, and closing the
  # browser must not stop a download.
  # ---------------------------------------------------------------------------

  FCT_DOWNLOAD=${downloadPath}

  # One message, or nothing. A request is a few kilobytes even with every
  # cookie of a site in it; anything far larger is not from the add-on.
  read_message() {
    local len
    len="$(head -c 4 | od -An -tu4 | tr -d ' \n')"
    case "$len" in
      ''' | *[!0-9]*) return 1 ;;
    esac
    if [ "$len" -eq 0 ] || [ "$len" -gt 1048576 ]; then return 1; fi
    head -c "$len"
  }

  # The length first, as four bytes, lowest first (x86 and ARM alike).
  reply() {
    local json="$1" n
    n="$(printf '%s' "$json" | wc -c)"
    printf '%b' "$(printf '\\0%o\\0%o\\0%o\\0%o' \
      $((n & 255)) $(((n >> 8) & 255)) $(((n >> 16) & 255)) $(((n >> 24) & 255)))"
    printf '%s' "$json"
  }

  refuse() {
    printf 'fct-browser-host: %s\n' "$1" >&2
    reply "$(jq -nc --arg e "$1" '{ ok: false, error: $e }')"
    exit 0
  }

  message="$(read_message)" || refuse "no request on stdin"
  field() { jq -r --arg k "$1" '.[$k] // "" | tostring' <<< "$message"; }
  url="$(field url)" || refuse "the request is not JSON"
  out="$(field out)"
  referrer="$(field referrer)"
  user_agent="$(field userAgent)"
  from="$(field from)"
  cookies="$(field cookies)"

  # What aria2c can fetch on its own; blob: and data: addresses exist only
  # inside the browser, and the add-on keeps those itself.
  case "$url" in
    http://* | https://* | ftp://*) ;;
    *) refuse "not an address aria2c can fetch: $url" ;;
  esac
  case "$url$out$referrer$user_agent$from" in
    *$'\n'* | *$'\r'*) refuse "a field has a line break in it" ;;
  esac
  case "$out" in
    /*) ;;
    *) refuse "the file to save is not a whole path: $out" ;;
  esac
  case "/$out/" in
    */../* | */./*) refuse "the file to save has . or .. in its path: $out" ;;
  esac
  [ -n "$from" ] || from="the browser"

  dir="''${XDG_RUNTIME_DIR:-/tmp}/fct/downloads"
  (umask 077 && mkdir -p "$dir") || refuse "cannot make $dir"
  id="$(date +%s%N)-$$"

  declare -a args=(--out "$out" --from "$from")
  if [ -n "$referrer" ]; then args+=(--referer "$referrer"); fi
  if [ -n "$user_agent" ]; then args+=(--user-agent "$user_agent"); fi
  if [ -n "$cookies" ]; then
    # Only this user can read it (umask), and fct-download deletes it when
    # the download ends.
    cookie_file="$dir/cookies-$id.txt"
    (umask 077 && printf '%s\n' "$cookies" > "$cookie_file") || refuse "cannot write the cookies to $dir"
    args+=(--cookies "$cookie_file")
  fi

  name="$(basename -- "$out")"
  if systemd-run --user --collect --quiet --unit="fct-download-$id" \
       --description="fct download: $name" \
       -- "$FCT_DOWNLOAD" "''${args[@]}" "$url" >/dev/null; then
    reply "$(jq -nc --arg unit "fct-download-$id" '{ ok: true, unit: $unit }')"
    exit 0
  fi

  # No user manager to start it in (an unusual session): on its own, in a
  # session of its own, so the browser does not take it down either.
  printf 'fct-browser-host: systemd-run failed; starting fct-download on its own\n' >&2
  if setsid -f "$FCT_DOWNLOAD" "''${args[@]}" "$url" </dev/null >/dev/null 2>&1; then
    reply '{"ok":true}'
    exit 0
  fi
  if [ -n "''${cookie_file:-}" ]; then rm -f -- "$cookie_file"; fi
  refuse "could not start fct-download"
''
