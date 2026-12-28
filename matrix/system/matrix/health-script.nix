# health-script — `matrix health`: exercise this host and report what is
# broken (./default.nix puts it after log-script.nix, whose kinds it checks).
#
# Each check-<name> fills rows of one table; check-all runs every check but
# the slow check-modules. Returns the script text.
{ ... }:

''
  # --- check-health -----------------------------------------------------------
  #
  # Exercises every matrix service on the machine it is run on, against the
  # binaries and units actually installed rather than against a build. The
  # smoke suites in tests/ check that the code is correct; this checks that
  # this host is working — a repository that has gone read-only, a unit that
  # is dead, a state file that lost its permissions.
  #
  # Everything it creates goes in one scratch directory and is removed with
  # `\rm` at the end. The backslash is load-bearing: `rm` is aliased to the
  # fct wrapper, which moves things to the trash and writes a log line for
  # each one. A health check that fills the trash and the log with its own
  # leftovers every time it runs is worse than no health check.

  HEALTH_PASS=0
  HEALTH_FAIL=0
  HEALTH_WARN=0
  HEALTH_SKIP=0

  # --json: the rows are kept as JSON (one object each, detail in full)
  # instead of drawn, and printed as one object at the end. `matrix
  # monitor` reads this from every machine for its Health tab.
  HEALTH_JSON=0
  HEALTH_ROWS=()
  # Where each NixOS release stands, once check-version has asked: the
  # monitor judges the machines not rebuilt yet by it too.
  HEALTH_RELEASES=null

  # Four outcomes:
  #
  #   pass  it works
  #   warn  it works, but is worth a look — a secret with 20 days left, a lock
  #         two months old, a past boot that ended in a crash. Counted and
  #         shown, but it does not make the exit status non-zero: a check
  #         that fails every day over something that can wait is a check
  #         people stop running.
  #   fail  it does not work
  #   skip  it does not apply here (not installed, not enabled, not yet)
  health_row() {
    local outcome="$1" service="$2" check="$3" detail="''${4:-}"
    local role symbol
    case "$outcome" in
      pass) role=success; symbol="ok";   HEALTH_PASS=$((HEALTH_PASS + 1)) ;;
      fail) role=error;   symbol="fail"; HEALTH_FAIL=$((HEALTH_FAIL + 1)) ;;
      warn) role=warning; symbol="warn"; HEALTH_WARN=$((HEALTH_WARN + 1)) ;;
      *)    role=muted;   symbol="skip"; HEALTH_SKIP=$((HEALTH_SKIP + 1)) ;;
    esac
    if [ "$HEALTH_JSON" = 1 ]; then
      HEALTH_ROWS+=("$(jq -n -c --arg o "$outcome" --arg s "$service" --arg c "$check" --arg d "$detail" \
        '{outcome: (if $o == "pass" or $o == "fail" or $o == "warn" then $o else "skip" end), service: $s, check: $c, detail: $d}')")
      return 0
    fi
    table_row "$(cell "$role" "$symbol")" "$service" "$check" "$(truncate_tail "$detail" 58)"
  }

  # Run a command, pass if it exits 0. Output is captured so a chatty tool
  # cannot break the table it is being reported in.
  health_cmd() {
    local service="$1" check="$2"; shift 2
    local out
    if out="$("$@" 2>&1)"; then
      health_row pass "$service" "$check"
    else
      health_row fail "$service" "$check" "$(printf '%s' "$out" | tail -1)"
    fi
  }

  health_unit() {
    local service="$1" unit="$2" scope="''${3:-system}"
    local -a sc=(systemctl)
    [ "$scope" = user ] && sc=(systemctl --user)
    # LoadState, not `list-unit-files`, whose exit status could not be
    # trusted (141 on mjolnir with a tool's PATH).
    if [ "$("''${sc[@]}" show -p LoadState --value "$unit" 2>/dev/null || true)" != loaded ]; then
      health_row skip "$service" "$unit" "not installed on this host"
    elif "''${sc[@]}" is-active --quiet "$unit" 2>/dev/null; then
      health_row pass "$service" "$unit"
    elif [ "$("''${sc[@]}" is-failed "$unit" 2>/dev/null)" = failed ]; then
      health_row fail "$service" "$unit" \
        "$("''${sc[@]}" show -p Result --value "$unit" 2>/dev/null)"
    else
      health_row skip "$service" "$unit" "inactive"
    fi
  }

  # --- health check-* ---------------------------------------------------------
  #
  # `matrix health check-<name>` runs one group, `check-all` every group but
  # check-modules, and `matrix health` alone shows what there is. They share
  # the table and the counters above, so a single check and the full sweep
  # report identically and both exit non-zero when something failed.

  HEALTH_CHECKS="check-all check-services check-system check-version check-secrets check-path-permissions check-android check-modules"

  # ---------------------------------------------------------------------------
  # check-version — what is pinned here, and what is current upstream.
  #
  # Reads the registry baked from flake.lock and the container set. Network is
  # optional and off by default: a health check that cannot run on a train is
  # not much of a health check, and the offline half (how old the lock is,
  # which images float) is the half that catches real drift anyway. --online
  # asks GitHub and the registries what the newest version actually is.
  # ---------------------------------------------------------------------------
  #
  # First the NixOS release itself. NixOS publishes where each one stands:
  # stable, deprecated (a newer one is out, and this one gets its last fixes),
  # unmaintained, beta or rolling. A deprecated release fails, and one with a
  # newer stable release is a warning. The answer is kept for six hours, and a
  # machine that is offline goes by the last one it got.
  NIXOS_STATUS_URL="https://prometheus.nixos.org/api/v1/query?query=channel_revision"

  # {"26.05":"deprecated","26.11":"stable","unstable":"rolling"}, or nothing.
  health_nixos_releases() {
    local file="''${XDG_CACHE_HOME:-$HOME/.cache}/matrix/nixos-releases.json" age=999999 new
    if [ -s "$file" ]; then
      age=$(( $(date +%s) - $(stat -c %Y "$file" 2>/dev/null || echo 0) ))
    fi
    if [ "$age" -ge 21600 ]; then
      new="$(curl -fsS --max-time 10 "$NIXOS_STATUS_URL" 2>/dev/null | jq -c '
        [.data.result[].metric | select(.variant == "primary") | { key: (.channel | ltrimstr("nixos-")), value: .status }]
        | if length == 0 then empty else from_entries end' 2>/dev/null || true)"
      if [ -n "$new" ]; then
        { mkdir -p "''${file%/*}" && printf '%s\n' "$new" > "$file"; } 2>/dev/null || true
        printf '%s' "$new"
        return 0
      fi
    fi
    cat "$file" 2>/dev/null || true
  }

  health_nixos_release() {
    local mine releases status newest
    mine="$(cut -d. -f1,2 "''${MATRIX_NIXOS_VERSION_OVERRIDE:-/run/current-system/nixos-version}" 2>/dev/null || true)"
    [ -n "$mine" ] || return 0
    releases="$(health_nixos_releases)"
    if ! jq -e 'type == "object"' <<< "$releases" >/dev/null 2>&1; then
      health_row skip system "NixOS release" "$mine: NixOS did not say where its releases stand"
      return 0
    fi
    HEALTH_RELEASES="$releases"
    status="$(jq -r --arg v "$mine" '.[$v] // ""' <<< "$releases")"
    newest="$(jq -r '[to_entries[] | select(.value == "stable") | .key] | max // ""' <<< "$releases")"
    case "$status" in
      deprecated | unmaintained)
        health_row fail system "NixOS release" "$mine is $status''${newest:+, $newest is out}" ;;
      *)
        if [[ "$newest" > "$mine" ]]; then
          health_row warn system "NixOS release" "$newest is out, this is $mine"
        else
          health_row pass system "NixOS release" "$mine, nothing newer is out"
        fi ;;
    esac
  }

  # Only the flake's own inputs are listed (default.nix reads them from the
  # root of flake.lock). The inputs of inputs — flake-compat, a second nixpkgs
  # — are pinned by whoever wrote those flakes, move when `nix flake update`
  # moves their parent, and cannot be updated from here on their own; a row
  # for each was a failure nobody could act on.
  health_version() {
    local online="''${1:-}"
    local name kind source ref rev modified age now

    now="$(date +%s)"
    health_nixos_release

    # One jq call for the whole list. 0x1f between fields, not a tab: a tab is
    # whitespace to `read`, so an empty ref would collapse and shift the rest.
    while IFS="$LOG_US" read -r name kind source ref rev modified type; do
      [ -n "$name" ] || continue

      if [ "$kind" = container-image ]; then
        # A floating tag is not a version. It silently becomes a different
        # image on any unrelated `docker pull`, which is the opposite of what
        # pinning an image is for.
        case "$ref" in
          latest | release | main | master | stable | edge)
            health_row fail image "$name" "floats on :$ref — not pinned"
            ;;
          *)
            health_row pass image "$name" "$ref"
            ;;
        esac
        continue
      fi

      # Flake input: report how stale the lock is. Days, because a lock a week
      # old is normal and one six months old is a decision nobody made.
      age=$(( (now - modified) / 86400 ))
      if [ "$online" = online ]; then
        health_version_online "$name" "$source" "$ref" "$rev" "$age" "$type"
      elif [ "$age" -gt 30 ] && [ "$type" = github ] && health_version_current "$source" "$ref" "$rev"; then
        # An old commit, and nothing newer upstream: an input that follows
        # releases (disko's "latest") moves only when one comes out. Its age
        # alone failed it every day, with nothing to update to.
        health_row pass flake "$name" "$source $rev: nothing newer upstream (its newest commit is $age days old)"
      elif [ "$age" -gt 90 ]; then
        health_row fail flake "$name" "$source locked $age days ago ($rev)"
      elif [ "$age" -gt 30 ]; then
        health_row warn flake "$name" "$source locked $age days ago ($rev)"
      else
        health_row pass flake "$name" "$source $rev, $age days old"
      fi
    done < <(jq -r '.[] | [.name, .kind, .source, .ref, .rev, .lastModified, (.type // "")]
      | map(tostring) | join("\u001f")' "$VERSIONS_JSON" 2>/dev/null || true)
  }

  # Whether $rev is still the newest commit of $source's $ref on GitHub. Asked
  # only of an input whose commit looks stale, at most once a day (the answer
  # waits in the cache folder), in 5 seconds: no answer (offline, rate
  # limited) is a no, and the age decides as before.
  health_version_current() {
    local source="$1" ref="''${2:-HEAD}" rev="$3" file now kept="" when=0 latest=""
    file="''${XDG_CACHE_HOME:-$HOME/.cache}/matrix/flake-current/$(printf '%s@%s' "$source" "$ref" | tr '/' '_')"
    now="$(date +%s)"
    if [ -r "$file" ] && read -r kept when latest < "$file" && [[ "$when" =~ ^[0-9]+$ ]] \
      && [ "$kept" = "$rev" ] && [ $((now - when)) -lt 86400 ]; then
      [ "$latest" = "$rev" ]
      return
    fi
    latest="$(curl -fsSL --max-time 5 "https://api.github.com/repos/$source/commits/$ref" 2>/dev/null \
      | jq -r '.sha // empty' 2>/dev/null | cut -c1-10)" || latest=""
    [ -n "$latest" ] || return 1
    mkdir -p "''${file%/*}" 2>/dev/null && printf '%s %s %s\n' "$rev" "$now" "$latest" > "$file" 2>/dev/null
    [ "$latest" = "$rev" ]
  }

  # The online half, split out so the offline path never pays for it. One
  # unauthenticated GitHub call per input; a failure is a skip, not a fail,
  # because "I could not reach GitHub" is not a fact about this host.
  health_version_online() {
    local name="$1" source="$2" ref="$3" rev="$4" age="$5" type="''${6:-github}"
    local branch url latest

    # Only GitHub is asked: nixos-mailserver (GitLab) and quickshell (a git
    # server of its own) read "could not reach github" before.
    case "$type:$source" in
      github:*/*) : ;;
      *) health_row skip flake "$name" "not on GitHub ($type), cannot compare"; return 0 ;;
    esac

    branch="''${ref:-HEAD}"
    url="https://api.github.com/repos/$source/commits/$branch"

    if ! latest="$(curl -fsSL --max-time 10 "$url" 2>/dev/null | jq -r '.sha // empty' 2>/dev/null)"; then
      health_row skip flake "$name" "could not reach github"
      return 0
    fi
    [ -n "$latest" ] || { health_row skip flake "$name" "no sha for $source@$branch"; return 0; }

    latest="$(printf '%s' "$latest" | cut -c1-10)"
    if [ "$latest" = "$rev" ]; then
      health_row pass flake "$name" "current ($rev)"
    else
      health_row fail flake "$name" "$rev -> $latest, $age days behind"
    fi
  }

  # ---------------------------------------------------------------------------
  # The tailscale keys, the first rows of check-secrets.
  #
  # Tailscale is the one this repo actually has: a node's key expires (180 days
  # by default) and the machine drops off the tailnet when it does, which takes
  # every pair, every backup target and every `matrix` fan-out with it. The
  # daemon knows the date, so ask it rather than recording a duplicate.
  #
  # The auth keys in the vault carry no expiry we can read — a
  # tskey-auth- string says nothing about when it dies. That is reported as
  # unknown rather than passed over, because an unreadable expiry is exactly
  # the kind of thing that is fine until the day it is not.
  # ---------------------------------------------------------------------------
  health_secrets_tailscale() {
    local expiry now left

    if ! command -v tailscale >/dev/null 2>&1; then
      health_row skip secret "tailscale key expiry" "tailscale not installed"
      return 0
    fi

    local status
    status="$(tailscale status --json 2>/dev/null || true)"
    if [ -z "$status" ]; then
      health_row skip secret "tailscale key expiry" "daemon not answering"
      return 0
    fi

    expiry="$(printf '%s' "$status" | jq -r '.Self.KeyExpiry // empty' 2>/dev/null || true)"
    if [ -z "$expiry" ]; then
      # null KeyExpiry means expiry is switched off for this node in the admin
      # console, not that the daemon is unreachable. Worth saying plainly: the
      # node will not drop off the tailnet, and equally the key never rotates.
      health_row pass secret "tailscale key expiry" "expiry disabled for this node"
    else
      now="$(date +%s)"
      left=$(( ( $(date -d "$expiry" +%s 2>/dev/null || echo "$now") - now ) / 86400 ))
      if [ "$left" -lt 0 ]; then
        health_row fail secret "tailscale key expiry" "EXPIRED $(( -left )) days ago"
      elif [ "$left" -lt 14 ]; then
        health_row fail secret "tailscale key expiry" "$left days left — renew before it drops off"
      elif [ "$left" -lt 30 ]; then
        health_row warn secret "tailscale key expiry" "$left days left"
      else
        health_row pass secret "tailscale key expiry" "$left days left"
      fi
    fi

    # Auth keys: present, but with nothing in them to check against.
    health_row skip secret "tailscale auth key" "no expiry recorded in the vault"
  }

  # ---------------------------------------------------------------------------
  # check-secrets — how long is left on everything that expires.
  #
  # The counterpart to the tailscale rows above, and the general case of them.
  # That one asks a running daemon; this one reads dates the repository wrote
  # down, because most secrets have no daemon to ask. A GitLab token, an API
  # key, a certificate: each dies on a date that is knowable the day it is
  # created and invisible every day after, until something stops working.
  #
  # So the date is recorded next to the secret — every key and password item
  # of the vault has an expiry field — and default.nix bakes the names and
  # dates (never the secrets) into SECRET_EXPIRY_JSON at build time. The ones
  # that never expire are one row, so the rest stand out.
  #
  # `expire` takes one of three things, and the third is the point:
  #
  #   a date     counted down, and failed once it is close or past
  #   "never"    genuinely has no expiry — a password, a shared HMAC secret
  #   "unknown"  nobody has established whether it expires
  #
  # Without "unknown" there is no difference between a secret that is fine and
  # a secret nobody has looked at, and the check can only report on what it
  # happens to have been told. With it, every credential in the vault is
  # accounted for and the gaps are visible rather than silent.
  #
  # Thresholds match the tailscale check — under 14 days fails, under 30 is a
  # warning — so the two read the same way in one table.
  # ---------------------------------------------------------------------------
  health_secrets() {
    local name expires generate renew now left ts rows never=0

    health_secrets_tailscale

    if [ ! -r "$SECRET_EXPIRY_JSON" ]; then
      health_row skip secret "expiry registry" "not built into this matrix"
      return 0
    fi

    rows="$(jq -r '.[] | [.name, .expire, (.generate // "")] | @tsv' "$SECRET_EXPIRY_JSON" 2>/dev/null || true)"
    if [ -z "$rows" ]; then
      health_row skip secret "expiry" "no vault item records an expiry (no copy of the vault at build time?)"
      return 0
    fi

    now="$(date +%s)"
    while IFS="$(printf '\t')" read -r name expires generate; do
      [ -n "$name" ] || continue
      # matrix vault create-key makes a new value the way the item's generate
      # field says (a kind of key it makes, or the command that makes it).
      renew=" — matrix vault create-key $name''${generate:+ ($generate)}"

      if [ "$expires" = never ]; then
        never=$((never + 1))
        continue
      fi

      # Recorded as not-yet-established. A warning rather than a pass: the
      # secret may be fine, but nobody has checked, and that is the state this
      # value exists to make visible instead of leaving it as silence.
      if [ "$expires" = unknown ]; then
        health_row warn secret "$name" "expiry unknown — find out and write it in the vault item's expiry"
        continue
      fi

      # A date nobody can parse is worse than no date: it looks recorded and
      # checks nothing. Fail rather than skip, so it gets fixed.
      if ! ts="$(date -d "$expires" +%s 2>/dev/null)"; then
        health_row fail secret "$name" "unreadable expires value: $expires"
        continue
      fi

      left=$(( (ts - now) / 86400 ))
      if [ "$left" -lt 0 ]; then
        health_row fail secret "$name" "EXPIRED $(( -left )) days ago, on $expires$renew"
      elif [ "$left" -lt 14 ]; then
        health_row fail secret "$name" "$left days left — rotate before $expires$renew"
      elif [ "$left" -lt 30 ]; then
        health_row warn secret "$name" "$left days left, until $expires$renew"
      else
        health_row pass secret "$name" "$left days left, until $expires"
      fi
    done <<< "$rows"
    [ "$never" = 0 ] || health_row pass secret "never expire" "$never items of the vault (passwords, SSH keys, …)"
  }

  # ---------------------------------------------------------------------------
  # check-path-permissions — does what is on disk match what was declared?
  #
  # Two sources, and the second is the one that bites. tmpfiles rules say who
  # should own a path; container bind mounts say who has to be able to write
  # it. A container running as a uid that cannot write its own data directory
  # fails at runtime, weeks after the rebuild that caused it, with an error
  # that names the container rather than the permission.
  # ---------------------------------------------------------------------------
  # Is the declared owner/group the same as what is on disk? A tmpfiles rule
  # can leave an existing path alone, with "-" or a leading ":" (set it when
  # the path is made, never after), and can give a numeric id where stat
  # reports a name.
  health_same_owner() {
    local want="$1" have="$2" path="$3" kind="$4" resolved

    case "$want" in "" | - | :*) return 0 ;; esac
    [ "$want" = "$have" ] && return 0

    # Numeric: resolve the id on disk and compare ids instead of names.
    case "$want" in
      *[!0-9]*) return 1 ;;
    esac
    if [ "$kind" = user ]; then
      resolved="$(stat -c %u "$path" 2>/dev/null || echo -1)"
    else
      resolved="$(stat -c %g "$path" 2>/dev/null || echo -1)"
    fi
    [ "$want" = "$resolved" ]
  }

  # Is the declared mode the same as what is on disk? 0755 and 755 are. "-"
  # and a leading ":" leave an existing path's mode alone, and "~" only masks
  # it, so there is nothing to compare. None of them may reach $(( )): a mode
  # that is not a number there ends the whole check.
  health_same_mode() {
    local want="$1" have="$2"
    case "$want" in "" | - | :* | "~"*) return 0 ;; esac
    case "$want$have" in *[!0-7]*) return 1 ;; esac
    [ "$((8#$want))" = "$((8#$have))" ]
  }

  health_path_permissions() {
    local count i path want_owner want_group want_mode acl
    local have_owner have_group have_mode

    count="$(jq '.declared | length' "$HEALTH_PATHS_JSON" 2>/dev/null || echo 0)"
    for i in $(seq 0 $((count - 1))); do
      path="$(jq -r ".declared[$i].path" "$HEALTH_PATHS_JSON")"
      want_owner="$(jq -r ".declared[$i].owner" "$HEALTH_PATHS_JSON")"
      want_group="$(jq -r ".declared[$i].group" "$HEALTH_PATHS_JSON")"
      want_mode="$(jq -r ".declared[$i].mode" "$HEALTH_PATHS_JSON")"
      acl="$(jq -r ".declared[$i].acl" "$HEALTH_PATHS_JSON")"

      if [ ! -e "$path" ]; then
        # Not an error on its own: tmpfiles creates these, and a path for a
        # service that has not started yet is simply not there.
        health_row skip path "$path" "does not exist yet"
        continue
      fi

      # An active mount: the ownership you can see belongs to the mounted
      # filesystem, not to the directory the rule was written for. sshfs in
      # particular reports the remote's mapping, so comparing it against the
      # local rule reports a difference that is not one and cannot be fixed.
      if mountpoint -q "$path" 2>/dev/null; then
        health_row skip path "$path" "mounted — rule applies to the directory underneath"
        continue
      fi

      if [ -n "$acl" ]; then
        # Captured, then matched: `getfacl | grep -q` under pipefail fails
        # whenever grep stops reading before getfacl is done writing.
        local facl=""
        command -v getfacl >/dev/null 2>&1 && facl="$(getfacl -p "$path" 2>/dev/null || true)"
        if grep -q "^user:" <<< "$facl"; then
          health_row pass path "$path" "acl present"
        else
          health_row fail path "$path" "declared an acl, none found on disk"
        fi
        continue
      fi

      # A dash means tmpfiles was told to leave that field alone, so there is
      # nothing to compare against.
      have_owner="$(stat -c %U "$path" 2>/dev/null || echo '?')"
      have_group="$(stat -c %G "$path" 2>/dev/null || echo '?')"
      have_mode="$(stat -c %a "$path" 2>/dev/null || echo '?')"

      # Compare like with like. A rule may write the mode as 0755 and stat
      # reports 755; a rule may name a uid numerically where stat resolves it
      # to a name. Neither is a difference, and reporting them as one buries
      # the paths that genuinely drifted under a screenful of noise.
      if ! health_same_owner "$want_owner" "$have_owner" "$path" user; then
        health_row fail path "$path" "belongs to $have_owner, the config says $want_owner"
      elif ! health_same_owner "$want_group" "$have_group" "$path" group; then
        health_row fail path "$path" "belongs to group $have_group, the config says $want_group"
      elif ! health_same_mode "$want_mode" "$have_mode"; then
        health_row warn path "$path" "permissions $have_mode, the config says $want_mode"
      else
        health_row pass path "$path" "$have_owner:$have_group $have_mode"
      fi
    done

    health_path_mounts
  }

  # The first named user or group an ACL lets write a path ("user 33"), or
  # nothing. A named entry is only what the mask leaves of it: getfacl says
  # so after "#effective:".
  health_acl_writer() {
    command -v getfacl >/dev/null 2>&1 || return 0
    getfacl -p -- "$1" 2>/dev/null | awk '
      /^(user|group):[^:]+:/ {
        n = split($0, a, /[[:space:]]+#effective:/)
        split(a[1], f, ":")
        perm = (n > 1) ? a[2] : f[3]
        if (perm ~ /w/) { print f[1] " " f[2]; exit }
      }' || true
  }

  # Container bind mounts: can the uid the container runs as actually reach
  # the host path it was given?
  health_path_mounts() {
    local count i container hostPath ro user owner mode

    count="$(jq '.mounts | length' "$HEALTH_PATHS_JSON" 2>/dev/null || echo 0)"
    for i in $(seq 0 $((count - 1))); do
      container="$(jq -r ".mounts[$i].container" "$HEALTH_PATHS_JSON")"
      hostPath="$(jq -r ".mounts[$i].hostPath" "$HEALTH_PATHS_JSON")"
      ro="$(jq -r ".mounts[$i].readOnly" "$HEALTH_PATHS_JSON")"
      user="$(jq -r ".mounts[$i].user" "$HEALTH_PATHS_JSON")"

      # A read-only mount of a store path is the config being handed in, not
      # data being written. Nothing to check.
      case "$hostPath" in /nix/store/*) continue ;; esac

      if [ ! -e "$hostPath" ]; then
        health_row skip mount "$container" "$hostPath does not exist yet"
        continue
      fi

      owner="$(stat -c %U "$hostPath" 2>/dev/null || echo '?')"
      mode="$(stat -c %a "$hostPath" 2>/dev/null || echo '?')"

      if [ "$ro" = true ]; then
        health_row pass mount "$container" "$hostPath ro"
        continue
      fi

      # World-writable, or owned by the uid the container declares: either way
      # the container can write. So can a uid this host has no user for (stat
      # says UNKNOWN): one only the container has, which made the folder its
      # own (Postgres's 70, mautrix's 1337) and writes as. So can a user an
      # ACL lets write (Nextcloud's www-data, uid 33, on the folders it
      # shows). Anything else is worth a look, because the failure mode is
      # silent until the container tries.
      case "$mode" in
        *7 | *6 | *3 | *2)
          health_row pass mount "$container" "$hostPath $owner $mode"
          ;;
        *)
          local writer
          writer="$(health_acl_writer "$hostPath")"
          if [ "$owner" = UNKNOWN ]; then
            health_row pass mount "$container" "$hostPath uid $(stat -c %u "$hostPath" 2>/dev/null) $mode, the container's own user"
          elif [ -n "$writer" ]; then
            health_row pass mount "$container" "$hostPath $owner $mode, $writer may write (ACL)"
          elif [ -n "$user" ] && [ "$user" != "null" ]; then
            health_row skip mount "$container" "$hostPath $owner $mode, container user $user"
          else
            health_row fail mount "$container" "$hostPath $owner $mode — container may not be able to write"
          fi
          ;;
      esac
    done
  }

  # ---------------------------------------------------------------------------
  # check-modules — the smoke suites in tests/, run against freshly built
  # packages. Slow and nix-dependent on purpose: this is the one check that
  # asks whether the CODE is right, where everything else asks whether this
  # host is working. Not part of the default sweep for that reason.
  # ---------------------------------------------------------------------------
  health_modules() {
    local count i name script out rc summary

    if ! command -v nix >/dev/null 2>&1; then
      health_row skip modules "smoke suites" "nix not on PATH"
      return 0
    fi

    count="$(jq 'length' "$MODULE_TESTS_JSON" 2>/dev/null || echo 0)"
    for i in $(seq 0 $((count - 1))); do
      name="$(jq -r ".[$i].name" "$MODULE_TESTS_JSON")"
      script="$(jq -r ".[$i].script" "$MODULE_TESTS_JSON")"

      if [ ! -r "$script" ]; then
        health_row skip modules "$name" "suite not readable at $script"
        continue
      fi

      out="$(bash "$script" 2>&1)" && rc=0 || rc=$?
      summary="$(printf '%s' "$out" | grep -E '^== summary:' | tail -1)"
      summary="''${summary:-no summary line}"
      if [ "$rc" -eq 0 ]; then
        health_row pass modules "$name" "$summary"
      else
        health_row fail modules "$name" "$summary"
      fi
    done
  }

  # `matrix health check-<name>... [--online]`
  #
  # Nothing to run says what there is to run: `matrix health` is the screen,
  # `check-all` the sweep. check-modules is left out of the sweep on purpose —
  # it builds packages and takes minutes, so it is something you ask for by
  # name. Several checks can be named at once; each runs once, in the order
  # the sweep would run them.
  cmd_health() {
    local online="" arg check
    local -a asked=() order=(check-services check-system check-version check-secrets check-path-permissions check-android check-modules)
    for arg in "$@"; do
      case "$arg" in
        --online) online=online ;;
        --json) HEALTH_JSON=1 ;;
        check-all) asked+=(check-services check-system check-version check-secrets check-path-permissions check-android) ;;
        check-services | check-system | check-version | check-secrets | check-path-permissions | check-android | check-modules)
          asked+=("$arg") ;;
        "") : ;;
        *) fail "unknown health check: $arg"
           printf 'checks: %s\n' "$HEALTH_CHECKS" >&2
           return 1 ;;
      esac
    done

    if [ "''${#asked[@]}" -eq 0 ]; then
      help_output health
      return 0
    fi

    local scratch
    scratch="$(mktemp -d -t matrix-health-XXXXXX)"

    # Removed however this exits, including Ctrl+C: a scratch directory left
    # behind by an interrupted run is exactly the litter this is meant not to
    # create.
    # shellcheck disable=SC2064
    trap "\rm -rf -- '$scratch'" EXIT INT TERM

    if [ "$HEALTH_JSON" = 0 ]; then
      table_begin "matrix health: $CURRENT_HOST"
      table_columns "" service check detail
      table_empty "nothing to check"
    fi

    for check in "''${order[@]}"; do
      case " ''${asked[*]} " in *" $check "*) ;; *) continue ;; esac
      case "$check" in
        check-services)
          health_matrix "$scratch"
          health_logger "$scratch"
          health_security-manager "$scratch"
          health_storage_watch
          health_vpn
          health_tor
          health_dpi_proxy
          health_sync-backup-manager "$scratch"
          health_fct "$scratch"
          health_syncthing "$scratch"
          ;;
        check-system) health_system ;;
        check-version) health_version "$online" ;;
        check-secrets) health_secrets ;;
        check-path-permissions) health_path_permissions ;;
        check-android) health_android "$scratch" ;;
        check-modules) health_modules ;;
      esac
    done

    if [ "$HEALTH_JSON" = 1 ]; then
      # The same exit status as the table: non-zero when something failed.
      # An empty list prints one empty line, which jq -s reads as [].
      printf '%s\n' "''${HEALTH_ROWS[@]}" \
        | jq -s -c --arg host "$CURRENT_HOST" --arg checks "''${asked[*]}" \
            --argjson pass "$HEALTH_PASS" --argjson fail "$HEALTH_FAIL" \
            --argjson warn "$HEALTH_WARN" --argjson skip "$HEALTH_SKIP" \
            --argjson releases "$HEALTH_RELEASES" \
            '{host: $host, checks: ($checks | split(" ")), rows: .,
              summary: {pass: $pass, fail: $fail, warn: $warn, skip: $skip}}
             + (if $releases == null then {} else { releases: $releases } end)'
      [ "$HEALTH_FAIL" -gt 0 ] && return 1
      return 0
    fi

    table_end

    local summary="$HEALTH_PASS passed, $HEALTH_FAIL failed, $HEALTH_WARN warned, $HEALTH_SKIP skipped"
    if [ "$HEALTH_FAIL" -gt 0 ]; then
      printf '%s\n' "$(cell error "$summary")"
      return 1
    fi
    if [ "$HEALTH_WARN" -gt 0 ]; then
      printf '%s\n' "$(cell warning "$summary")"
      return 0
    fi
    printf '%s\n' "$(cell success "$summary")"
    return 0
  }

  health_matrix() {
    health_cmd matrix "--help renders" matrix --help
    if jq -e 'type == "array" and length > 0' "$HOSTS_JSON" >/dev/null 2>&1; then
      health_row pass matrix "host list parses"
    else
      health_row fail matrix "host list parses" "$HOSTS_JSON"
    fi
    # The journal is where every log kind is read from, so a matrix that
    # cannot read it has nothing to show whatever else is working.
    if journalctl -n 1 --no-pager >/dev/null 2>&1; then
      health_row pass matrix "journal readable"
    else
      health_row fail matrix "journal readable" "journalctl returned non-zero"
    fi
    # Every declared kind must produce a selector; an unknown one is a typo
    # that would only show up as an empty screen.
    local kind bad=""
    for kind in $LOG_KINDS; do
      log_kind_valid "$kind" || bad="$bad $kind"
    done
    if [ -z "$bad" ]; then
      health_row pass matrix "every log kind resolves"
    else
      health_row fail matrix "every log kind resolves" "no selector for:$bad"
    fi
  }

  # matrix-logger copies journal identifiers into files. The files are what is
  # checked, at the paths this host's targets really write — baked into
  # LOGGER_TARGETS_JSON by default.nix, from the same options the logger is
  # built from. (This used to look in /var/log/matrix, where nothing in this
  # repo has written for a long time, and reported the logger as skipped on
  # every host.)
  #
  # One row per target, then whether ANY of them was written in the last day:
  # a single quiet target is normal — `boot` only grows when the machine boots
  # — but all of them quiet means the logger is not doing its job.
  health_logger() {
    if [ "$(jq -r '.enabled // false' "$LOGGER_TARGETS_JSON" 2>/dev/null || true)" != true ]; then
      health_row skip logger "matrix-logger" "not enabled on this host"
      return 0
    fi
    health_unit logger matrix-logger.service

    local name path mtime newest=0 newest_name="" count=0
    while IFS=$'\t' read -r name path; do
      [ -n "$name" ] || continue
      count=$((count + 1))
      if [ ! -e "$path" ]; then
        health_row fail logger "target $name" "missing: $path"
      elif [ ! -r "$path" ]; then
        health_row fail logger "target $name" "not readable by $(id -un): $path"
      else
        mtime="$(stat -c %Y "$path" 2>/dev/null || echo 0)"
        health_row pass logger "target $name" "written $(relative_time "@$mtime")"
        if [ "$mtime" -gt "$newest" ]; then
          newest="$mtime"
          newest_name="$name"
        fi
      fi
    done < <(jq -r '.targets[]? | [.name, .path] | @tsv' "$LOGGER_TARGETS_JSON" 2>/dev/null || true)

    if [ "$count" -eq 0 ]; then
      health_row skip logger "log files are being written" "no targets declared"
    elif [ "$newest" -ge $(( $(date +%s) - 86400 )) ]; then
      health_row pass logger "log files are being written" "newest: $newest_name, $(relative_time "@$newest")"
    else
      health_row fail logger "log files are being written" "none of the $count targets was written in 24h"
    fi
  }

  # The device list, by whichever name this build of security-manager answers
  # to: `network list` now, `list network-device` before.
  health_security_list() {
    "$SECURITY_CLI" network list >/dev/null 2>&1 || "$SECURITY_CLI" list network-device
  }

  # security-manager is not on PATH — it is reached as `matrix security` — so
  # it is run from the path matrix itself dispatches to.
  health_security-manager() {
    [ -n "$SECURITY_CLI" ] || { health_row skip security-manager "enabled on this host" ""; return 0; }
    health_cmd security-manager "device list renders" health_security_list

    local dir="''${SMITH_STATE_DIR_OVERRIDE:-$HOME/.local/share/matrix/security-manager}" f
    if [ -d "$dir" ]; then
      # Writable as this user is the whole point of the state directory
      # living here rather than under /var/lib.
      if touch "$dir/.health-probe" 2>/dev/null; then
        \rm -f -- "$dir/.health-probe"
        health_row pass security-manager "state directory is writable" "$dir"
      else
        health_row fail security-manager "state directory is writable" "$dir"
      fi
      local bad=""
      for f in "$dir"/*.json; do
        [ -e "$f" ] || continue
        jq -e . "$f" >/dev/null 2>&1 || bad="$bad $(basename "$f")"
      done
      if [ -z "$bad" ]; then
        health_row pass security-manager "state files parse"
      else
        health_row fail security-manager "state files parse" "invalid:$bad"
      fi
    else
      health_row fail security-manager "state directory exists" "$dir"
    fi
    # The watchers' units end in -watch. This asked for
    # matrix-security-manager-network-device.service, which no host has, so the
    # check skipped as "not installed" while all three watchers were running.
    local watcher
    for watcher in build boot network-device password access; do
      health_unit security-manager "matrix-security-manager-$watcher-watch.service"
    done
  }

  # The watcher itself; what it sees is in check-system (health_system_disks).
  health_storage_watch() {
    [ -n "$STORAGE_CLI" ] || { health_row skip storage-watch "enabled on this host" ""; return 0; }
    health_unit storage-watch matrix-storage-watch.service
    health_cmd storage-watch "status renders" "$STORAGE_CLI" status
  }

  # A VPN that is "up" proves nothing on its own — the failure worth catching
  # is the kill switch being absent, because that is the state where the apps
  # that are supposed to be tunnelled work perfectly and are not tunnelled.
  # The DPI proxy (dpi-proxy): running, and getting through to Discord. A
  # running proxy proves nothing on its own — the provider changing its
  # filter is the failure worth catching, and it looks like a healthy unit.
  # Discord's gateway endpoint answers 200 to anyone, so it is the probe.
  health_dpi_proxy() {
    [ -n "$DPI_PROXY" ] || { health_row skip dpi-proxy "enabled on this host" ""; return 0; }
    health_unit dpi-proxy matrix-dpi-proxy.service

    local code=""
    code="$(curl -s -o /dev/null -m 10 -w '%{http_code}' --socks5-hostname "$DPI_PROXY" \
      https://discord.com/api/v9/gateway 2>/dev/null || true)"
    if [ "$code" = 200 ]; then
      health_row pass dpi-proxy "discord.com through the proxy" "$DPI_PROXY"
    else
      health_row fail dpi-proxy "discord.com through the proxy" \
        "no answer (HTTP ''${code:-none}) — the filter may have changed: try another method"
    fi
  }

  # The VPN (matrix/system/openvpn): its command answers, and a connection
  # that is up has its address.
  health_vpn() {
    [ -n "$VPN_CLI" ] || { health_row skip vpn "set up on this host" ""; return 0; }
    local report state
    report="$("$VPN_CLI" status --json 2>/dev/null || true)"
    if ! jq -e 'type == "object"' <<< "$report" >/dev/null 2>&1; then
      health_row fail vpn "status renders" "$VPN_CLI status --json produced nothing"
      return 0
    fi
    state="$(jq -r .state <<< "$report")"
    case "$state" in
      on) health_row pass vpn "connection" "$(jq -r '"\(.name), \(.interface) \(.address)"' <<< "$report")" ;;
      connecting) health_row warn vpn "connection" "$(jq -r .name <<< "$report") is still connecting (matrix security shield vpn log)" ;;
      *) health_row pass vpn "connection" "none up" ;;
    esac
  }

  # Tor (matrix/system/tor): switched on means its rules are in and Tor runs;
  # anything between those holds every connection back.
  health_tor() {
    [ -n "$TOR_CLI" ] || { health_row skip tor "set up on this host" ""; return 0; }
    local report state
    report="$("$TOR_CLI" status --json 2>/dev/null || true)"
    if ! jq -e 'type == "object"' <<< "$report" >/dev/null 2>&1; then
      health_row fail tor "status renders" "$TOR_CLI status --json produced nothing"
      return 0
    fi
    state="$(jq -r .state <<< "$report")"
    case "$state" in
      off) health_row pass tor "switch" "off" ;;
      on) health_row pass tor "switch" "on: $(jq -r .chain <<< "$report")" ;;
      starting) health_row warn tor "switch" "on, Tor still starting ($(jq -r '.bootstrap // 0' <<< "$report")%)" ;;
      broken) health_row fail tor "switch" "on, but Tor is $(jq -r .tor <<< "$report"): nothing gets out" ;;
      *) health_row fail tor "switch" "switched on, but its rules are not in (matrix-tor-route.service is $(jq -r .routes <<< "$report"))" ;;
    esac
  }

  # The pairs and backups this host declares, by whichever name this build of
  # sync-backup-manager answers to: `config` now, `pairs` and `backups` before.
  health_sync_tables() {
    "$SYNC_CLI" config >/dev/null 2>&1 || { "$SYNC_CLI" pairs && "$SYNC_CLI" backups; }
  }

  # A drive mounted only while used (services.drive-automount) that is idle
  # now: its folder holds only an autofs placeholder. Looking inside would
  # mount it, and wait (for minutes, when its disk is not plugged in or is
  # being checked after it was), so the health check leaves it alone. Prints
  # "idle" or "unplugged"; nothing for any other drive, or one that is
  # mounted now. findmnt reads mountinfo and fstab, which mounts nothing.
  health_idle_drive() {
    local mnt="$1" src dev
    [ -n "$mnt" ] || return 0
    findmnt --nocanonicalize -rn -t autofs --mountpoint "$mnt" >/dev/null 2>&1 || return 0
    ! findmnt --nocanonicalize -rn -t noautofs --mountpoint "$mnt" >/dev/null 2>&1 || return 0
    src="$(findmnt --nocanonicalize --fstab -rn -o SOURCE --mountpoint "$mnt" 2>/dev/null | head -n 1 || true)"
    case "$src" in
      UUID=*) dev="/dev/disk/by-uuid/''${src#UUID=}" ;;
      LABEL=*) dev="/dev/disk/by-label/''${src#LABEL=}" ;;
      PARTUUID=*) dev="/dev/disk/by-partuuid/''${src#PARTUUID=}" ;;
      PARTLABEL=*) dev="/dev/disk/by-partlabel/''${src#PARTLABEL=}" ;;
      *) dev="$src" ;;
    esac
    case "$dev" in
      /dev/*) [ -b "$dev" ] || { printf 'unplugged'; return 0; } ;;
    esac
    printf 'idle'
  }

  # Like security-manager, reached as `matrix sync` and run from that path.
  health_sync-backup-manager() {
    [ -n "$SYNC_CLI" ] || { health_row skip sync-backup-manager "enabled on this host" ""; return 0; }
    health_cmd sync-backup-manager "pairs and backups render" health_sync_tables

    # Every declared repository, checked the same way the runner decides
    # whether to initialise — a directory with a config file in it. A repo
    # that vanished because its disk did not mount is the failure this is for.
    # Where sync-backup-manager keeps its declarations, asked of sync-backup-manager rather than
    # hardcoded here. matrix used to be told the path to a file another module
    # wrote, which is one more thing to keep in step for no benefit; every tool
    # publishes its paths in `--help --json` precisely so this is unnecessary.
    local backups repo i n name mnt
    # `|| true` on every probe in this command, not just this one: under
    # `set -e -o pipefail` a tool that exits non-zero — which is exactly the
    # condition being checked for — would kill the health check instead of
    # being reported by it.
    backups="$("$SYNC_CLI" --help --json 2>/dev/null \
      | jq -r '.paths[]? | select(.name == "backups") | .path' 2>/dev/null || true)"
    if [ -n "$backups" ] && [ -f "$backups" ]; then
      n="$(jq '.backups | length' "$backups" 2>/dev/null || echo 0)"
      [ -n "$n" ] || n=0
      for i in $(seq 0 $((n - 1))); do
        name="$(jq -r ".backups[$i].name" "$backups")"
        repo="$(jq -r ".backups[$i].repository" "$backups")"
        mnt="$(jq -r ".backups[$i].requireMount // empty" "$backups")"
        case "$repo" in
          *://*) health_row skip sync-backup-manager "repo $name" "remote, not checked from here" ;;
          *)
            case "$(health_idle_drive "$mnt")" in
              unplugged) health_row fail sync-backup-manager "repo $name" "the disk for $mnt is not plugged in" ;;
              idle) health_row skip sync-backup-manager "repo $name" "on $mnt, which is mounted only while used and idle now; the backup checks it when it runs" ;;
              *)
                if [ -f "$repo/config" ]; then
                  health_row pass sync-backup-manager "repo $name" "$repo"
                else
                  health_row fail sync-backup-manager "repo $name" "no repository at $repo"
                fi
                ;;
            esac
            ;;
        esac
      done
    fi

    # Units whose last run did not succeed. `sync-backup-manager pairs` renders fine
    # whether or not the syncs behind it are working, so the table alone
    # proves nothing.
    #
    # ExecMainStatus rather than --state=failed: a oneshot with
    # Restart=on-failure spends its time in `activating (auto-restart)`, not
    # `failed`, so a unit looping on an error every two minutes never appears
    # in the failed list at all. Its last exit code does say so.
    local failed unit code
    failed=""
    while read -r unit _rest; do
      [ -n "$unit" ] || continue
      code="$(systemctl show -p ExecMainStatus --value "$unit" 2>/dev/null || true)"
      [ -n "$code" ] && [ "$code" != 0 ] && failed="$failed$unit($code) "
    # --user: these are systemd --user units now. Every source and target they
    # touch belongs to the account that owns this machine, so they run as that
    # account and the system manager knows nothing about them. A plain
    # `systemctl list-units` here silently matched nothing and reported a
    # clean bill of health for units it could not see.
    done < <(systemctl --user list-units --all --plain --no-legend \
      'matrix-sync-backup-manager-*.service' 2>/dev/null || true)
    if [ -z "$failed" ]; then
      health_row pass sync-backup-manager "no failed units"
    else
      health_row fail sync-backup-manager "no failed units" "$failed"
    fi
  }

  # A real round trip, not a --help check: copy a file, move it, trash it, and
  # confirm each one did what it says. fct is the wrapper everything else
  # in this repo deletes things with, so "it runs" is not the question.
  health_fct() {
    command -v fct-cp >/dev/null 2>&1 || { health_row skip fct "installed" ""; return 0; }
    local d="$1/fct" since
    since="$(date +%s)"
    mkdir -p "$d"
    printf 'health-probe\n' > "$d/source.txt"

    # The probe's own records go under a tag and into a file of their own,
    # not into the real history: every run used to add a cp, an mv and an rm
    # of a test file to `matrix log file` and `matrix status history`. The
    # wrappers honour these two for exactly this (the smoke tests use them),
    # and the journal check below reads the tag back, so logging is still
    # proven end to end.
    local FCT_LOG_TAG_OVERRIDE=matrix-fct-health FCT_LOG_FILE_OVERRIDE="$d/fct.json"
    export FCT_LOG_TAG_OVERRIDE FCT_LOG_FILE_OVERRIDE

    if fct-cp "$d/source.txt" "$d/copy.txt" >/dev/null 2>&1 \
      && [ "$(cat "$d/copy.txt" 2>/dev/null)" = "health-probe" ]; then
      health_row pass fct "cp copies contents"
    else
      health_row fail fct "cp copies contents"
    fi

    if fct-mv "$d/copy.txt" "$d/moved.txt" >/dev/null 2>&1 \
      && [ -f "$d/moved.txt" ] && [ ! -e "$d/copy.txt" ]; then
      health_row pass fct "mv moves and leaves nothing behind"
    else
      health_row fail fct "mv moves and leaves nothing behind"
    fi

    # rm must remove it from where it was *and* keep it in the trash — a
    # wrapper that deleted outright would pass a check that only looked at
    # the source path.
    #
    # A name unique to this run, and a glob to find it again: fct suffixes
    # a collision rather than overwriting, so a fixed name lands as
    # "probe.txt.2" on the second run and a check for "probe.txt" reports a
    # failure that is really its own leftovers from last time.
    local trash_root="''${XDG_DATA_HOME:-$HOME/.local/share}/Trash"
    # A file on another filesystem than the home's goes to that filesystem's
    # own trash, .Trash-<uid> at its top, as the FreeDesktop trash says and
    # fct-rm does: on mjolnir /tmp is one, and this check looked only in the
    # home's, failed on a trash that works, and left every probe there.
    local top_trash
    top_trash="$(df --output=target -- "$d" 2>/dev/null | tail -n 1)/.Trash-$(id -u)"
    local probe="matrix-health-probe-$$"
    # FCT_DISABLE: a rename of the probe, not one of the operations under
    # test, so the PATH shim does not log it either.
    FCT_DISABLE=1 mv "$d/moved.txt" "$d/$probe"

    if fct-rm "$d/$probe" >/dev/null 2>&1 && [ ! -e "$d/$probe" ]; then
      local -a trashed=("$trash_root/files/$probe"* "$top_trash/files/$probe"*)
      local found="" f
      for f in "''${trashed[@]}"; do
        [ -e "$f" ] && { found="$f"; break; }
      done
      if [ -n "$found" ]; then
        health_row pass fct "rm trashes rather than deletes" "''${found%/files/*}"
      else
        health_row fail fct "rm trashes rather than deletes" "not found in $trash_root/files or $top_trash/files"
      fi
    else
      health_row fail fct "rm trashes rather than deletes"
    fi

    # Both halves of the trash entry, or the next run inherits a stale
    # .trashinfo pointing at a file that is no longer there; and the probes
    # earlier runs left in the other filesystem's trash.
    \rm -rf -- "$trash_root/files/$probe"* "$trash_root/info/$probe"* \
      "$top_trash/files/matrix-health-probe-"* "$top_trash/info/matrix-health-probe-"*

    # The operations above should have said so in the journal: this run's rm,
    # by the probe's own name, since this check began. That is the end-to-end
    # check that logging works at all on this host.
    #
    # Captured first, matched after. This was `journalctl | grep -q`, and
    # under pipefail grep leaving at the first match kills journalctl with
    # SIGPIPE — so the more records there were, the more surely the check
    # reported "nothing under -t matrix-fct".
    local journal
    journal="$(journalctl -t "$FCT_LOG_TAG_OVERRIDE" --since "@$since" --no-pager -o cat 2>/dev/null || true)"
    if grep -qF -- "$probe" <<< "$journal"; then
      health_row pass fct "operations reach the journal"
    elif [ -n "$journal" ]; then
      health_row fail fct "operations reach the journal" "records arrive, but not this run's rm of $probe"
    else
      health_row fail fct "operations reach the journal" "nothing under -t $FCT_LOG_TAG_OVERRIDE since the check started"
    fi

    # And the other sink: the JSON file `matrix log` reads for a file-backed
    # kind, written by the same call.
    if grep -qF -- "$probe" "$FCT_LOG_FILE_OVERRIDE" 2>/dev/null; then
      health_row pass fct "operations reach the log file"
    else
      health_row fail fct "operations reach the log file" "no record of $probe in the file the wrappers write"
    fi
    unset FCT_LOG_TAG_OVERRIDE FCT_LOG_FILE_OVERRIDE
  }

  health_syncthing() {
    health_unit syncthing syncthing.service user
    health_unit syncthing matrix-syncthing-log-tailer.service user

    # Syncthing parks a folder whose root is missing and will not create it,
    # so a missing root is a folder that is silently not syncing.
    # Home-manager's Syncthing keeps its config under the state directory,
    # not the config one; check both rather than assume either.
    local cfg path missing=""
    for cfg in "''${XDG_STATE_HOME:-$HOME/.local/state}/syncthing/config.xml" \
               "''${XDG_CONFIG_HOME:-$HOME/.config}/syncthing/config.xml"; do
      [ -f "$cfg" ] && break
    done
    if [ -f "$cfg" ]; then
      while IFS= read -r path; do
        [ -n "$path" ] || continue
        [ -d "$path" ] || missing="$missing $path"
      done < <(grep -oP '<folder [^>]*path="\K[^"]+' "$cfg" 2>/dev/null || true)
      if [ -z "$missing" ]; then
        health_row pass syncthing "every folder root exists"
      else
        health_row fail syncthing "every folder root exists" "missing:$missing"
      fi
    else
      health_row skip syncthing "every folder root exists" "no config.xml yet"
    fi
  }


  # ---------------------------------------------------------------------------
  # check-system — the machine under the services: units that failed, the
  # builds it can boot, and how its recent boots ended.
  # ---------------------------------------------------------------------------
  health_system() {
    health_system_last_build
    health_system_units
    health_system_generations
    health_system_boots
    health_system_disks
  }

  # How full every physical disk is, as storage-watch reads it: the same
  # disks and the same lines the log uses. Low is a warning; almost full
  # fails, since the next big write will.
  health_system_disks() {
    if [ -z "$STORAGE_CLI" ]; then
      health_row skip system "disk space" "storage-watch is not on this host"
      return 0
    fi
    local disks mount state summary count=0
    disks="$("$STORAGE_CLI" status --json 2>/dev/null || true)"
    while IFS=$'\t' read -r mount state summary; do
      [ -n "$mount" ] || continue
      count=$((count + 1))
      case "$state" in
        ok) health_row pass system "disk $mount" "$summary" ;;
        fail) health_row fail system "disk $mount" "almost full: $summary" ;;
        warn) health_row warn system "disk $mount" "low: $summary" ;;
        *) health_row warn system "disk $mount" "$summary" ;;
      esac
    done < <(jq -r '.[]? | [.mount, .state, .summary] | @tsv' <<< "$disks" 2>/dev/null || true)
    [ "$count" -gt 0 ] || health_row fail system "disk space" "storage-watch status found no disk"
    return 0
  }

  # How the last `matrix build` or `matrix update` of this machine ended, as a
  # phone says it of Nixup's. The build worker names its logs by their start,
  # puts the machine in the first line (a phone is built from here too) and
  # writes the exit status next to each log.
  health_system_last_build() {
    local log first="" last="" action="" at when
    for log in "$HOME/.local/state/matrix/builds"/build-*.log; do
      [ -r "$log" ] || continue
      IFS= read -r first < "$log" || true
      case "$first" in
        "matrix "*" $CURRENT_HOST started at "*)
          last="$log"
          action="''${first#matrix }"
          action="''${action%% *}" ;;
      esac
    done
    if [ -z "$last" ]; then
      health_row skip system "last build" "no build log on this machine"
      return 0
    fi
    at="$(stat -c %Y "$last" 2>/dev/null || echo 0)"
    when="$(relative_time "@$at")"
    case "$(cat "$last.status" 2>/dev/null || true)" in
      0) health_row pass system "last build" "finished $when" ;;
      130) health_row warn system "last build" "stopped by hand $when" ;;
      "")
        # No status yet: it runs, unless its log has been quiet for an hour.
        if [ $(( $(date +%s) - at )) -lt 3600 ]; then
          health_row skip system "last build" "running now"
        else
          health_row warn system "last build" "never finished, its log ends $when"
        fi ;;
      *) health_row fail system "last build" "failed $when, see matrix $action --log" ;;
    esac
  }

  # Every failed unit, system and user — each one is something that stopped
  # working and stays stopped until someone looks.
  health_system_units() {
    local scope unit result count hint
    for scope in system user; do
      local -a sc=(systemctl)
      hint="journalctl -u <unit>"
      if [ "$scope" = user ]; then
        sc=(systemctl --user)
        hint="journalctl --user -u <unit>"
      fi
      count=0
      while read -r unit _rest; do
        [ -n "$unit" ] || continue
        count=$((count + 1))
        result="$("''${sc[@]}" show -p Result --value "$unit" 2>/dev/null || true)"
        health_row fail system "$unit" "failed''${result:+ ($result)} — see $hint"
      done < <("''${sc[@]}" list-units --state=failed --no-legend --plain 2>/dev/null || true)
      [ "$count" -eq 0 ] && health_row pass system "no failed $scope units"
    done
    return 0
  }

  # The newest few NixOS generations, and which of them is running, booted, or
  # waiting for the next boot.
  #
  # A generation's link is made when it is built, so the link's own time (not
  # the store path's, which is 1970) is when that build happened.
  health_system_generations() {
    local profiles=/nix/var/nix/profiles current running booted
    local f gen target version when marks
    if [ ! -e "$profiles/system" ]; then
      health_row skip system "generations" "no NixOS system profile here"
      return 0
    fi
    current="$(readlink -f "$profiles/system" 2>/dev/null || true)"
    running="$(readlink -f /run/current-system 2>/dev/null || true)"
    booted="$(readlink -f /run/booted-system 2>/dev/null || true)"

    while IFS= read -r gen; do
      [ -n "$gen" ] || continue
      f="$profiles/system-$gen-link"
      target="$(readlink -f "$f" 2>/dev/null || true)"
      version="$(basename "$target")"
      version="''${version#*-nixos-system-}"
      version="''${version#"$CURRENT_HOST"-}"
      when="$(stat -c %Y "$f" 2>/dev/null || echo 0)"
      marks=""
      [ "$target" = "$running" ] && marks="$marks running"
      [ "$target" = "$booted" ] && marks="$marks booted"
      [ "$target" = "$current" ] && [ "$target" != "$running" ] && marks="$marks next-boot"
      health_row pass system "generation $gen" "$version, built $(relative_time "@$when")''${marks:+ ·$marks}"
    done < <(for f in "$profiles"/system-*-link; do
               [ -e "$f" ] || continue
               f="''${f##*/system-}"
               printf '%s\n' "''${f%-link}"
             done | sort -n | tail -n 5)

    # Built and made the default, but not switched to: `nixos-rebuild boot`,
    # or a switch that failed half way.
    if [ -n "$current" ] && [ "$current" != "$running" ]; then
      health_row warn system "default generation" "not the running one — it starts at the next boot"
    fi

    # Running a newer generation than the one booted is normal after a
    # switch. What matters is the kernel: a new one only runs after a reboot.
    if [ -n "$booted" ] && [ "$booted" != "$running" ]; then
      if [ "$(readlink -f /run/booted-system/kernel 2>/dev/null)" != "$(readlink -f /run/current-system/kernel 2>/dev/null)" ]; then
        health_row warn system "kernel" "a newer kernel is installed — it runs after a reboot"
      else
        health_row pass system "kernel" "booted kernel is the current one"
      fi
    fi
    return 0
  }

  # How the last few boots ended. A boot whose journal ends with "Journal
  # stopped" was shut down; one that just stops was a crash, a power cut or
  # a hard reset. Those are warnings, not failures: they are history, and the
  # machine is up now — but several in a row is worth knowing.
  health_system_boots() {
    local boots first id last msgs started ran
    boots="$(journalctl --list-boots -o json --no-pager 2>/dev/null || true)"
    if ! jq -e 'type == "array" and length > 0' <<< "$boots" >/dev/null 2>&1; then
      health_row skip system "boots" "the boot list is not readable from the journal"
      return 0
    fi

    first="$(jq -r '.[-1].first_entry // 0' <<< "$boots")"
    health_row pass system "this boot" "up since $(relative_time "@$((first / 1000000))")"

    while IFS=$'\t' read -r id first last; do
      [ -n "$id" ] || continue
      # A date, not "5d ago": two boots on the same day would read the same.
      started="$(date -d "@$((first / 1000000))" '+%d %b %H:%M' 2>/dev/null || echo "?")"
      ran="$(human_duration $(( (last - first) / 1000000 )))"
      # Captured, then matched — see health_fct for why not a pipe into grep -q.
      msgs="$(journalctl -b "$id" -n 5 -o cat --no-pager 2>/dev/null || true)"
      if [ -z "$msgs" ]; then
        health_row skip system "boot $started" "its journal is not readable"
      elif grep -qi "journal stopped" <<< "$msgs"; then
        health_row pass system "boot $started" "ran $ran, shut down cleanly"
      else
        health_row warn system "boot $started" "ran $ran, ended without a clean shutdown (crash, power cut or reset)"
      fi
    done < <(jq -r '.[:-1] | reverse | .[:5][] | [.boot_id, (.first_entry | tostring), (.last_entry | tostring)] | @tsv' <<< "$boots")
    return 0
  }
''
