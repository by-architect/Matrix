#!/usr/bin/env bash
# Once: check the music library on mjolnir, tidy it, reinstall the broken songs, then make the phone match it.
#
# Asks (each answered beforehand by its PMC_ANSWER_ setting, which is how pmc and Claude run it):
#   fold multi-artist folders and drop duplicate copies first     PMC_ANSWER_TIDY (y/n, default y)
#   reinstall the broken songs from Deezer (YouTube when not there) PMC_ANSWER_REINSTALL (y/n, default y)
#   then make the phone match the library                         PMC_ANSWER_PHONE (y/n, default y)
#   songs only the phone has then: delete them there, or keep      PMC_ANSWER_EXTRA (delete or keep)
#   compare every song on the phone byte by byte (slow)           PMC_ANSWER_COMPARE (y/n, default n)
# Makes nothing here: it works on mjolnir. The work runs there as a background job (sm-music-repair), so closing
# this terminal does not stop it; running the script again while it works only follows it again.
# Needs: SSH to mjolnir with the main key (its address and user: the vault note matrix-host-mjolnir, from the vault's
# copy), mjolnir rebuilt with the storage-manager mirror, and for the reinstall a Deezer login that works (the vault's
# deezer.android.app item, its key).
#
# What happens there, in order (sm music repair, then sm music mirror run --first):
#   1. every song is decoded, so the tidy below keeps the copies that play
#   2. "A;B" artist folders are folded into the first artist
#   3. a song in one folder twice keeps its best copy
#   4. what is still broken is reinstalled
#   5. the phone gets what it lacks or holds differently, songs mjolnir dropped are deleted there (or kept), its
#      playlists are pointed at where their songs are now, and from then on the mirror keeps it so by itself

pmc_lib="$(command -v pmc || true)"
grep -qs PMC_AS_LIB "$pmc_lib" || { echo "This script needs pmc 1.5 or newer (the Matrix flake: matrix/home/project-manager)." >&2; exit 1; }
PMC_AS_LIB=1 source "$pmc_lib"
pmc_script "Music repair on mjolnir"

# --- Where: mjolnir, from its vault note matrix-host-mjolnir, read with the repository this script is in.
source "$SCRIPT_HOME/scripts/lib-host-data.sh"
hosts_dir="$(host_data_dir "$SCRIPT_HOME" "$WORK")" || die "This script reads mjolnir's address from the vault (why it could not is above)."
host_file="$hosts_dir/mjolnir.json"
[[ -f $host_file ]] || die "The vault has no note matrix-host-mjolnir: this script reads mjolnir's address from it."
ssh_user="$(jq -r '.user.name' "$host_file")"
ssh_ip="$(jq -r '.ssh.ip' "$host_file")"
ssh_port="$(jq -r '.ssh.port // 22' "$host_file")"
unit="sm-music-repair"
# Expanded on mjolnir, not here: its home, not this one.
# shellcheck disable=SC2016
state='$HOME/.local/state/matrix/storage-manager'

remote() { ssh -o BatchMode=yes -o ConnectTimeout=15 -p "$ssh_port" "$ssh_user@$ssh_ip" "$@"; }

# Follow the job's lines from <since> (an @epoch) until it ends, then say how it went. A connection that drops is
# not the job ending: it is asked again, and only after five minutes without an answer does this give up following.
follow() {
  local since="$1" follower result now misses=0
  info "Its lines follow. Ctrl-C stops only the following: the work goes on on mjolnir."
  remote "journalctl --user -u $unit -f -o cat --since '$since'" &
  follower=$!
  trap 'kill "$follower" 2>/dev/null; echo; info "Still working on mjolnir. Run this script again to follow it."; exit 0' INT
  while true; do
    sleep 15
    now="$(remote "systemctl --user is-active $unit" 2>/dev/null || true)"
    if [[ -z $now ]]; then
      if (( ++misses >= 20 )); then
        kill "$follower" 2>/dev/null || true
        info "mjolnir stopped answering; the job goes on there. Run this script again to follow it."
        exit 0
      fi
    elif [[ $now == active || $now == activating ]]; then
      misses=0
    else
      break
    fi
  done
  sleep 3
  kill "$follower" 2>/dev/null || true
  wait "$follower" 2>/dev/null || true
  trap - INT
  result="$(remote "cat \"$state/repair-run.exit\" 2>/dev/null" || true)"
  case "$result" in
    0) ok "Done. From now on mjolnir copies new songs to the phone by itself (sm music mirror)." ;;
    "") die "The job on mjolnir ended without saying how; its lines: ssh mjolnir journalctl --user -u $unit" ;;
    *) die "Some steps failed (see the lines above). Running this script again repeats only what is left to do." ;;
  esac
}

step "Reaching mjolnir"
remote true || die "mjolnir ($ssh_ip, port $ssh_port) does not answer over SSH."
# shellcheck disable=SC2016  # the sm on mjolnir's PATH, found there
sm="$(remote 'readlink -f "$(command -v sm)"' 2>/dev/null || true)"
[[ -n $sm ]] || die "There is no sm on mjolnir: import matrix/home/storage-manager there and rebuild it."
remote "$sm music mirror -h" >/dev/null 2>&1 || die "mjolnir's sm is older than this script: rebuild mjolnir first."
ok "sm on mjolnir: $sm"

