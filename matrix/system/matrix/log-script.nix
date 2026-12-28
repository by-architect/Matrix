# log-script — `matrix log`: every event of a kind, from every host
# (./default.nix puts it after common-script.nix).
#
# Two ways to read a kind: its whole history newest first, through a pager,
# or `--watch`, which follows new records live. Both render through one jq
# program, so a record looks the same whichever way it was read. Returns the
# script text.
{ ... }:

''
  # A log kind is read from one of two places, and which one is the only
  # difference between them:
  #
  #   journal-backed  journalctl with a -t selector. What every kind was.
  #   file-backed     a JSON file, named in services.matrix
  #                   .logPaths (or by a matrix-logger target, which registers
  #                   its own name the same way).
  #
  # Everything downstream is shared. Both sources yield JSON, both go through
  # the same projection, both render the same line — so `matrix log sync` looks
  # the same whether sync is a journal selector or a file on disk, and a host
  # can move a kind from one to the other without anyone relearning a command.
  #
  # matrix reads its own source directly, plus opens one SSH connection per
  # *other* declared host to read theirs the same way, merging every stream
  # into one timeline. No host is special-cased.

  LOG_TAB=$'\t'
  LOG_US=$'\x1f'

  # name + host -> path, baked at build time from every host's logPaths and
  # logger targets. The same log lives at a different path on each machine,
  # so the host matters. An entry without a host applies to every host.
  log_path_for() {
    jq -r --arg n "$1" --arg h "''${2:-$CURRENT_HOST}" '
      (map(select(.name == $n and .host == $h))
       + map(select(.name == $n and ((.host // "") == ""))))
      | (.[0].path // "")' \
      "$LOG_PATHS_JSON" 2>/dev/null || true
  }

  # Is this kind file-backed on any NixOS host? Then a NixOS host without a
  # file for it has nothing to show — it must not fall back to reading its
  # journal.
  #
  # A phone's files do not count here. A phone has no journal, so its own
  # file for a kind (its wrong PINs: password, its starts: boot) is just
  # where it keeps what a PC keeps in the journal. Counted, the phone's
  # password file hid every PC's wrong passwords: `matrix log password`,
  # and the desktop popups built on it, showed the phone alone.
  log_kind_is_file() {
    jq -e --arg n "$1" --slurpfile hosts "$HOSTS_JSON" '
      ($hosts[0] | map(.hostName)) as $nixos
      | any(.[]; .name == $n and ((.host // "") as $h | $h == "" or any($nixos[]; . == $h)))' \
      "$LOG_PATHS_JSON" >/dev/null 2>&1
  }

  # Is this kind a file anywhere, a phone included? Then it is a kind.
  log_kind_is_any_file() {
    jq -e --arg n "$1" 'any(.[]; .name == $n)' "$LOG_PATHS_JSON" >/dev/null 2>&1
  }

  # What a kind reads from, in words — the path for a file-backed kind, the
  # word "journal" otherwise. Only ever shown to a person.
  log_source_label() {
    local path
    path="$(log_path_for "$1" "''${2:-}")"
    if [ -n "$path" ]; then printf '%s' "$path"
    elif log_kind_is_file "$1" || ! journal_selector "$1" >/dev/null 2>&1; then
      printf 'nothing (no such log on this host)'
    else printf 'journal'; fi
  }

  # Does this host have anything to read for this kind? A file kind it does not
  # keep is nothing, not "fall back to the journal"; neither is a kind only a
  # phone keeps that the journal has no selector for.
  log_host_has() {
    [ -n "$(log_path_for "$1" "$2")" ] && return 0
    log_kind_is_file "$1" && return 1
    journal_selector "$1" >/dev/null 2>&1
  }

  # Every kind this host can show: the built-in journal ones, plus every name
  # with a file behind it. Deduplicated, because a name may be declared in
  # logPaths AND written by a logger target — that is the normal case, not a
  # mistake, and it must not show up twice in --help or the health check.
  LOG_KINDS_JOURNAL="all sync file build security-update boot network-device password access storage logger system login"

  log_kinds_all() {
    local seen=" " kind
    for kind in $LOG_KINDS_JOURNAL $(jq -r '.[].name' "$LOG_PATHS_JSON" 2>/dev/null); do
      case "$seen" in *" $kind "*) continue ;; esac
      seen="$seen$kind "
    done
    printf '%s' "''${seen# }"
  }
  LOG_KINDS="$(log_kinds_all)"
  LOG_KINDS="''${LOG_KINDS% }"

  # Every identifier this repo writes its own records under: what `all` reads.
  # journalctl has no "-t matrix-*", so they are named one by one; a new tool
  # that logs with log_output --journal --tag belongs here.
  LOG_TAGS_ALL="matrix-sync-backup-manager matrix-syncthing matrix-fct matrix-logger
    matrix-security-manager-build matrix-security-manager-boot matrix-security-manager-network-device
    matrix-security-manager-password matrix-security-manager-access matrix-security-update-start
    matrix-openvpn matrix-tor matrix-git-sync matrix-storage-manager matrix-storage-manager-music-room
    matrix-ssh-link matrix-inotify matrix-vdirsyncer-sync
    matrix-snapcast-source matrix-storage-watch matrix-drive-remount matrix-voice"

  # Selection is by SyslogIdentifier (-t) for everything this repo writes.
  #
  # Not by unit name: journalctl's -u only matches *system* units, so a selector
  # built on -u cannot see the user units sync-backup-manager and fct log through, and it
  # fails outright ("Failed to add filter for units: No data available") when a
  # glob matches nothing. SyslogIdentifier is a field on the record either way,
  # every -t ORs with every other -t, and systemd's own "Starting ..." chatter
  # carries a different identifier so it drops out for free.
  #
  # `system` and `login` are the exception: those are journald's own, not ours,
  # so they select natively rather than through an identifier we set.
  journal_selector() {
    local tag out=""
    case "$1" in
      all)
        for tag in $LOG_TAGS_ALL; do out="$out -t $tag"; done
        printf -- '%s' "''${out# }"
        ;;
      # Both movers of files, so one kind shows both: sync-backup-manager's own runs and
      # Syncthing's, which nothing else surfaces in the shared format.
      sync) printf -- '-t matrix-sync-backup-manager -t matrix-syncthing' ;;
      file) printf -- '-t matrix-fct' ;;
      logger) printf -- '-t matrix-logger' ;;
      security-update) printf -- '--all -t matrix-security-update-start' ;;
      build | boot | network-device | password | access) printf -- '-t matrix-security-manager-%s' "$1" ;;
      storage) printf -- '-t matrix-storage-watch' ;;

      # Native journald sources. security-manager used to run a watcher for each of these
      # that copied journald's own records back into the journal; reading the
      # original is the same information without the duplication.
      system) printf -- '-p err..emerg' ;;
      login) printf -- '-u sshd.service -u systemd-logind.service' ;;

      *) return 1 ;;
    esac
  }

  # Does this kind resolve at all — as a file, or as a journal selector?
  #
  # File first: a name in logPaths shadows a built-in of the same name on
  # purpose. That is how a host moves `sync` off the journal and onto sync-backup-manager's
  # own JSON file without the command changing.
  log_kind_valid() {
    log_kind_is_any_file "$1" && return 0
    journal_selector "$1" >/dev/null 2>&1
  }

  # Only our own records, for a kind this host reads from the journal?
  #
  # Our tools log twice under their tag: the structured record, and whatever
  # they print to stderr, which systemd files under the same identifier. A
  # failed sync dumps rsync's whole verbose output that way — hundreds of
  # lines, each of which used to show up in `matrix log sync` as a record of
  # its own with status "success". The records that carry our fields say the
  # same thing in one line; the raw output stays in the journal for digging.
  #
  # Files hold records already, and journald's own kinds have no fields of
  # ours to require.
  log_structure() {
    case "$1" in
      security-update) printf 'update:%s' "$2" ;;
      # Errors only: a container's routine lines are left out.
      system) printf errors ;;
      login) printf 0 ;;
      *) if [ -n "$(log_path_for "$1" "$2")" ]; then printf 0; else printf 1; fi ;;
    esac
  }

  # --- one renderer ---------------------------------------------------------
  #
  # Every record goes through this one jq program, once, per source: a 20 MB
  # file is one jq process, not one per line. It takes raw lines (jq -R), so
  # an ssh banner or a half-written line is skipped rather than ending the
  # stream, and writes "<key>\t<payload>" — the key being microseconds since
  # the epoch, which is what lets several sources be merged into one timeline
  # with `sort -m` without anyone parsing a date.
  #
  #   $mode        line (the colored line log_output prints), json (the
  #                record), or notify (the line plus the fields a desktop
  #                notification needs, joined with 0x1f)
  #   $structured  "1": keep only records that carry our own fields;
  #                "errors": leave out container lines that are not errors
  #   $outcomes    "1": keep only finished work — no "started"
  #
  # The projection is the same as log_json_projection in printer-helper-lib
  # (the one matrix-logger writes its files with), so a record read from a file
  # and the same record read from the journal come out identical. Colors and
  # the --error/--alerts switches come from the environment.
  LOG_JQ="$(cat <<'JQ'
  def str: if type == "string" then . elif . == null then "" else tostring end;
  def flat: str | gsub("[\t\r\n]+"; " ");
  def env_or($name): ($ENV[$name] // "") | str;

  # "2026-10-08T15:06:36+03:00" -> seconds; 0 when it is not a date.
  def iso_epoch:
    (str | capture("^(?<base>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})([.][0-9]+)?(?<tz>Z|[+-][0-9]{2}:?[0-9]{2})?$") // null) as $m
    | if $m == null then 0
      else (($m.base + "Z") | fromdateiso8601) as $t
        | if ($m.tz // "Z") == "Z" then $t
          else ($m.tz | capture("(?<s>[+-])(?<h>[0-9]{2}):?(?<n>[0-9]{2})")) as $o
            | (($o.h | tonumber) * 3600 + ($o.n | tonumber) * 60) as $off
            | if $o.s == "+" then $t - $off else $t + $off end
          end
      end;

  def key:
    if .__REALTIME_TIMESTAMP then (.__REALTIME_TIMESTAMP | tonumber)
    elif (.epoch | str) != "" then ((.epoch | str | tonumber) * 1000000)
    else (((.MATRIX_DATE // .date) | iso_epoch) * 1000000) end
    | floor;

  ${import ../../helpers/container-status-jq.nix}
  def project:
    {
      host:    (.MATRIX_HOST // .host // ._HOSTNAME // "?"),
      date:    (.MATRIX_DATE // .date
                // (if .__REALTIME_TIMESTAMP then (.__REALTIME_TIMESTAMP | tonumber / 1000000 | todate) else null end)),
      service: (.MATRIX_SERVICE // .service // "systemd"),
      command: (.MATRIX_COMMAND // .command
                // ((._SYSTEMD_UNIT // .SYSLOG_IDENTIFIER // "") | str | sub("\\.service$"; ""))),
      status:  (.MATRIX_STATUS // container_status // .status
                // (if ((.PRIORITY // "6") | str | tonumber) <= 3 then "fail"
                    elif ((.PRIORITY // "6") | str | tonumber) == 4 then "warn"
                    else "success" end)),
      name:    (.MATRIX_NAME // .name),
      source:  (.MATRIX_SOURCE // .source),
      target:  (.MATRIX_TARGET // .target),
      total:   (.MATRIX_TOTAL // .total),
      size:    (.MATRIX_SIZE // .size),
      data:    (.MATRIX_DATA // .data),
      log:     (.MATRIX_LOG // .log
                // (if (.MATRIX_STATUS // .status) then null else (.MESSAGE | str) end)),
      epoch:   (.epoch
                // (if .__REALTIME_TIMESTAMP then (.__REALTIME_TIMESTAMP | tonumber / 1000000 | floor | tostring) else null end))
    } + (if (.MATRIX_ALERT // .alert) then {alert: true} else {} end);

  # relative_time from printer-helper-lib, in jq.
  def ago($t):
    (now - $t) as $d
    | if $t <= 0 then ""
      elif $d < 60 then "just now"
      elif $d < 3600 then "\($d / 60 | floor)m ago"
      elif $d < 86400 then "\($d / 3600 | floor)h ago"
      elif $d < 604800 then "\($d / 86400 | floor)d ago"
      elif $d < 2592000 then "\($d / 604800 | floor)w ago"
      elif ($t | strflocaltime("%Y")) == (now | strflocaltime("%Y")) then ($t | strflocaltime("%d %b %H:%M"))
      else ($t | strflocaltime("%d %b %Y")) end;

  def role($s):
    if $s == "started" then ""
    elif $s == "success" then env_or("C_SUCCESS")
    elif $s == "warn" then env_or("C_WARNING")
    elif $s == "fail" then env_or("C_ERROR")
    else env_or("C_WARNING") end;

  # [label: value], label and brackets receding, the value in its color — the
  # same line log_output prints.
  def field($color; $label; $value):
    ($value | flat) as $v
    | if $v == "" then empty
      else env_or("C_DIM") + "[" + $label + ": " + env_or("C_RESET") + $color + $v
           + env_or("C_DIM") + "]" + env_or("C_RESET") end;

  # Two lines per record, so a long one does not run off the screen: who,
  # when and how it went on the first, what it was about indented under it.
  # The break is written as 0x1e, not a newline: every record has to stay one
  # line until after the merge (sort -m), the --limit count and the watch
  # loop, and log_break turns it into the real break at the very end.
  def line($r; $t):
    role($r.status | str) as $rc
    | ([ field(env_or("C_ACCENT"); "host"; $r.host),
         field(env_or("C_DIM"); "date"; ago($t)),
         field(env_or("C_INFO"); "service"; $r.service),
         field(env_or("C_MUTED"); "command"; $r.command),
         field(env_or("C_BOLD") + $rc; "status"; $r.status),
         field(env_or("C_BOLD"); "name"; $r.name) ] | join(" ")) as $head
    | ([ field(env_or("C_MUTED"); "source"; $r.source),
         field(env_or("C_ACCENT"); "target"; $r.target),
         field(env_or("C_INFO"); "total"; $r.total),
         field(env_or("C_INFO"); "size"; (if ($r.size | flat) == "" then "" else ($r.size | flat) + " MB" end)),
         field(env_or("C_MUTED"); "data"; $r.data),
         field($rc; "log"; $r.log) ] | join(" ")) as $rest
    | if $rest == "" then $head else $head + "\u001e    " + $rest end;

  try (
    fromjson
    # Public build targets may only report their own update starts. Take
    # the host from the connection and discard all unrelated log fields.
    | if ($structured | startswith("update:")) then
        select(.MATRIX_SERVICE == "matrix" and .MATRIX_COMMAND == "security-update"
          and .MATRIX_STATUS == "started" and (.__REALTIME_TIMESTAMP | tonumber) > 0
          and (.MATRIX_NAME | type == "string" and length <= 12000
               and test("^[a-zA-Z0-9+._?=-]+(, [a-zA-Z0-9+._?=-]+)*$")))
        | {__REALTIME_TIMESTAMP, MATRIX_SERVICE, MATRIX_COMMAND, MATRIX_STATUS, MATRIX_NAME,
           MATRIX_HOST: ($structured | ltrimstr("update:"))}
      else . end as $raw
    | select(($raw | type) == "object")
    | select($structured != "1" or $raw.MATRIX_SERVICE != null or $raw.service != null)
    | select($structured != "errors" or ($raw | container_status) != "success")
    | ($raw | key) as $k
    | ($raw | project) as $r
    # Nothing to say: journald metadata with no content of ours. Every content
    # field counts — network-device records carry their whole payload in data.
    | select([$r.name, $r.source, $r.target, $r.total, $r.size, $r.data, $r.log] | map(flat) | any(. != ""))
    | select(env_or("MATRIX_LOG_ONLY_ERRORS") != "1" or $r.status == "fail" or $r.status == "warn")
    | select(env_or("MATRIX_LOG_ONLY_ALERTS") != "1" or $r.alert == true)
    | select($outcomes != "1" or ($r.status | str) != "started")
    | ($k | tostring) + "\t" + (
        if $mode == "json" then ($r + {epoch: ($r.epoch // (($k / 1000000) | floor | tostring))} | tojson)
        elif $mode == "notify" then
          ([ line($r; $k / 1000000), $r.host, $r.service, $r.command, $r.status, $r.name,
             $r.source, $r.target, $r.log, $r.data, (if $r.alert then "true" else "" end) ]
           | map(flat) | join("\u001f"))
        else line($r; $k / 1000000) end)
  ) catch empty
  JQ
  )"
  export LOG_JQ

  # The renderer's line break (0x1e, see line above) made real, once the
  # records no longer have to be one line each.
  log_break() {
    tr '\036' '\n' 2>/dev/null
  }

  # Run the renderer over one stream. --unbuffered only when following: then
  # every record has to reach the screen as it happens, while a history is
  # better served by jq's own buffering.
  log_jq() {
    local mode="$1" structured="$2" outcomes="''${3:-0}" follow="''${4:-0}"
    if [ "$follow" = 1 ]; then
      jq -R -r --unbuffered --arg mode "$mode" --arg structured "$structured" \
        --arg outcomes "$outcomes" "$LOG_JQ" 2>/dev/null
    else
      jq -R -r --arg mode "$mode" --arg structured "$structured" \
        --arg outcomes "$outcomes" "$LOG_JQ" 2>/dev/null
    fi
  }

  # --- reading one source ------------------------------------------------------
  #
  # The script that runs on each host — remotely over ssh for every host but
  # this one, so it is plain bash with no access to our shell library.
  #
  # NO SINGLE QUOTES IN WHAT THIS PRINTS. It is handed to other hosts as
  # `ssh ... "bash -c '<script>'"`, so one apostrophe closes that quoting and
  # the remote silently produces nothing while the local host keeps working.
  # That is exactly how cross-host `matrix log` broke once: local events
  # showed, every other host stayed empty, and it looked like an SSH fault.
  # The smoke tests assert these scripts stay quote-free.
  #
  #   newest   the whole history, newest first (the newest $cap, when set)
  #   backlog  the last $cap records, oldest first
  #   follow   new records as they are written, until killed
  #   replay   the last $cap records and new ones in a single read
  log_source_script() {
    local kind="$1" host="$2" how="$3" cap="$4" path selector
    path="$(log_path_for "$kind" "$host")"

    if [ -n "$path" ]; then
      case "$how" in
        # tac reads from the end, so the newest record is out first however
        # big the file is. The rolled-over copy (<file>.1) is older than the
        # live file, so it follows it.
        newest)
          if [ -n "$cap" ]; then
            printf '{ tac "%s"; tac "%s.1"; } 2>/dev/null | head -n %s\n' "$path" "$path" "$cap"
          else
            printf '{ tac "%s"; tac "%s.1"; } 2>/dev/null\n' "$path" "$path"
          fi
          ;;
        # A missing file is not an error: it is what a host that has never run
        # this service looks like.
        backlog) printf 'tail -n %s "%s" 2>/dev/null || true\n' "$cap" "$path" ;;
        # -F, not -f: the file is rotated by whatever writes it, and -F reopens
        # by name when that happens rather than holding a deleted inode and
        # going silent. --retry so a path that does not exist yet is waited for.
        follow) printf 'tail -F -n 0 --retry "%s" 2>/dev/null\n' "$path" ;;
        replay) printf 'exec tail -F -n %s -s 0.25 "%s" 2>/dev/null\n' "$cap" "$path" ;;
      esac
      return 0
    fi

    # A file log this host does not keep, or a phone's log the journal has no
    # selector for: nothing to read here. Never an empty selector, which
    # would read the whole journal.
    if log_kind_is_file "$kind" || ! selector="$(journal_selector "$kind")"; then
      printf 'true\n'
      return 0
    fi
    # Always JSON on the wire, whatever the kind: see the renderer.
    case "$how" in
      newest)
        printf 'journalctl -r -o json --no-pager %s%s 2>/dev/null || true\n' "''${cap:+-n $cap }" "$selector"
        ;;
      backlog)
        printf 'journalctl -n %s -o json --no-pager %s 2>/dev/null || true\n' "$cap" "$selector"
        ;;
      replay)
        printf 'exec journalctl -f -n %s -o json --no-pager %s 2>/dev/null\n' "$cap" "$selector"
        ;;
      # Retrying rather than exiting means a unit that starts later gets
      # picked up, and saying so once beats a silent terminal. -n 0, because
      # the backlog was already printed.
      follow)
        cat <<REMOTE_SCRIPT
  announced=0
  while true; do
    if ! journalctl -f -n 0 -o json --no-pager $selector 2>/dev/null; then
      if [ "\$announced" = 0 ]; then
        echo "no journal entries match [$selector] on this host yet; waiting" >&2
        announced=1
      fi
    fi
    sleep 30
  done
  REMOTE_SCRIPT
        ;;
    esac
  }

  # One source, rendered: "<key>\t<payload>" per record, in the order the
  # source gives them.
  #
  # A subshell function, because it turns errexit and pipefail off: an
  # unreachable host or a reader that stopped early is an answer to report,
  # not a reason to end the whole command. It always runs in a process
  # substitution or in the background anyway.
  log_stream() (
    host="$1" ip="$2" port="$3" user="$4" kind="$5" how="$6" cap="$7" mode="$8" outcomes="''${9:-0}"
    structured="$(log_structure "$kind" "$host")"
    strict=()
    if [ "$kind" = security-update ]; then strict=(-o StrictHostKeyChecking=yes); fi
    follow=0
    [ "$how" = follow ] && follow=1
    script="$(log_source_script "$kind" "$host" "$how" "$cap")"

    set +e +o pipefail
    if [ "$host" = "$CURRENT_HOST" ]; then
      bash -c "$script" 2>/dev/null | log_jq "$mode" "$structured" "$outcomes" "$follow"
    else
      ssh "''${strict[@]}" "''${SSH_OPTS[@]}" -o ServerAliveInterval=15 -p "$port" "$user@$ip" "bash -c '$script'" 2>/dev/null \
        | log_jq "$mode" "$structured" "$outcomes" "$follow"
      # 255 is ssh's own failure: the host did not answer. A history that
      # silently lacked a machine would read as "nothing happened there".
      if [ "''${PIPESTATUS[0]}" = 255 ] && [ "$how" = newest ]; then
        if [ "$mode" = line ]; then
          printf '99999999999999999\t%s[host: %s]%s %sunreachable — its %s records are not in this list%s\n' \
            "$C_DIM" "$host" "$C_RESET" "$C_WARNING" "$kind" "$C_RESET"
        else
          printf '%s%s is unreachable — its %s records are left out%s\n' "$C_WARNING" "$host" "$kind" "$C_RESET" >&2
        fi
      fi
    fi
    exit 0
  )

  # --limit N: at most N records, after the merge.
  log_limit() {
    if [ -n "''${LOG_LIMIT:-}" ]; then head -n "$LOG_LIMIT"; else cat 2>/dev/null; fi
  }

  # The pager, when there is a person to page for. less keeps the colors with
  # -R, gets out of the way when everything fits on one screen (-F), and
  # leaves the screen as it was (-X); options already in LESS come after
  # these and still apply. MATRIX_PAGER or PAGER pick another one — `more`
  # works too, it passes the colors through as they are.
  log_pager() {
    if [ "''${LOG_PAGER:-1}" != 1 ] || [ ! -t 1 ]; then
      cat 2>/dev/null
      return 0
    fi
    local pager="''${MATRIX_PAGER:-''${PAGER:-less}}"
    LESS="-RFX''${LESS:+ $LESS}"
    export LESS
    # Word-split on purpose: PAGER is a command line ("less -S").
    # shellcheck disable=SC2086
    $pager || true
  }

  # --- the history: newest first, every host -----------------------------------
  #
  # Each source already comes newest first (tac, journalctl -r), so merging is
  # all that is left: `sort -m` takes the newest line of whichever source has
  # it, and starts writing as soon as every source has said one thing. The
  # pager has the first screen while the rest of a 20 MB file is still being
  # read.
  #
  # The sources are process substitutions, one per host and kind, and their
  # number is only known here — hence the command built as text for eval. Host
  # names and kinds go in through the arrays below, never into that text.
  LOG_S_HOST=()
  LOG_S_IP=()
  LOG_S_PORT=()
  LOG_S_USER=()
  LOG_S_KIND=()

  log_sources() {
    local host ip port user kind
    local -a ordinary=()
    LOG_S_HOST=() LOG_S_IP=() LOG_S_PORT=() LOG_S_USER=() LOG_S_KIND=()
    # Only this tag follows the build access list. A public server like
    # osiris stays outside every other log and monitoring list.
    for kind in "$@"; do
      if [ "$kind" != security-update ]; then
        ordinary+=("$kind")
        continue
      fi
      LOG_S_HOST+=("$CURRENT_HOST") LOG_S_IP+=("") LOG_S_PORT+=("") LOG_S_USER+=("") LOG_S_KIND+=("$kind")
      while IFS=$'\t' read -r host ip port user; do
        LOG_S_HOST+=("$host") LOG_S_IP+=("$ip") LOG_S_PORT+=("$port")
        LOG_S_USER+=("$user") LOG_S_KIND+=("$kind")
      done < <(jq -r 'to_entries[] | select(.value.system == "nixos")
        | [.key, .value.ip, .value.port, .value.user] | @tsv' "$BUILD_TARGETS")
    done
    set -- "''${ordinary[@]}"
    [ "$#" -gt 0 ] || return 0
    while IFS=$'\t' read -r host ip port user; do
      for kind in "$@"; do
        log_host_has "$kind" "$host" || continue
        LOG_S_HOST+=("$host") LOG_S_IP+=("$ip") LOG_S_PORT+=("$port")
        LOG_S_USER+=("$user") LOG_S_KIND+=("$kind")
      done
    done < <(hosts_tsv "$HOSTS_JSON")
    # A device that is no NixOS host (the phone) has no journal: only the
    # files named for it (its wrong PINs: password; its starts: boot).
    while IFS=$'\t' read -r host ip port user; do
      is_nixos_host "$host" && continue
      for kind in "$@"; do
        [ -n "$(log_path_for "$kind" "$host")" ] || continue
        LOG_S_HOST+=("$host") LOG_S_IP+=("$ip") LOG_S_PORT+=("$port")
        LOG_S_USER+=("$user") LOG_S_KIND+=("$kind")
      done
    done < <(hosts_tsv "$DEVICES_JSON")
  }

  # Every source of log_sources, merged newest first: "<key>\t<payload>".
  # `cap` and `outcomes` pass straight to log_stream.
  log_merged_newest() {
    local mode="$1" cap="$2" outcomes="$3" i cmd
    cmd="LC_ALL=C sort -m -t \"\$LOG_TAB\" -k1,1nr --batch-size=64"
    for i in "''${!LOG_S_HOST[@]}"; do
      cmd+=" <(log_stream \"\''${LOG_S_HOST[$i]}\" \"\''${LOG_S_IP[$i]}\" \"\''${LOG_S_PORT[$i]}\""
      cmd+=" \"\''${LOG_S_USER[$i]}\" \"\''${LOG_S_KIND[$i]}\" newest \"$cap\" \"$mode\" \"$outcomes\")"
    done
    # sort's own complaint when a pager quits early ("write failed") is not
    # news; the sources' messages still come through, they are not sort's.
    eval "$cmd 2>/dev/null"
  }

  log_page() {
    log_sources "$@"
    if [ "''${#LOG_S_HOST[@]}" -eq 0 ]; then
      note "no host keeps a log called $*"
      return 0
    fi
    # `|| true`: quitting the pager early ends everything upstream of it with
    # SIGPIPE, which is the normal way out of a pager, not a failure.
    { log_merged_newest "$LOG_FMT" "" 0 | cut -f2- 2>/dev/null | log_limit | log_break | log_pager; } || true
  }

  # --- watching: the last few, then live ----------------------------------------

  # How many past records each source contributes before the live part.
  MATRIX_LOG_BACKLOG="''${MATRIX_LOG_BACKLOG:-30}"

  # Set by `matrix log --error` / `--alerts`. Exported because the readers run
  # in subshells and in `setsid bash -c`, which inherit the environment but not
  # the shell's variables; the renderer reads them from there too.
  MATRIX_LOG_ONLY_ERRORS="''${MATRIX_LOG_ONLY_ERRORS:-0}"
  MATRIX_LOG_ONLY_ALERTS="''${MATRIX_LOG_ONLY_ALERTS:-0}"
  MATRIX_LOG_NOTIFY="''${MATRIX_LOG_NOTIFY:-0}"
  export MATRIX_LOG_ONLY_ERRORS MATRIX_LOG_ONLY_ALERTS MATRIX_LOG_NOTIFY

  # The opening screen of --watch: every source's recent history, merged into
  # one timeline oldest to newest, so the newest event is the last line printed
  # and the live tail continues from there. Fetched in parallel, so the wait is
  # as long as the slowest host rather than the sum of them.
  #
  # The backlog is history, and history is not news: it is never notified.
  log_watch_backlog() {
    local dir i
    dir="$(mktemp -d)"
    for i in "''${!LOG_S_HOST[@]}"; do
      log_stream "''${LOG_S_HOST[$i]}" "''${LOG_S_IP[$i]}" "''${LOG_S_PORT[$i]}" "''${LOG_S_USER[$i]}" \
        "''${LOG_S_KIND[$i]}" backlog "''${LOG_LIMIT:-$MATRIX_LOG_BACKLOG}" "$LOG_FMT" > "$dir/$i" &
    done
    wait
    { LC_ALL=C sort -n -s -t "$LOG_TAB" -k1,1 "$dir"/* 2>/dev/null | cut -f2- | log_break; } || true
    rm -rf "$dir"
  }

  log_watch() {
    local i fmt="$LOG_FMT" how=follow cap="" retry=0
    log_sources "$@"
    if [ "''${#LOG_S_HOST[@]}" -eq 0 ]; then
      note "no host keeps a log called $*"
      return 0
    fi
    [ "$MATRIX_LOG_NOTIFY" = 1 ] && fmt=notify

    # The room bridge remembers what it posted. Give each source its own
    # continuous history + follow read, including on reconnect. An offline
    # machine cannot hold up the others, and there is no gap before -f.
    # Interactive watches and desktop popups keep their sorted opening screen.
    if [ "$fmt" = json ] && [ "''${MATRIX_LOG_REPLAY:-0}" = 1 ]; then
      how=replay
      cap="''${LOG_LIMIT:-$MATRIX_LOG_BACKLOG}"
      [[ "$cap" =~ ^[0-9]+$ ]] || { fail "Invalid log backlog"; return 1; }
    else
      log_watch_backlog
    fi

    # Each source's pipeline (ssh/tail source + local renderer) is started
    # under `setsid`, which makes that pipeline's own shell both a new session
    # leader AND a new process group leader — every child it spawns (ssh, the
    # remote bash -c, tail -F, jq) inherits that same process group. Each
    # pipeline records its own $BASHPID (== its PGID) to a file; cleanup reads
    # those files and kills each whole group at once via `kill -- -PGID`. A
    # plain `kill $pid` on just the top subshell would leave ssh/tail orphaned
    # and still running — and still writing output — after Ctrl+C.
    #
    # Not `local`: the EXIT trap fires after this function has returned, when
    # a local would already be out of scope.
    #
    # `setsid --fork` returns at once, so `wait` cannot track the followers
    # (and `setsid --wait` stops Ctrl+C reaching this script's trap). The
    # `sleep infinity &` below is what is waited on instead: a plain background
    # job whose wait a signal to the group genuinely interrupts.
    MATRIX_LOG_PGID_DIR="$(mktemp -d)"
    MATRIX_LOG_SLEEP_PID=""
    cleanup() {
      local f
      # A bridge restart signals just this shell. Its sleeper must also
      # close the output pipes before the bridge can finish waiting on us.
      if [ -n "$MATRIX_LOG_SLEEP_PID" ]; then
        kill "$MATRIX_LOG_SLEEP_PID" 2>/dev/null || true
      fi
      for f in "$MATRIX_LOG_PGID_DIR"/*; do
        [ -e "$f" ] || continue
        # KILL, not TERM: a reachability probe blocked inside connect() would
        # not act on TERM until its ConnectTimeout ran out.
        kill -9 -- "-$(cat "$f")" 2>/dev/null || true
      done
      rm -rf "$MATRIX_LOG_PGID_DIR"
    }
    trap cleanup EXIT
    trap 'exit 0' INT TERM

    for i in "''${!LOG_S_HOST[@]}"; do
      local host="''${LOG_S_HOST[$i]}" kind="''${LOG_S_KIND[$i]}" structured
      structured="$(log_structure "$kind" "$host")"
      if [ "$how" = replay ]; then
        # Retry security logs promptly without making every file on an
        # offline machine open another SSH connection every two seconds.
        case "$kind" in
          password | login | access | boot) retry=2 ;;
          *) retry=30 ;;
        esac
      fi

      # NOTE: no single quotes anywhere in this block. It is the argument of
      # bash -c '...', so one apostrophe silently ends the string.
      setsid --fork bash -c '
        echo "$BASHPID" > "$1" || exit 0
        host="$2"; ip="$3"; port="$4"; user="$5"; current_host="$6"; script="$7"; fmt="$8"
        # What this kind is read from, for the connecting line only. A
        # file-backed kind names its path, so a quiet screen says which file
        # it is waiting on.
        source="$9"; structured="''${10}"; retry="''${11}"
        check=accept-new
        if [[ $structured == update:* ]]; then check=yes; fi
        keepalive=(-o ServerAliveInterval=15)
        if [ "$retry" != 0 ]; then
          keepalive=(-o ServerAliveInterval=5 -o ServerAliveCountMax=2)
        fi
        tab="$(printf "\t")"; us="$(printf "\037")"; rs="$(printf "\036")"
        # A newline on its own: $(...) drops trailing ones, so the dot keeps it.
        nl="$(printf "\n.")"; nl="''${nl%.}"
        read_source() {
          if [ "$host" = "$current_host" ]; then
            [ "$fmt" = json ] || printf "%s[%s]%s %swatching own %s...%s\n" \
              "$C_ACCENT" "$host" "$C_RESET" "$C_DIM" "$source" "$C_RESET" >&2
            bash -c "$script"
            return
          fi
          if [ "$retry" = 0 ] && ! ssh -n -o ConnectTimeout=2 -o BatchMode=yes -o StrictHostKeyChecking="$check" \
                -p "$port" "$user@$ip" true 2>/dev/null; then
            printf "%s[%s]%s %sunreachable, not watching%s\n" \
              "$C_ACCENT" "$host" "$C_RESET" "$C_ERROR" "$C_RESET" >&2
            return
          fi
          [ "$fmt" = json ] || printf "%s[%s]%s %swatching %s via ssh...%s\n" \
            "$C_ACCENT" "$host" "$C_RESET" "$C_DIM" "$source" "$C_RESET" >&2
          ssh -n -o ConnectTimeout=5 -o BatchMode=yes -o StrictHostKeyChecking="$check" \
            "''${keepalive[@]}" -p "$port" "$user@$ip" \
            "bash -c '"'"'$script'"'"'" 2>/dev/null
        }
        while [ -e "$1" ]; do
          read_source | jq -R -r --unbuffered --arg mode "$fmt" --arg structured "$structured" \
              --arg outcomes 0 "$LOG_JQ" 2>/dev/null \
           | while IFS= read -r line; do
               rec="''${line#*"$tab"}"
               if [ "$fmt" = notify ]; then
                 IFS="$us" read -r -a f <<< "$rec"
                 printf "%s\n" "''${f[0]//"$rs"/"$nl"}"
                 log_notify "''${f[1]:-}" "''${f[2]:-}" "''${f[3]:-}" "''${f[4]:-}" "''${f[5]:-}" \
                   "''${f[6]:-}" "''${f[7]:-}" "''${f[8]:-}" "''${f[9]:-}" "''${f[10]:-}"
               else
                 printf "%s\n" "''${rec//"$rs"/"$nl"}"
               fi
             done
          [ "$retry" = 0 ] && break
          sleep "$retry"
        done
      ' _ "$MATRIX_LOG_PGID_DIR/$i" "$host" "''${LOG_S_IP[$i]}" "''${LOG_S_PORT[$i]}" "''${LOG_S_USER[$i]}" \
        "$CURRENT_HOST" "$(log_source_script "$kind" "$host" "$how" "$cap")" "$fmt" \
        "$(log_source_label "$kind" "$host")" "$structured" "$retry" &
    done

    sleep infinity &
    MATRIX_LOG_SLEEP_PID=$!
    wait "$MATRIX_LOG_SLEEP_PID"
  }

  # --- desktop notifications -----------------------------------------------------
  #
  # `matrix log <kind> --notify` puts every record it prints on screen as a
  # desktop notification too, through dms, and keeps doing it until Ctrl+C.
  # With --error it notifies only the failures, which is the combination worth
  # leaving running: a tail nobody is watching that speaks up when something
  # breaks. Notifications are for the live part only — see log_watch_backlog.
  #
  # dms is a per-user desktop package and deliberately NOT a runtimeInput of
  # matrix: baking it in would drag the whole DankMaterialShell closure onto
  # every host, including a headless server that will never show a
  # notification. So it is resolved at runtime instead, and cached, because
  # this runs per record.
  MATRIX_DMS_BIN=""
  log_notify_bin() {
    [ -n "$MATRIX_DMS_BIN" ] && { printf '%s' "$MATRIX_DMS_BIN"; return 0; }
    local p
    for p in "$(command -v dms 2>/dev/null || true)" \
             "''${HOME:-/home/''${USER:-root}}/.nix-profile/bin/dms" \
             "/etc/profiles/per-user/''${USER:-$(id -un)}/bin/dms" \
             "/run/current-system/sw/bin/dms"; do
      if [ -n "$p" ] && [ -x "$p" ]; then
        MATRIX_DMS_BIN="$p"
        printf '%s' "$p"
        return 0
      fi
    done
    return 1
  }
  export -f log_notify_bin

  # dms has no urgency flag, so severity is carried by how long the
  # notification stays up and which icon it gets. A failure that vanishes in
  # five seconds is a failure you miss.
  log_notify() {
    local host="$1" service="$2" command="$3" status="$4" name="$5"
    local source="$6" target="$7" log="$8" data="$9" alert="''${10:-}"
    local icon timeout summary body dmsbin what how

    dmsbin="$(log_notify_bin)" || return 0

    case "$status" in
      fail) icon="material:error";   timeout=15000 ;;
      warn) icon="material:warning"; timeout=10000 ;;
      *)    icon="material:info";    timeout=5000 ;;
    esac

    if [ "$alert" = true ] && [[ "$command" =~ ^(password|boot|wake|access)$ ]]; then
      # A security alert (security-manager's, or a phone's): which machine
      # and what happened, said in the record's own words below. This
      # machine starting or waking up is no news to the one sitting at it.
      if [ "$host" = "''${HOSTNAME:-}" ] && [[ "$command" =~ ^(boot|wake)$ ]]; then
        return 0
      fi
      case "$command" in
        password) summary="Wrong password on $host"; icon="material:password" ;;
        boot) summary="$host started"; icon="material:power_settings_new" ;;
        wake) summary="$host woke up"; icon="material:power_settings_new" ;;
        *) summary="Security alert on $host"; icon="material:gpp_maybe" ;;
      esac
      timeout=30000
      body="''${log:-''${data:-$status}}"
    elif [ "$alert" = true ]; then
      # A run's own start or end, as its writer marked it: said the way a
      # person would ("Backup finished"), with what it did below and the
      # machine only when it is not this one.
      case "$command" in
        rsync) what="Sync" ;;
        borg) what="Backup" ;;
        *) what="''${command:-$service}" ;;
      esac
      case "$status" in
        started) how="running" ;;
        success) how="finished" ;;
        warn) how="finished with warnings" ;;
        fail) how="failed" ;;
        *) how="$status" ;;
      esac
      summary="$what $how"
      body="''${name:-$service}"
      [ -n "$log" ] && body="$body · $log"
      [ "$host" = "''${HOSTNAME:-}" ] || body="$body · on $host"
    else
      # Summary is what shows when the notification is collapsed, so it
      # carries the three things that identify the event: which machine, what
      # ran, how it went.
      summary="$host · ''${service}''${command:+/$command} · $status"

      # Body is whatever the record actually carried, in the same order the
      # rendered line uses, skipping the fields that are empty.
      body=""
      [ -n "$name" ] && body="$name"
      [ -n "$source" ] && body="''${body:+$body }$source"
      [ -n "$target" ] && body="''${body:+$body -> }$target"
      [ -n "$log" ] && body="''${body:+$body — }$log"
      [ -n "$data" ] && [ -z "$log" ] && body="''${body:+$body — }$data"
      [ -n "$body" ] || body="$status"
    fi

    # Never let the notifier take the reader down with it: a dms that is not
    # running must not end a tail that is otherwise working.
    "$dmsbin" notify "$summary" "$body" \
      --app "matrix log" --icon "$icon" --timeout "$timeout" \
      >/dev/null 2>&1 || true
  }
  export -f log_notify

  # --- the command ----------------------------------------------------------------

  LOG_FMT=line
  LOG_PAGER=1
  LOG_LIMIT=""

  cmd_log() {
    local watch=0 notify=0 kind
    local -a kinds=()
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --json) LOG_FMT=json ;;
        -w | --watch | -f | --follow) watch=1 ;;
        # Only the records that went wrong. The status vocabulary is four
        # words and exactly two of them mean "something is wrong", so this is
        # a filter on the field rather than a grep over the rendered line — a
        # path containing the word "fail" does not match.
        --error | --errors) MATRIX_LOG_ONLY_ERRORS=1 ;;
        # Only what the writer marked as an alert (log_output --alert): a
        # backup or sync run that did real work, ran long, or failed.
        --alerts) MATRIX_LOG_ONLY_ALERTS=1 ;;
        --notify) notify=1 ;;
        --no-pager) LOG_PAGER=0 ;;
        --limit)
          LOG_LIMIT="''${2:-}"
          shift
          ;;
        --limit=*) LOG_LIMIT="''${1#*=}" ;;
        -*) fail "unknown option for matrix log: $1"; return 1 ;;
        *) kinds+=("$1") ;;
      esac
      shift
    done
    export MATRIX_LOG_ONLY_ERRORS MATRIX_LOG_ONLY_ALERTS

    if [ -n "$LOG_LIMIT" ] && { [ -n "''${LOG_LIMIT//[0-9]/}" ] || [ "$LOG_LIMIT" -lt 1 ]; }; then
      fail "--limit takes a number of records, like --limit 200"
      return 1
    fi

    # No kind: say what the kinds are, rather than tailing everything.
    if [ "''${#kinds[@]}" -eq 0 ]; then
      if [ "$LOG_FMT" = json ]; then help_output log --json; else help_output log; fi
      return 0
    fi

    for kind in "''${kinds[@]}"; do
      if ! log_kind_valid "$kind"; then
        fail "unknown log kind: $kind"
        printf 'known kinds: %s\n' "$LOG_KINDS" >&2
        return 1
      fi
    done

    if [ "$notify" = 1 ]; then
      if [ "$LOG_FMT" = json ]; then
        fail "--notify shows lines on the desktop; use it without --json"
        return 1
      fi
      # Notifications are about new records, so --notify always watches. Said
      # only to a person: the popup service runs this all day with --notify.
      if [ "$watch" = 0 ] && [ -t 2 ]; then
        note "--notify follows new records, so this watches (as with --watch)" >&2
      fi
      watch=1
      MATRIX_LOG_NOTIFY=1
      export MATRIX_LOG_NOTIFY
      # Say so now rather than tailing silently for an hour and never
      # notifying anything. Not fatal: the tail itself still works.
      if ! log_notify_bin >/dev/null 2>&1; then
        warn "--notify: dms not found, so nothing will be notified"
      fi
    fi

    if [ "$watch" = 1 ]; then
      log_watch "''${kinds[@]}"
    else
      log_page "''${kinds[@]}"
    fi
  }
''