if remote "systemctl --user is-active --quiet $unit" 2>/dev/null; then
  step "A repair is already running on mjolnir"
  follow "$(remote "systemctl --user show -p ActiveEnterTimestamp --value --timestamp=unix $unit")"
  exit 0
fi

# --- Every question first, so the work runs without stopping to ask.
step "What to do"
tidy=0; reinstall=0; phone=0; compare=0; extra=delete
if answer_yes TIDY "Fold multi-artist folders and drop duplicate copies first?" y; then tidy=1; fi
if answer_yes REINSTALL "Reinstall the broken songs (Deezer, else YouTube)?" y; then reinstall=1; fi
if answer_yes PHONE "Then make the phone match the library?" y; then phone=1; fi
if (( phone )); then
  extra="$(answer_choice EXTRA "Songs only the phone has then (old copies mjolnir dropped)" \
    "delete   them from the phone" \
    "keep     them, and copy them into mjolnir's library")"
  extra="${extra%% *}"
  if answer_yes COMPARE "Also compare every song on the phone byte by byte (it reads all of it, about half an hour)?" n; then
    compare=1
  fi
fi
(( tidy || reinstall || phone )) || { info "Nothing asked for."; exit 0; }

if (( reinstall )); then
  step "Deezer login"
  remote "$sm music lists login" || die "Deezer does not take the login, so nothing could be reinstalled. Copy a new arl cookie from deezer.com (logged in, in a browser) into the vault (nx-vault set deezer.android.app key), rebuild mjolnir, and run this again — or answer n to the reinstall."
fi

# --- The work, as one job on mjolnir: the library first, then the phone.
repair_args=""
if (( tidy )); then repair_args+=" --tidy"; fi
if (( reinstall )); then repair_args+=" --reinstall"; fi
mirror_args="--first"
if [[ $extra == delete ]]; then mirror_args+=" --delete-extra"; fi
if (( compare )); then mirror_args+=" --check-all"; fi

# The job, as mjolnir runs it. The phone part waits for the phone: the first copy happens only on Wi-Fi with enough
# battery, and until it has happened the mirror does not start by itself, so the job keeps asking, every ten minutes
# for up to a day.
runner="$(cat <<EOF
#!/usr/bin/env bash
# Written by scripts/setup-music-repair.sh; runs once on mjolnir as $unit.
sm='$sm'
state="$state"
status=0
printf '\n== The library ==\n'
"\$sm" music repair$repair_args --yes || status=1
if [ $phone = 1 ]; then
  printf '\n== The phone ==\n'
  tries=0
  mirror_args="$mirror_args"
  # Run again after the mirror has started, this is an ordinary run: a song
  # only the phone has is then new on the phone, and must not be deleted.
  if grep -q '"started": true' "\$state/music-mirror.json" 2>/dev/null; then
    mirror_args="\${mirror_args/--first/}"
    mirror_args="\${mirror_args/--delete-extra/}"
  fi
  while :; do
    plan="\$("\$sm" music mirror run --first --dry-run --json 2>/dev/null || true)"
    only_phone="\$(printf '%s\n' "\$plan" | sed -n 's/.*"extra": *\([0-9]*\).*/\1/p')"
    if [ -n "\$only_phone" ]; then
      # A tidy leaves a few hundred old copies on the phone at most. Thousands
      # would be a library that is not all there, and deleting them would
      # empty the phone.
      if [ "$extra" = delete ] && [ "\$only_phone" -gt 2000 ]; then
        echo "\$only_phone songs only on the phone is far more than a tidy leaves: the phone is left alone. Look at the library first."
        status=1
        break
      fi
      "\$sm" music mirror run \$mirror_args --max-delete 2000 || true
      if grep -q '"started": true' "\$state/music-mirror.json" 2>/dev/null; then
        break
      fi
    fi
    tries=\$((tries + 1))
    if [ "\$tries" -ge 144 ]; then
      echo "the phone was not reachable on Wi-Fi for a day; when it is: sm music mirror run \$mirror_args"
      status=1
      break
    fi
    echo "waiting for the phone (reachable, on Wi-Fi, battery); asking again in 10 minutes"
    sleep 600
  done
fi
echo "\$status" > "\$state/repair-run.exit"
EOF
)"

step "Starting the job on mjolnir"
remote "mkdir -p \"$state\" && rm -f \"$state/repair-run.exit\" && cat > \"$state/repair-run.sh\" && chmod 755 \"$state/repair-run.sh\"" <<< "$runner" \
  || die "Could not write the job to mjolnir."
since="@$(remote 'date +%s')"
remote "systemctl --user reset-failed $unit 2>/dev/null; systemd-run --user --unit=$unit --collect --nice=10 -p IOSchedulingClass=idle \"$state/repair-run.sh\"" >/dev/null \
  || die "Could not start the job on mjolnir (systemd-run)."
ok "Started as $unit. Decoding every song first takes 10–20 minutes."
if (( reinstall )); then info "Each broken song is then downloaded again: a few seconds to a minute each."; fi
if (( phone )); then info "Copying to the phone waits while it is not on Wi-Fi or low on battery."; fi

follow "$since"
