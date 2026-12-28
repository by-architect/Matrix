# pmc-script — the shell behind the `pmc` command (./default.nix).
#
# Builds, runs, signs and publishes the project you are in: an Android app
# of whatever kind (Flutter, Gradle in Kotlin or Java and the android/ folder
# of React Native and Capacitor apps, or a Mozilla source tree built with
# mach: Firefox for Android), and what the usual build systems make (CMake,
# Meson, Make, cargo, Go, Zig, npm, Deno, Python, .NET, Maven, Gradle, Nix,
# just, plain C and C++). Ported from the android-builder script of the
# AgentsOfSmith project. What a command needs and was not given — debug or
# release, which app, which files, a new version — it asks for; what stays
# the same (the app of a build with several, the flavor) it asks once and
# keeps in ~/.config/pmc/projects.json. Host builds share one systemd slice
# (see "memory: builds on swap"). A project shell runs local jobs in its
# container and needs the host group for device and system builds.
# A project's own scripts (scripts/build-apk-release, run-apk-debug, …) do a
# step in place of pmc, using pmc as a library for their questions (see
# "project scripts"). `pmc build -m` has pmc on another of your machines
# build the branch, taken there by git (see "building on another
# machine"). `pmc publish fdroid` hands over to the F-Droid wizard
# (./fdroid-submit.sh). default.nix declares the help screens and supplies
# PMC_* (PMC_MACHINES: where a build can be sent) and FDROID_SUBMIT. Returns
# the script text.
{ ... }:

''
  # Answers to questions come from the terminal, whatever stdin is (see the
  # prompt_* helpers in printer-helper-lib). Paths you type are relative to
  # where you started, and the commands below move into the project.
  ORIG_PWD="$PWD"

  # The JDK, adb and python3 are fallbacks, after your own: an adb that differs
  # from the one Android Studio started kills its server, and Gradle builds with
  # whatever `java` comes first. Only when you have none does pmc bring its own.
  PATH="$PATH:$PMC_FALLBACK_PATH"

  # What pmc remembers per project: the app and flavor it asked for, and the
  # version of a build that is given its version on the command line.
  PMC_STATE="''${XDG_CONFIG_HOME:-$HOME/.config}/pmc/projects.json"

  # Joins the fields of one line of a list (a build output: path, ABI,
  # variant). Not a tab: tabs run together when a field is empty.
  SEP=$'\x1f'

  # ---------------------------------------------------------------- output
  #
  # Every step and result goes to stderr, so stdout carries only what a command
  # prints on purpose (`pmc version`).

  step()    { printf '\n%s==>%s %s%s%s\n' "$C_INFO" "$C_RESET" "$C_BOLD" "$*" "$C_RESET" >&2; }
  info()    { printf '    %s\n' "$*" >&2; }
  ok()      { printf '    %s✔%s %s\n' "$C_SUCCESS" "$C_RESET" "$*" >&2; }
  # Not `warn`: the shared library's warn is one line in one color, and the
  # library itself calls it. This is the indented "!" line of a build log.
  caution() { printf '    %s!%s %s\n' "$C_WARNING" "$C_RESET" "$*" >&2; }
  die()     { printf '\n%s✘ Error:%s %s\n' "$C_ERROR" "$C_RESET" "$*" >&2; exit 1; }

  # ---------------------------------------------------------------- questions

  # Set only by build-publish and by scripts it runs. Never turn a missing
  # answer into consent to make a key, replace a signature or edit a repo.
  BUILD_PUBLISH=""

  # ask "Question" [default]  -> the answer, or the default when empty
  ask() {
    [[ -z $BUILD_PUBLISH ]] || die "build-publish needs an answer in advance: $1"
    prompt_line "$1" "''${2:-}" || die "Cancelled."
  }

  # ask_secret "Question"  -> what was typed, not shown while typing
  ask_secret() {
    local reply=""
    [[ -z $BUILD_PUBLISH ]] || die "Configure $1 in the signing settings before running build-publish."
    prompt_has_tty || die "no terminal to ask on: $1"
    printf '%s?%s %s: ' "$C_ACCENT" "$C_RESET" "$1" >&2
    IFS= read -rs reply < /dev/tty || true
    printf '\n' >&2
    printf '%s' "$reply"
  }

  # confirm "Question" [y|n]  -> success for yes; y is the default
  confirm() {
    [[ -z $BUILD_PUBLISH ]] || die "build-publish cannot answer: $1"
    prompt_yes_no "$1" "''${2:-y}"
  }

  # choose_n "Question" item...  -> the number of the chosen item, asking only
  # when there is more than one
  choose_n() {
    local question="$1"
    shift
    if [ "$#" -eq 1 ]; then
      echo 1
      return 0
    fi
    [[ -z $BUILD_PUBLISH ]] || die "Choose in advance for build-publish: $question ($*)"
    prompt_choice "$question" "$@" || die "Cancelled."
  }

  # choose "Question" item...  -> the chosen item. Called inside $(...), where
  # errexit is off, so a cancelled menu exits here rather than going on.
  choose() {
    local n
    n="$(choose_n "$@")" || exit 1
    shift
    printf '%s\n' "''${@:n:1}"
  }

  # in_list <word> <item>...  -> success when <word> is one of the items
  in_list() {
    local word="$1" item
    shift
    for item in "$@"; do
      if [[ $item == "$word" ]]; then return 0; fi
    done
    return 1
  }

  # list_index <word> <item>...  -> its number among the items, 0 when absent
  list_index() {
    local word="$1" item i=0
    shift
    for item in "$@"; do
      i=$((i + 1))
      if [[ $item == "$word" ]]; then
        echo "$i"
        return 0
      fi
    done
    echo 0
  }

  # any_file <path>...  -> success when one of them exists (for a glob that
  # may match nothing: any_file ../capacitor.config.*)
  any_file() {
    local f
    for f in "$@"; do
      if [[ -e $f ]]; then return 0; fi
    done
    return 1
  }

  # full_path <typed path>  -> absolute path (handles ~ and paths relative to
  # where pmc was started)
  full_path() {
    local p="''${1/#\~/$HOME}"
    [[ $p == /* ]] || p="$ORIG_PWD/$p"
    readlink -m "$p"
  }

  # open_editor <file>  -> nvim (or $VISUAL, $EDITOR, vim, nano), until you quit.
  # An editor setting may carry arguments ("code -w"), so it is split into words.
  open_editor() {
    local -a editor=()
    local e
    for e in nvim "''${VISUAL:-}" "''${EDITOR:-}" vim nano vi; do
      [ -n "$e" ] || continue
      read -r -a editor <<< "$e"
      if command -v "''${editor[0]}" >/dev/null 2>&1; then break; fi
      editor=()
    done
    [ "''${#editor[@]}" -gt 0 ] || die "No text editor found. Install nvim (or set EDITOR)."
    prompt_has_tty || die "No terminal available to open ''${editor[0]}. Choose \"Use a notes file\" instead."
    info "Opening ''${editor[0]} — write the notes, then save and quit (:wq in nvim)."
    "''${editor[@]}" "$1" </dev/tty >/dev/tty 2>&1 || die "''${editor[0]} closed with an error."
  }

  # ---------------------------------------------------------------- picking files

  # build_files <folder> [pattern]...  -> its files that match a pattern
  # (*.xpi), newest first: by default its APKs and AABs, or with PICK_ANY=1
  # (a project that is not an Android app) every file
  PICK_ANY=0
  build_files() {
    local dir="$1" p
    local -a match=()
    shift
    if (( $# == 0 && PICK_ANY )); then set -- '*'; fi
    if (( $# == 0 )); then set -- '*.apk' '*.aab'; fi
    for p in "$@"; do match+=(''${match[0]:+-o} -iname "$p"); done
    find "$dir" -maxdepth 1 -type f ! -name '.*' \( "''${match[@]}" \) -printf '%T@\t%p\n' 2>/dev/null \
      | sort -rn | cut -f2-
  }

  # version_prefix <file name>  -> the name up to and including its version
  # (dejavu-2.1.0-arm64-v8a.apk -> dejavu-2.1.0), empty when it has none
  version_prefix() {
    sed -nE 's/^(.*[-_]v?[0-9]+(\.[0-9]+)+)([-_.].*)?$/\1/p' <<< "$1"
  }

  # newest_release_set <file>...  -> the numbers (from 1) of the newest
  # release's files among these, which come newest first: the newest file that
  # is not a debug build, and every other one named like it up to its version
  # (dejavu-2.1.0.aab, dejavu-2.1.0-arm64-v8a.apk, …). A file whose -signed
  # copy is there too is left out.
  newest_release_set() {
    local i name prefix="" newest=-1 names_text
    local -a names=()
    for i in "$@"; do names+=("$(basename "$i")"); done
    names_text="$(printf '%s\n' "''${names[@]}")"
    for i in "''${!names[@]}"; do
      if [[ ''${names[i],,} != *debug* ]]; then
        newest="$i"
        break
      fi
    done
    if (( newest < 0 )); then return 0; fi
    prefix="$(version_prefix "''${names[newest]}")"
    if [[ -z $prefix ]]; then
      echo "$((newest + 1))"
      return 0
    fi
    for i in "''${!names[@]}"; do
      name="''${names[i]}"
      if [[ ''${name,,} == *debug* || $(version_prefix "$name") != "$prefix" ]]; then continue; fi
      if [[ $name != *-signed.* ]] && grep -qxF "''${name%.*}-signed.''${name##*.}" <<< "$names_text"; then continue; fi
      echo "$((i + 1))"
    done
  }

  # pick_files <question> <folder> <set|one> [pattern]...  -> PICKED: files
  # picked by their numbers in the list of <folder>'s files (build_files:
  # APKs and AABs, or the ones the patterns match) — 1 3, or 1-3 — or typed
  # as paths (~ and globs work). Enter takes the suggestion, marked •: the
  # newest release's files (set), or the newest file (one). PMC_ANSWER_FILES
  # (one path a line) answers it.
  PICKED=()
  pick_files() {
    local question="$1" dir="$2" suggest="$3" i n width=0 reply word path mark first last bad
    local -a list=() suggested=() words=() matches=() patterns=("''${@:4}")
    if [[ -n ''${PMC_ANSWER_FILES:-} ]]; then
      PICKED=()
      while IFS= read -r path; do
        if [[ -z $path ]]; then continue; fi
        path="$(full_path "$path")"
        [[ -f $path ]] || die "PMC_ANSWER_FILES names a file that is not there: $path"
        # Only the kinds of file asked for (*.aab), when the question names them.
        if (( ''${#patterns[@]} )); then
          mark=""
          shopt -s nocasematch
          for word in "''${patterns[@]}"; do
            # shellcheck disable=SC2053 # the pattern is meant to match
            if [[ $(basename "$path") == $word ]]; then mark=1; fi
          done
          shopt -u nocasematch
          if [[ -z $mark ]]; then continue; fi
        fi
        PICKED+=("$path")
      done <<< "$PMC_ANSWER_FILES"
      if (( ''${#PICKED[@]} )); then
        for path in "''${PICKED[@]}"; do info "$question: $path"; done
        return 0
      fi
      caution "None of the files given (PMC_ANSWER_FILES) is ''${patterns[*]:-a file}."
    fi
    [[ -z $BUILD_PUBLISH ]] || die "No matching files from this build for: $question"
    if [[ -d $dir ]]; then mapfile -t list < <(build_files "$dir" "''${patterns[@]}" | sed -n 1,20p); fi

    if (( ''${#list[@]} )); then
      if [[ $suggest == set ]]; then
        mapfile -t suggested < <(newest_release_set "''${list[@]}")
      else
        suggested=(1)
      fi
      for i in "''${list[@]}"; do
        n="$(basename "$i")"
        if (( ''${#n} > width )); then width=''${#n}; fi
      done
      info "In $dir, newest first:"
      for i in "''${!list[@]}"; do
        mark=" "
        if [[ " ''${suggested[*]} " == *" $((i + 1)) "* ]]; then mark="$C_SUCCESS•$C_RESET"; fi
        printf '    %s%2d%s %s %-*s  %s%s, %s%s\n' "$C_ACCENT" "$((i + 1))" "$C_RESET" "$mark" \
          "$width" "$(basename "''${list[i]}")" "$C_DIM" "$(human_bytes "$(stat -c %s "''${list[i]}")")" \
          "$(relative_time "@$(stat -c %Y "''${list[i]}")")" "$C_RESET" >&2
      done
    elif (( PICK_ANY || ''${#patterns[@]} )); then
      info "No ''${patterns[*]:-files} in $dir: type their paths."
    else
      info "No APK or AAB in $dir: type the paths of the files."
    fi

    prompt_has_tty || die "No terminal to ask on: $question (give the files as PMC_ANSWER_FILES, one path a line)"
    while true; do
      reply="$(ask "$question (numbers or paths)" "''${suggested[*]}")"
      if [[ $reply == q ]]; then die "Cancelled."; fi
      PICKED=()
      bad=""
      # Not -r: a backslash keeps a space inside a path (my\ app.apk).
      # shellcheck disable=SC2162
      read -a words <<< "$reply"
      for word in "''${words[@]}"; do
        if [[ $word =~ ^([0-9]+)(-([0-9]+))?$ ]]; then
          first=$((10#''${BASH_REMATCH[1]}))
          last=$((10#''${BASH_REMATCH[3]:-''${BASH_REMATCH[1]}}))
          if (( first < 1 || last > ''${#list[@]} || first > last )); then
            bad="$word"
            continue
          fi
          for (( n = first; n <= last; n++ )); do PICKED+=("''${list[n - 1]}"); done
          continue
        fi
        path="$(full_path "$word")"
        if [[ $path == *[*?[]* ]]; then
          shopt -s nullglob
          # shellcheck disable=SC2206 # the glob is meant to expand
          matches=($path)
          shopt -u nullglob
          if (( ''${#matches[@]} )); then PICKED+=("''${matches[@]}"); else bad="$word"; fi
        elif [[ -f $path ]]; then
          PICKED+=("$path")
        else
          bad="$word"
        fi
      done
      if [[ -n $bad ]]; then
        caution "Not a number from the list, nor a file: $bad"
        continue
      fi
      if (( ''${#PICKED[@]} == 0 )); then
        caution "Pick at least one file."
        continue
      fi
      break
    done
    # Each file once, in the order given.
    mapfile -t PICKED < <(printf '%s\n' "''${PICKED[@]}" | awk '!seen[$0]++')
  }

  # ---------------------------------------------------------------- tools and the Android SDK

  need() { command -v "$1" >/dev/null 2>&1 || die "'$1' is not installed or not in PATH."; }

  find_sdk() {
    local dir file
    for dir in "''${ANDROID_HOME:-}" "''${ANDROID_SDK_ROOT:-}"; do
      if [[ -n $dir && -d $dir ]]; then printf '%s\n' "$dir"; return 0; fi
    done
    for file in local.properties android/local.properties; do
      if [[ -f $file ]]; then
        dir="$(sed -n 's/^sdk\.dir=//p' "$file" | sed -n 1p)"
        if [[ -n $dir && -d $dir ]]; then printf '%s\n' "$dir"; return 0; fi
      fi
    done
    if command -v adb >/dev/null 2>&1; then           # .../Sdk/platform-tools/adb -> .../Sdk
      dir="$(dirname "$(dirname "$(readlink -f "$(command -v adb)")")")"
      if [[ -d $dir/build-tools ]]; then printf '%s\n' "$dir"; return 0; fi
    fi
    # Android Studio's place, then the one mach installs for Mozilla trees.
    for dir in "$HOME/Android/Sdk" "$HOME/.mozbuild/android-sdk-linux"; do
      if [[ -d $dir/build-tools ]]; then printf '%s\n' "$dir"; return 0; fi
    done
    return 0
  }

  # build_tool <name>  -> path of an SDK build tool (zipalign, aapt2, apksigner):
  # the one on PATH, else the newest build-tools of the SDK
  build_tool() {
    local name="$1" sdk latest
    if command -v "$name" >/dev/null 2>&1; then command -v "$name"; return 0; fi
    sdk="$(find_sdk)"
    [[ -n $sdk ]] || die "Android SDK not found. Set ANDROID_HOME."
    latest="$(printf '%s\n' "$sdk"/build-tools/*/ | sort -V | tail -1)"
    [[ -x ''${latest}$name ]] || die "'$name' not found in $sdk/build-tools."
    printf '%s\n' "''${latest}$name"
  }

  # local_sdk_dir  -> the SDK local.properties names, when it is a folder
  local_sdk_dir() {
    local dir=""
    if [[ -f local.properties ]]; then dir="$(prop local.properties sdk.dir)"; fi
    if [[ -n $dir && -d $dir ]]; then printf '%s\n' "$dir"; fi
    return 0
  }

  # gradle_sdk_env  -> ANDROID_HOME and ANDROID_SDK_ROOT the way the Android
  # Gradle plugin accepts them, set in the subshell Gradle runs in. The plugin
  # takes the SDK from local.properties when that names one; otherwise it
  # refuses to start when ANDROID_HOME, ANDROID_SDK_ROOT and the android.home
  # system property (which a build can set itself) name different SDKs.
  gradle_sdk_env() {
    local sdk
    if [[ -n $(local_sdk_dir) ]]; then return 0; fi
    # The build names its SDK itself: the environment must not name another.
    if grep -qsE 'android\.home' settings.gradle settings.gradle.kts build.gradle build.gradle.kts gradle.properties; then
      unset ANDROID_HOME ANDROID_SDK_ROOT
      return 0
    fi
    if [[ -n ''${ANDROID_HOME:-} ]]; then
      if [[ -n ''${ANDROID_SDK_ROOT:-} ]]; then export ANDROID_SDK_ROOT="$ANDROID_HOME"; fi
      return 0
    fi
    sdk="$(find_sdk)"
    if [[ -n $sdk ]]; then
      export ANDROID_HOME="$sdk"
      unset ANDROID_SDK_ROOT
    fi
    return 0
  }

  # run_gradle <argument>...  -> Gradle the way this project runs it: through
  # mach in a Mozilla tree (it sets the SDK, the JDK and the encoding Gecko's
  # build wants), else ./gradlew, else the gradle on PATH; among the builds,
  # in their share of RAM (see limited)
  run_gradle() {
    memory_limit
    if [[ $PROJECT_TYPE == mach ]]; then
      info "''${C_DIM}./mach gradle $*''${C_RESET}"
      limited ./mach gradle "$@"
      return
    fi
    info "''${C_DIM}gradle $*''${C_RESET}"
    (
      gradle_sdk_env
      memory_scope gradle "$@"
      if [[ -x ./gradlew ]]; then exec ./gradlew "$@"; fi
      if [[ -f ./gradlew ]]; then exec sh ./gradlew "$@"; fi
      need gradle
      exec gradle "$@"
    ) || memory_stopped "$?"
  }

  # run_flutter <argument>...  -> flutter, with the same SDK settings, among
  # the builds like run_gradle
  run_flutter() {
    memory_limit
    (
      gradle_sdk_env
      need flutter
      memory_scope flutter "$@"
      exec flutter "$@"
    ) || memory_stopped "$?"
  }

  # ---------------------------------------------------------------- memory: builds on swap
  #
  # A build must not freeze the rest of the machine. On the host everything
  # pmc builds shares one systemd slice, pmc.slice: pmc's own work
  # (pmc build, run, sign, publish and scripts move into it when they start),
  # project scripts (pmc_script moves them in), `pmc limited <command>`, and
  # the Gradle and Kotlin daemons they start. Together they hold at most their
  # share of RAM (the slice's MemoryHigh: PMC_BUILD_MEMORY, the setting
  # services.project-manager.pmc.buildMemory); past it the kernel moves their
  # memory to swap (zram first, then the disk), so they slow down instead of
  # taking RAM from your apps. Swap is never limited, and nothing is stopped
  # for memory. --memory (PMC_MEMORY for a script) gives the builds another
  # share for as long as that run lasts: 12G, 75%, or none for all the RAM
  # they need.
  # A Gradle or Kotlin daemon started outside pmc (Android Studio, a bare
  # ./gradlew) is moved in too when pmc starts work. What it holds by then
  # stays counted where it started (the kernel keeps it there); what it takes
  # after that counts among the builds.
  # Gradle keeps its own heap settings (org.gradle.jvmargs).

  PMC_SLICE="pmc.slice"
  MEMORY_SETTLED=0
  MEMORY_MAX=""   # this run's --memory (12G, 75% or none); empty when not given

  # mem_total  -> this machine's memory, in bytes
  mem_total() { awk '/^MemTotal:/ { printf "%d\n", $2 * 1024 }' /proc/meminfo; }

  # to_bytes <size>  -> bytes: 12G, 1.5g, 512M, 12GiB, 2048k, or 75% (of this
  # machine's memory); nothing when it is not a size
  to_bytes() {
    local s="''${1,,}"
    s="''${s%b}"
    s="''${s%i}"
    if [[ $s =~ ^([0-9]+)%$ ]]; then
      echo "$(( $(mem_total) * BASH_REMATCH[1] / 100 ))"
      return 0
    fi
    if [[ ! $s =~ ^[0-9]+(\.[0-9]+)?[kmgt]?$ ]]; then return 0; fi
    awk -v s="$s" 'BEGIN {
      u = substr(s, length(s)); m = 1
      if (u == "k") m = 1024; else if (u == "m") m = 1024 ^ 2
      else if (u == "g") m = 1024 ^ 3; else if (u == "t") m = 1024 ^ 4
      printf "%d\n", (s + 0) * m }'
  }

  # systemd_user <method> <signature> <argument>...  -> a call to the systemd
  # user manager; fails, quietly, where there is none (a sandbox, a login
  # without one)
  systemd_user() {
    command -v busctl >/dev/null 2>&1 || return 1
    busctl --user call org.freedesktop.systemd1 /org/freedesktop/systemd1 \
      org.freedesktop.systemd1.Manager "$@" >/dev/null 2>&1
  }

  # in_builds [pid]  -> success when that process (this shell) is in pmc.slice
  in_builds() { grep -qF "/$PMC_SLICE/" "/proc/''${1:-$BASHPID}/cgroup" 2>/dev/null; }

  # share_shown  -> the builds' share from the settings, as said: 25% of RAM
  # (3.7 GB), or 6G of RAM
  share_shown() {
    local share="''${PMC_BUILD_MEMORY:-25%}"
    if [[ $share == *% ]]; then printf '%s of RAM (%s)\n' "$share" "$(human_bytes "$(to_bytes "$share")")"
    else printf '%s of RAM\n' "$share"; fi
  }

  # memory_dir  -> where each pmc run given --memory keeps it while it lasts,
  # in a file named after its process
  memory_dir() { printf '%s/pmc-memory\n' "''${XDG_RUNTIME_DIR:-/tmp/pmc-$UID}"; }

  # memory_limit  -> MEMORY_MAX: --memory (PMC_MEMORY for a script) for this
  # run, or nothing; said once. Given, it is the builds' share for as long as
  # this run lasts (memory_share). Never asked, never kept.
  memory_limit() {
    local reply bytes size dir
    if (( MEMORY_SETTLED )); then return 0; fi
    MEMORY_SETTLED=1
    reply="''${MEMORY_OPT:-''${PMC_MEMORY:-}}"
    if [[ -n $PMC_SHELL_PYTHON ]]; then
      [[ -z $reply ]] || die "The host sets the memory share for project shells."
      return 0
    fi
    if [[ -z $reply ]]; then
      info "Memory:  builds hold $(share_shown) together, the rest goes to swap  ''${C_DIM}(--memory 12G gives them more this time)''${C_RESET}"
      return 0
    fi
    if [[ ''${reply,,} == none ]]; then
      size=max
      info "Memory:  builds take all the RAM they need while this runs (--memory none), and swap"
    else
      bytes="$(to_bytes "$reply")"
      if [[ -z $bytes ]] || (( bytes < 512 * 1024 ** 2 )); then
        die "Not a memory size: $reply (like 12G, 8192M, 75%, or none)"
      fi
      size="$bytes"
      info "Memory:  builds hold $reply of RAM together while this runs, the rest goes to swap"
    fi
    MEMORY_MAX="$reply"
    dir="$(memory_dir)"
    if mkdir -p "$dir" 2>/dev/null && printf '%s\n' "$size" > "$dir/$$" 2>/dev/null; then memory_share; fi
    return 0
  }

  # memory_share  -> the builds' share (the slice's MemoryHigh) made what it
  # should be now: the largest --memory of the pmc runs still going (none is
  # the largest), else the one from the settings. The files of runs that are
  # gone are removed here, so a run that was killed gives its share back.
  memory_share() {
    local dir f pid size want="" now
    dir="$(memory_dir)"
    for f in "$dir"/*; do
      [[ -f $f ]] || continue
      pid="''${f##*/}"
      if ! kill -0 "$pid" 2>/dev/null; then rm -f "$f"; continue; fi
      size="$(cat "$f" 2>/dev/null)" || continue
      [[ $size == max || $size =~ ^[0-9]+$ ]] || continue
      case "$want:$size" in
        max:*) ;;
        *:max) want=max ;;
        :*) want="$size" ;;
        *) if (( size > want )); then want="$size"; fi ;;
      esac
    done
    if [[ -z $want ]]; then want="$(to_bytes "''${PMC_BUILD_MEMORY:-25%}")"; fi
    if [[ $want == max ]]; then want=18446744073709551615; fi
    [[ -n $want ]] || return 0
    now="$(busctl --user get-property org.freedesktop.systemd1 /org/freedesktop/systemd1/unit/pmc_2eslice \
             org.freedesktop.systemd1.Slice MemoryHigh 2>/dev/null)" || return 0
    now="''${now#t }"
    if [[ $now == "$want" ]]; then return 0; fi
    # Within 2% is the same share: systemd works out a percent of RAM its own way.
    if [[ $now =~ ^[0-9]+$ && $now != 18446744073709551615 && $want != 18446744073709551615 ]] \
       && (( (now > want ? now - want : want - now) <= want / 50 )); then
      return 0
    fi
    systemd_user SetUnitProperties 'sba(sv)' "$PMC_SLICE" true 1 MemoryHigh t "$want" || true
  }

  # memory_release  -> this run's --memory given back, when it had one (at
  # pmc's end)
  memory_release() {
    local f
    f="$(memory_dir)/$$"
    if [[ -f $f ]]; then
      rm -f "$f"
      memory_share
    fi
    return 0
  }

  # outside_daemons  -> this user's Gradle and Kotlin daemons outside
  # pmc.slice, and what they started (workers, test JVMs, aapt2): their PIDs,
  # one a line. A daemon is a java process whose main class is the daemon's,
  # one argument of its own: not any program that only names it (a grep, a
  # shell whose command mentions it), whose children would go with it. Only
  # the ones under the systemd user manager, the only ones it can move.
  outside_daemons() {
    local pid cg
    while IFS= read -r pid; do
      cg="$(cat "/proc/$pid/cgroup" 2>/dev/null)" || continue
      if [[ $cg == */user@*.service/* && $cg != */"$PMC_SLICE"/* ]]; then printf '%s\n' "$pid"; fi
    done < <(ps -u "$UID" -o pid=,ppid=,comm=,args= 2>/dev/null | awk '
      { ppid[$1] = $2 }
      $3 == "java" {
        for (i = 5; i <= NF; i++)
          if ($i == "org.gradle.launcher.daemon.bootstrap.GradleDaemon" || $i == "org.jetbrains.kotlin.daemon.KotlinCompileDaemon") {
            take[$1] = 1
            break
          }
      }
      END {
        do {
          more = 0
          for (p in ppid) if (!(p in take) && (ppid[p] in take)) { take[p] = 1; more = 1 }
        } while (more)
        for (p in take) print p
      }')
  }

  # daemons_in  -> outside_daemons moved into pmc.slice, in a scope of their own
  daemons_in() {
    local -a pids=()
    mapfile -t pids < <(outside_daemons)
    if (( ''${#pids[@]} == 0 )); then return 0; fi
    if systemd_user StartTransientUnit 'ssa(sv)a(sa(sv))' "pmc-daemons-$BASHPID-$RANDOM.scope" fail 4 \
         PIDs au "''${#pids[@]}" "''${pids[@]}" Slice s "$PMC_SLICE" \
         MemorySwapMax t 18446744073709551615 CollectMode s inactive-or-failed 0; then
      info "''${C_DIM}Moved Gradle and Kotlin daemons started outside pmc in among the builds (''${#pids[@]} processes)''${C_RESET}"
    fi
    return 0
  }

  shell_system_kind() {
    in_list "$1" apk aab android ios nixos nixup system device
  }

  # pmc knows the kind for its own builds. For limited and project scripts,
  # check the program and arguments. OpenShell controls actual device access.
  shell_system_build() {
    local program="$1" tool="''${1##*/}" arg
    shift
    case "$tool" in
      env | run_tool | command)
        while [[ ''${1:-} == *=* || ''${1:-} == -- || ''${1:-} == -i ]]; do shift; done
        (( $# )) && shell_system_build "$@"
        return ;;
      bash | sh | python | python3 | python3.*)
        # Project scripts can also be started with their interpreter.
        if (( $# )) && [[ $1 != -* ]]; then shell_system_build "$@"; return; fi ;;
      sudo | doas | switch-to-configuration | nixos-install | install_apk) return 0 ;;
      nixos-rebuild | nixos-rebuild-ng | nixup-rebuild | nixup-rebuild.sh)
        ! in_list "''${1:-}" -h --help --version dry-build
        return ;;
      matrix-system-* | *-matrix-system-*) in_list "''${1:-}" build switch clean; return ;;
      matrix) in_list "''${1:-}" build update security-update switch clean --on-host; return ;;
      home-manager) [[ ''${1:-} == switch ]]; return ;;
      eval-hosts.sh) [[ ''${1:-} == --build ]]; return ;;
      install.sh)
        # The Matrix installer switches the system unless asked for a check.
        [[ -d $(dirname "$program")/../matrix/system/matrix ]] || return 1
        if in_list --check "$@" || in_list --help "$@" || in_list -h "$@"; then return 1; fi
        return 0 ;;
      nix | nix-build)
        # Evaluating even a complete system is a local check. Building a
        # system target or running its switch program requires the grant.
        if [[ $tool == nix-build || ''${1:-} == build ]] && in_list --dry-run "$@"; then return 1; fi
        for arg in "$@"; do
          case "$arg" in
            eval | flake) return 1 ;;
            *#nixosConfigurations.* | *#nixupConfigurations.* | *#homeConfigurations.* | \
              *#nixup-rebuild | *#nixos-rebuild | *system.build.toplevel | '<nixpkgs/nixos>') return 0 ;;
          esac
        done ;;
      adb | bundletool | fastboot)
        for arg in "$@"; do
          case "$arg" in install | install-* | uninstall | sideload | flash | flashall | update) return 0 ;; esac
        done ;;
      gradle | gradlew | run_gradle | mach)
        for arg in "$@"; do
          case "''${arg##*:}" in
            installDist) ;;
            install* | uninstall* | connected* | assemble*Debug | assemble*Release | \
              bundle*Debug | bundle*Release) return 0 ;;
            build | assemble | bundle) if android_gradle "$PWD"; then return 0; fi ;;
          esac
        done ;;
      flutter | run_flutter)
        case "''${1:-}:''${2:-}" in run:* | install:* | build:apk | build:appbundle | build:ios) return 0 ;; esac ;;
      build-* | run-* | publish-*)
        local step="''${tool#*-}"
        shell_system_kind "''${step%%[-.]*}"
        return ;;
    esac
    return 1
  }

  # Calls without a command are managed operations identified by pmc itself.
  # Local work can stay in the container without a host build service.
  # When enabled, the host identifies this helper's parent from the socket.
  # No command, environment or process number goes to the host.
  shell_build_scope() {
    local error
    if [[ ''${PROJECT_BUILDS:-} != 1 ]]; then
      error="Device and system builds are off. On the host, run pm shell config builds on, then pm shell stop and reopen."
    elif in_builds; then
      return 0
    elif "$PMC_SHELL_PYTHON" -I -c '
  import socket, sys
  with socket.socket(socket.AF_UNIX) as client:
      client.settimeout(8)
      try:
          client.connect("/sandbox/.pmc-builds/scope.sock")
          sys.exit(0 if client.recv(1) == b"1" else 1)
      except OSError:
          sys.exit(1)
  '; then
      in_builds || die "Could not verify pmc.slice. The build was stopped."
      info "Memory:  this build shares pmc.slice on the host."
      return 0
    else
      error="The host could not put pmc in pmc.slice. Stop and reopen the project shell on the host."
    fi
    if (( ! $# )) || shell_system_build "$@"; then die "$error"; fi
    if [[ ''${PROJECT_BUILDS:-} == 1 ]]; then
      caution "Host build group unavailable. Running locally in the project shell."
    fi
  }

  # memory_scope  -> this shell, and everything it starts from now on, among
  # the builds: in pmc.slice, in a scope of its own (nothing to do when it is
  # there already), with the daemons started outside moved in and the builds'
  # share set (memory_share). Project shells use the helper with builds on.
  # An ordinary host login without systemd warns once and continues.
  memory_scope() {
    local i
    if [[ -n $PMC_SHELL_PYTHON ]]; then
      memory_limit
      shell_build_scope "$@"
      return 0
    fi
    if ! in_builds; then
      if systemd_user StartTransientUnit 'ssa(sv)a(sa(sv))' "pmc-build-$BASHPID.scope" fail 4 \
           PIDs au 1 "$BASHPID" Slice s "$PMC_SLICE" MemorySwapMax t 18446744073709551615 \
           CollectMode s inactive-or-failed 0; then
        # The move is a job systemd runs: done once this shell's cgroup says so.
        for i in {1..50}; do
          if in_builds; then break; fi
          sleep 0.1
        done
      fi
      if ! in_builds; then
        if [[ -z ''${PMC_OUTSIDE_SAID:-} ]]; then
          caution "No systemd user session here (a sandbox?): this runs in RAM like any program, not among the builds on swap."
          export PMC_OUTSIDE_SAID=1
        fi
        return 0
      fi
    fi
    daemons_in
    memory_share
    return 0
  }

  # memory_stopped <status>  -> the status again, after saying where a kill
  # signal came from: never from the builds' share, which only slows them down
  memory_stopped() {
    if [[ $1 == 137 || $1 == 143 ]]; then
      caution "It was stopped (signal $(( $1 - 128 ))) from outside: by hand, or by earlyoom when RAM and swap both ran out."
    fi
    return "$1"
  }

  # limited <command> [argument]...  -> the command, or one of pmc's
  # functions, among the builds (memory_scope): in their share of RAM, the
  # rest on swap
  limited() {
    memory_limit
    ( memory_scope "$@"; "$@" ) || memory_stopped "$?"
  }

  # ---------------------------------------------------------------- finding the project

  PROJECT_TYPE=""   # flutter | mach | android
  PROJECT_KIND=""   # how it is shown
  BRANCH_NAME=""

  is_flutter_root() { [[ -f $1/pubspec.yaml && -d $1/android ]] && grep -q 'flutter' "$1/pubspec.yaml"; }
  is_android_root() { [[ -f $1/gradlew || -f $1/settings.gradle || -f $1/settings.gradle.kts ]]; }
  # A Mozilla source tree (Firefox, Fenix, Focus): Gradle, run through mach.
  is_mach_root() { [[ -x $1/mach && -d $1/mobile/android ]] && is_android_root "$1"; }

  # If we are inside <projects>/<name>/..., prints <projects>/<name>. The same
  # root `pm clone` makes projects in.
  projects_root() {
    local dir="$PWD"
    while [[ $dir != / && $dir != "$HOME" ]]; do
      if [[ $(dirname "$dir") == "$PMC_PROJECTS_ROOT" ]]; then
        printf '%s\n' "$dir"
        return 0
      fi
      dir="$(dirname "$dir")"
    done
    return 0
  }

  # project_above <start> <stop>  -> the outermost project folder at or above
  # <start> (not above <stop>): a Gradle build inside another one (an included
  # build, Fenix inside the Firefox tree) is part of the one around it, and a
  # Flutter project wins over its own android/ folder.
  project_above() {
    local dir="$1" stop="$2" found=""
    while true; do
      if is_flutter_root "$dir" || is_android_root "$dir"; then found="$dir"; fi
      if [[ $dir == "$stop" || $dir == / ]]; then break; fi
      dir="$(dirname "$dir")"
    done
    if [[ -n $found ]]; then printf '%s\n' "$found"; fi
    return 0
  }

  # projects_below <dir>  -> the project folders inside <dir>, a few levels
  # deep; one inside another is part of it, so only the outer one is listed
  projects_below() {
    local dir up
    local -a found=()
    local -A listed=()
    mapfile -t found < <(
      { find "$1" -maxdepth 4 \
             \( -name .git -o -name build -o -name builds -o -name .gradle -o -name .dart_tool \
                -o -name node_modules -o -name secrets -o -name 'referanced-repo*' \
                -o -name 'obj-*' -o -name 'objdir*' \) -prune \
             -o \( -name pubspec.yaml -o -name gradlew -o -name 'settings.gradle*' \) -printf '%h\n' \
             2>/dev/null || true; } | LC_ALL=C sort -u)
    for dir in "''${found[@]}"; do
      if ! { is_flutter_root "$dir" || is_android_root "$dir"; }; then continue; fi
      # Sorted, so an outer folder is listed before the ones inside it.
      up="$dir"
      while [[ $up != "$1" && $up != / ]]; do
        up="$(dirname "$up")"
        if [[ -n ''${listed[$up]:-} ]]; then continue 2; fi
      done
      listed[$dir]=1
      printf '%s\n' "$dir"
    done
  }

  # pick_project_in <dir>  -> <dir> when it is a project, else the project
  # inside it (asks if there are several, and for a path if there is none)
  pick_project_in() {
    local dir
    local -a found=()
    if is_flutter_root "$1" || is_android_root "$1"; then
      printf '%s\n' "$1"
      return 0
    fi
    mapfile -t found < <(projects_below "$1")
    if (( ''${#found[@]} )); then
      choose "Which project?" "''${found[@]}" || exit 1
      return 0
    fi
    caution "No Flutter or Android project found in $1"
    dir="$(ask "The app's project folder")"
    [[ -n $dir ]] || die "No project to work on."
    dir="$(full_path "$dir")"
    [[ -d $dir ]] || die "Not a folder: $dir"
    pick_project_in "$dir"
  }

  # Moves into the project folder this command works on:
  #   <projects>/<name>/branches*/<b>/...  the project in that branch folder
  #   anywhere else in <projects>/<name>/  pick a branch folder (only asks if
  #                                        there are several)
  #   outside <projects>                   the project at or above this folder,
  #                                        within its git repository
  enter_project() {
    local root dir="" branch_dir="" d stop
    local -a branches=()
    root="$(projects_root)"
    if [[ -n $root ]]; then
      # Every branches* group: branches, branches-web, branches-mobile, ...
      for d in "$root"/branches*/*/; do
        if [[ -d $d ]]; then branches+=("''${d%/}"); fi
      done
    fi

    if (( ''${#branches[@]} )); then
      for d in "''${branches[@]}"; do
        if [[ $PWD == "$d" || $PWD == "$d"/* ]]; then branch_dir="$d"; break; fi
      done
      # A branch folder answered beforehand (PMC_ANSWER_BRANCH) wins over the
      # one pmc runs in.
      if [[ -z $branch_dir || -n ''${PMC_ANSWER_BRANCH:-} ]]; then
        branch_dir="$(pick_branch "$root" "''${branches[@]}")" || exit 1
      fi
      if [[ $PWD == "$branch_dir" || $PWD == "$branch_dir"/* ]]; then
        dir="$(project_above "$PWD" "$branch_dir")"
      fi
      [[ -n $dir ]] || dir="$(pick_project_in "$branch_dir")"
      BRANCH_DIR="$branch_dir"
      # A build sent from another machine: main, switched to its branch.
      BRANCH_NAME="''${PMC_BRANCH_NAME:-$(basename "$branch_dir")}"
    else
      stop="$(git rev-parse --show-toplevel 2>/dev/null || true)"
      dir="$(project_above "$PWD" "''${stop:-''${root:-/}}")"
      [[ -n $dir ]] || dir="$(pick_project_in "''${root:-$PWD}")"
    fi
    cd "$dir"
  }

  # enter_project, then tell what kind of project it is
  open_project() {
    enter_project
    if is_flutter_root .; then
      PROJECT_TYPE=flutter
      PROJECT_KIND=Flutter
    elif is_mach_root .; then
      PROJECT_TYPE=mach
      PROJECT_KIND="Mozilla source tree (Gradle through mach)"
    elif is_android_root .; then
      PROJECT_TYPE=android
      PROJECT_KIND=Gradle
      if [[ $(basename "$PWD") == android && -f ../package.json ]]; then
        if any_file ../capacitor.config.*; then
          PROJECT_KIND="Capacitor (its android folder)"
        elif grep -q '"react-native"' ../package.json; then
          PROJECT_KIND="React Native (its android folder)"
        else
          PROJECT_KIND="Gradle, in a JavaScript project"
        fi
      fi
    else
      die "$PWD is not a Flutter or Android project."
    fi
    # A project script pmc runs: pmc has said all this already.
    if [[ ''${PMC_PROJECT_SHOWN:-} == "$PWD" ]]; then return 0; fi
    if [[ -n $BRANCH_NAME ]]; then info "Branch:  $C_BOLD$BRANCH_NAME$C_RESET"; fi
    info "Project: $PWD"
    info "Type:    $C_BOLD$PROJECT_KIND$C_RESET"
  }

  # default_output_dir [fallback]  -> <projects>/<name>/builds, else the
  # fallback, else ./builds
  default_output_dir() {
    local root
    root="$(projects_root)"
    if [[ -n $root ]]; then printf '%s\n' "$root/builds"; else printf '%s\n' "''${1:-$PWD/builds}"; fi
  }

  # signed_path <file> <suffix>  -> where the signed copy of <file> is saved
  signed_path() {
    local file="$1" suffix="$2" dir base ext
    dir="''${OUTPUT:-$(default_output_dir "$(dirname "$file")")}"
    mkdir -p "$dir"
    base="$(basename "$file")"; ext="''${base##*.}"; base="''${base%.*}"
    base="''${base%-unsigned}"; base="''${base%-signed}"
    printf '%s\n' "$dir/$base$suffix.$ext"
  }

  # ---------------------------------------------------------------- remembered answers
  #
  # One object per project in PMC_STATE, under <projects>/<name> (or the
  # project folder outside the projects root): module, flavor, versionName,
  # versionCode.

  state_key() {
    local root
    root="$(projects_root)"
    printf '%s\n' "''${root:-$PWD}"
  }

  # state_get <field>  -> what was kept, or nothing
  state_get() {
    if [[ ! -s $PMC_STATE ]]; then return 0; fi
    # shellcheck disable=SC2016 # $k and $f are jq's
    jq -r --arg k "$(state_key)" --arg f "$1" '.[$k][$f] // empty' "$PMC_STATE" 2>/dev/null || true
  }

  # state_edit <jq filter> [jq arguments]  -> PMC_STATE rewritten through it,
  # with $k set to this project's key
  state_edit() {
    local filter="$1" key tmp
    shift
    key="$(state_key)"
    ensure_json "$PMC_STATE" '{}' 0600 || return 0
    tmp="$(mktemp "$PMC_STATE.XXXXXX")"
    if jq --arg k "$key" "$@" "$filter" "$PMC_STATE" > "$tmp"; then
      mv -f "$tmp" "$PMC_STATE"
    else
      rm -f "$tmp"
    fi
  }

  # state_set <field> <value>
  # shellcheck disable=SC2016 # $k, $f and $v are jq's
  state_set() {
    state_edit '.[$k][$f] = $v' --arg f "$1" --arg v "$2"
    remote_note state "$1" "$2"
  }

  # kept_code <version name>  -> the version code given to that version, kept
  # the moment it was given: a release that stopped half-way (tagged, then the
  # key or the build failed) goes on with the same code
  kept_code() {
    if [[ ! -s $PMC_STATE ]]; then return 0; fi
    # shellcheck disable=SC2016 # $k and $n are jq's
    jq -r --arg k "$(state_key)" --arg n "$1" '.[$k].codes[$n] // empty' "$PMC_STATE" 2>/dev/null || true
  }

  # keep_code <version name> <code>
  # shellcheck disable=SC2016 # $k, $n and $c are jq's
  keep_code() {
    if [[ -z $1 || -z $2 ]]; then return 0; fi
    state_edit '.[$k].codes[$n] = $c' --arg n "$1" --arg c "$2"
    remote_note code "$1" "$2"
  }

  # ---------------------------------------------------------------- the app module and flavor

  APP_MODULE=""       # the Gradle path of the app: ":app", ":fenix"; empty = every app
  APP_MODULE_DIR=""   # its folder, relative to the project
  FLAVOR=""           # the product flavor built; empty = all of them, or none
  FLUTTER_ARGS=()
  APP_PICKED=0

  settings_file() {
    local f
    for f in settings.gradle.kts settings.gradle; do
      if [[ -f $f ]]; then printf '%s\n' "$f"; return 0; fi
    done
    return 0
  }

  # build_file <folder>  -> its build.gradle.kts or build.gradle
  build_file() {
    local f
    for f in "$1/build.gradle.kts" "$1/build.gradle"; do
      if [[ -f $f ]]; then printf '%s\n' "''${f#./}"; return 0; fi
    done
    return 0
  }

  # is_app_module <folder>  -> success when its build file makes an app: it
  # applies com.android.application under any of its names (an id, an alias
  # from the version catalog, a convention plugin), and not with apply false
  is_app_module() {
    local f
    f="$(build_file "$1")"
    [[ -n $f ]] || return 1
    awk 'tolower($0) ~ /^[^\/]*android[._-]?application/ && $0 !~ /apply[[:space:]]+false/ { found = 1 }
         END { exit !found }' "$f"
  }

  # gradle_modules  -> "<path><SEP><folder>" for each project the settings file
  # includes: ":app<SEP>app", ":fenix<SEP>mobile/android/fenix/app"
  gradle_modules() {
    local settings name dir
    local -a names=()
    settings="$(settings_file)"
    if [[ -z $settings ]]; then return 0; fi
    # Every quoted ":name" outside comments (include ':a', ':b' and
    # include(":a")), and the names on include lines written without a colon.
    mapfile -t names < <(
      {
        grep -vE '^[[:space:]]*(//|/?\*)' "$settings" | grep -oE "[\"']:[A-Za-z0-9_.:-]+[\"']" || true
        grep -E '^[[:space:]]*include[[:space:](]' "$settings" | grep -oE "[\"'][A-Za-z0-9_.-]+[\"']" \
          | sed "s/^[\"']/&:/" || true
      } | tr -d "\"'" | awk '!seen[$0]++')
    for name in "''${names[@]}"; do
      # project(':fenix').projectDir = new File("''${topsrcdir}/mobile/android/fenix/app")
      dir="$(grep -E "project\([[:space:]]*[\"']''${name}[\"'][[:space:]]*\)\.projectDir" "$settings" \
             | sed -nE "1s/.*[\"']([^\"']+)[\"'][^\"']*\$/\\1/p" || true)"
      if [[ -n $dir ]]; then
        dir="$(sed -E 's#^\$\{[^}]*\}/?##; s#^\$[A-Za-z_][A-Za-z0-9_.]*/?##' <<< "$dir")"
        if [[ $dir == /* ]]; then dir="$(realpath -m --relative-to="$PWD" "$dir")"; fi
      else
        dir="''${name#:}"
        dir="''${dir//://}"
      fi
      dir="''${dir%/}"
      printf '%s%s%s\n' "$name" "$SEP" "''${dir:-.}"
    done
  }

  # app_modules  -> "<path><SEP><folder>" of the apps in this build, the
  # likely ones first: samples, examples, tests and benchmarks go last
  app_modules() {
    local line path dir later='(sample|example|test|benchmark|demo|lint)'
    local -a first=() last=()
    while IFS= read -r line; do
      path="''${line%%"$SEP"*}"
      dir="''${line#*"$SEP"}"
      if ! is_app_module "$dir"; then continue; fi
      if [[ ''${path,,} =~ $later ]]; then last+=("$line"); else first+=("$line"); fi
    done < <(gradle_modules)
    # Settings that work their projects out in code: the folders themselves.
    if (( ''${#first[@]} + ''${#last[@]} == 0 )); then
      while IFS= read -r dir; do
        dir="''${dir#./}"
        if ! is_app_module "$dir"; then continue; fi
        first+=(":''${dir//\//:}$SEP$dir")
      done < <(find . -mindepth 2 -maxdepth 4 \
                 \( -name .git -o -name build -o -name .gradle -o -name node_modules \
                    -o -name 'obj-*' -o -name 'objdir*' \) -prune \
                 -o \( -name build.gradle -o -name build.gradle.kts \) -printf '%h\n' 2>/dev/null | sort -u)
    fi
    if (( ''${#first[@]} )); then printf '%s\n' "''${first[@]}"; fi
    if (( ''${#last[@]} )); then printf '%s\n' "''${last[@]}"; fi
    return 0
  }

  # pick_module  -> APP_MODULE and APP_MODULE_DIR: the only app of the build,
  # the one --module names, the one picked last time, or a choice (kept for
  # next time)
  pick_module() {
    local line wanted saved n=0 note=""
    local -a mods=() paths=() labels=()
    APP_MODULE=""
    APP_MODULE_DIR=""
    if [[ $PROJECT_TYPE == flutter ]]; then
      APP_MODULE_DIR="android/app"
      return 0
    fi
    mapfile -t mods < <(app_modules)
    if (( ''${#mods[@]} == 0 )); then
      if is_app_module .; then APP_MODULE_DIR="."; fi
      return 0
    fi
    for line in "''${mods[@]}"; do
      paths+=("''${line%%"$SEP"*}")
      labels+=("''${line%%"$SEP"*}  $C_DIM''${line#*"$SEP"}$C_RESET")
    done

    wanted="$MODULE"
    if [[ -n $wanted && $wanted != :* ]]; then wanted=":$wanted"; fi
    saved="$(state_get module)"
    if [[ -n $wanted ]]; then
      n="$(list_index "$wanted" "''${paths[@]}")"
      (( n > 0 )) || die "No app $wanted in this build. Its apps: ''${paths[*]}"
      if (( ''${#mods[@]} > 1 )); then
        state_set module "$wanted"
        note="kept for next time"
      fi
    elif (( ''${#mods[@]} == 1 )); then
      n=1
    elif [[ -n $saved ]] && n="$(list_index "$saved" "''${paths[@]}")" && (( n > 0 )); then
      note="as last time; --module picks another"
    else
      info "This build has ''${#mods[@]} apps:"
      [[ -z $BUILD_PUBLISH ]] || die "Select an app with --module: ''${paths[*]}"
      n="$(choose_n "Which app?" "''${labels[@]}")"
      state_set module "''${paths[n - 1]}"
      note="kept for next time; --module picks another"
    fi
    APP_MODULE="''${paths[n - 1]}"
    line="''${mods[n - 1]}"
    APP_MODULE_DIR="''${line#*"$SEP"}"
    info "App:     $C_BOLD$APP_MODULE$C_RESET  $C_DIM$APP_MODULE_DIR''${note:+ — $note}$C_RESET"
  }

  # module_flavors <build file>  -> the product flavors it declares, when
  # they are of one dimension (with more, their combinations are the flavors:
  # every one is built, or --flavor names one)
  module_flavors() {
    local file="$1" dims
    dims="$(grep -E '^[[:space:]]*flavorDimensions' "$file" 2>/dev/null | grep -oE "[\"'][^\"']+[\"']" | wc -l || true)"
    if (( dims > 1 )); then return 0; fi
    # The names one level inside productFlavors { }: play { or create("play") {
    awk '
      { line = $0; sub(/\/\/.*/, "", line) }
      !inside && line ~ /productFlavors[[:space:]]*([{].*)?$/ {
        inside = 1; depth = 0; opened = 0
        line = substr(line, index(line, "productFlavors") + 14)
      }
      inside {
        if (depth == 1) {
          if (match(line, /^[[:space:]]*(create|register|maybeCreate)[[:space:]]*\([[:space:]]*"[A-Za-z0-9_]+"/)) {
            name = substr(line, RSTART, RLENGTH); sub(/^[^"]*"/, "", name); sub(/"$/, "", name); print name
          } else if (match(line, /^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*[{]/)) {
            name = substr(line, RSTART, RLENGTH); gsub(/[[:space:]{]/, "", name)
            if (name !~ /^(all|each|forEach|configureEach|matching|if|else|dimension)$/) print name
          }
        }
        opens = gsub(/[{]/, "{", line); closes = gsub(/[}]/, "}", line)
        depth += opens - closes
        if (opens > 0) opened = 1
        if (opened && depth <= 0) inside = 0
      }' "$file"
  }

  # pick_flavor  -> FLAVOR: the one --flavor names, the one picked last time,
  # or a choice among the app's flavors (all of them is one; not for Flutter)
  pick_flavor() {
    local build saved note=""
    local -a flavors=() options=()
    FLAVOR=""
    FLUTTER_ARGS=()
    build="$(build_file "''${APP_MODULE_DIR:-app}")"
    if [[ -n $build ]]; then mapfile -t flavors < <(module_flavors "$build"); fi
    if [[ -n $FLAVOR_OPT ]]; then
      FLAVOR="$FLAVOR_OPT"
      state_set flavor "$FLAVOR"
      note="kept for next time"
    elif (( ''${#flavors[@]} > 1 )); then
      saved="$(state_get flavor)"
      if [[ $saved == all && $PROJECT_TYPE != flutter ]] || in_list "$saved" "''${flavors[@]}"; then
        FLAVOR="$saved"
        note="as last time; --flavor picks another"
      else
        options=("''${flavors[@]}")
        if [[ $PROJECT_TYPE != flutter ]]; then options+=(all); fi
        info "The app comes in flavors: ''${flavors[*]}"
        [[ -z $BUILD_PUBLISH ]] || die "Select a flavor with --flavor: ''${options[*]}"
        FLAVOR="$(choose "Which flavor?" "''${options[@]}")"
        state_set flavor "$FLAVOR"
        note="kept for next time; --flavor picks another"
      fi
    fi
    if [[ -n $FLAVOR ]]; then info "Flavor:  $C_BOLD$FLAVOR$C_RESET  $C_DIM''${note}$C_RESET"; fi
    if [[ $FLAVOR == all ]]; then FLAVOR=""; fi
    if [[ -n $FLAVOR && $PROJECT_TYPE == flutter ]]; then FLUTTER_ARGS=(--flavor "$FLAVOR"); fi
    return 0
  }

  # pick_app  -> the app module and its flavor, once a run
  pick_app() {
    if (( APP_PICKED )); then return 0; fi
    APP_PICKED=1
    pick_module
    pick_flavor
  }

  # gradle_task <assemble|bundle> <debug|release>  -> :fenix:assembleRelease,
  # :app:bundleFdroidRelease, or assembleDebug (no module: every app)
  gradle_task() {
    local task="$1''${FLAVOR^}''${2^}"
    if [[ -n $APP_MODULE ]]; then task="$APP_MODULE:$task"; fi
    printf '%s\n' "$task"
  }

  # ---------------------------------------------------------------- what a build needs first

  OBJDIR=""   # a Mozilla tree's object folder (MOZ_OBJDIR in its mozconfig)

  # mach_mozconfig  -> the mozconfig of this Mozilla tree, if it has one
  mach_mozconfig() {
    local f
    for f in "''${MOZCONFIG:-}" mozconfig .mozconfig; do
      if [[ -n $f && -f $f ]]; then printf '%s\n' "$f"; return 0; fi
    done
    return 0
  }

  # mach_objdir  -> the object folder of this Mozilla tree
  mach_objdir() {
    local mozconfig dir=""
    mozconfig="$(mach_mozconfig)"
    if [[ -n $mozconfig ]]; then
      dir="$(sed -nE 's/^[[:space:]]*mk_add_options[[:space:]]+MOZ_OBJDIR[[:space:]]*=[[:space:]]*//p' "$mozconfig" \
             | tail -n 1 | tr -d "\"'")"
      dir="''${dir//@TOPSRCDIR@/$PWD}"
    fi
    if [[ -z $dir ]]; then
      # mach's own default, obj-<target>: the newest one there is
      dir="$(find . -maxdepth 1 -type d -name 'obj-*' -printf '%T@ %f\n' 2>/dev/null | sort -rn | sed -n '1s/^[^ ]* //p')"
    fi
    printf '%s\n' "''${dir:-obj}"
  }

  # mach_abi  -> the ABI Gecko is built for in this tree (arm64-v8a)
  mach_abi() {
    jq -r '.substs.ANDROID_CPU_ARCH // empty' "$OBJDIR/config.status.json" 2>/dev/null || true
  }

  # Gradle builds the app of a Mozilla tree around a Gecko that `./mach build`
  # makes first (an artifact build downloads it). Built: configured, its
  # dist/bin in place, and the mozconfig no newer than the configuration.
  mach_prepare() {
    local mozconfig config
    OBJDIR="$(mach_objdir)"
    config="$OBJDIR/config.status.json"
    mozconfig="$(mach_mozconfig)"
    if [[ -f $config && -e $OBJDIR/dist/bin/application.ini ]] && ! [[ -n $mozconfig && $mozconfig -nt $config ]]; then
      ok "Gecko is built  $C_DIM($OBJDIR)$C_RESET"
      return 0
    fi
    if [[ -f $config && -n $mozconfig && $mozconfig -nt $config ]]; then
      caution "$mozconfig changed after Gecko was built in $OBJDIR."
    else
      caution "Gecko is not built in this tree yet ($OBJDIR)."
    fi
    [[ -n $BUILD_PUBLISH ]] || confirm "Run ./mach build first? (an artifact build takes a few minutes)" y \
      || die "Cancelled. The app needs Gecko built first: ./mach build"
    step "Building Gecko (./mach build)"
    limited ./mach build || die "./mach build failed."
    OBJDIR="$(mach_objdir)"
  }

  # React Native and Capacitor: the JavaScript side a build of android/ needs.
  js_prepare() {
    local pm=npm
    if [[ $(basename "$PWD") != android || ! -f ../package.json ]]; then return 0; fi
    if [[ -f ../yarn.lock ]]; then pm=yarn
    elif [[ -f ../pnpm-lock.yaml ]]; then pm=pnpm
    elif any_file ../bun.lock ../bun.lockb; then pm=bun
    fi
    if [[ ! -d ../node_modules ]]; then
      caution "The JavaScript packages are not installed (no node_modules)."
      if [[ -n $BUILD_PUBLISH ]] || confirm "Run $pm install in $(dirname "$PWD")?" y; then
        need "$pm"
        (cd .. && "$pm" install) || die "$pm install failed."
      fi
    fi
    if any_file ../capacitor.config.*; then
      if [[ -n $BUILD_PUBLISH ]] || confirm "Build the web app and copy it into android/ first ($pm run build, npx cap sync android)?" y; then
        need npx
        if jq -e '.scripts.build' ../package.json >/dev/null 2>&1; then
          (cd .. && "$pm" run build) || die "Building the web app failed."
        fi
        (cd .. && npx cap sync android) || die "npx cap sync android failed."
      fi
    fi
  }

  # prepare_tools  -> what a project type needs before Gradle runs
  prepare_tools() {
    case "$PROJECT_TYPE" in
      mach) mach_prepare ;;
      android) js_prepare ;;
    esac
  }

  # ---------------------------------------------------------------- build outputs

  # output_roots  -> where this app's build outputs can be
  output_roots() {
    case "$PROJECT_TYPE" in
      flutter) echo build ;;
      mach) printf '%s\n' "$OBJDIR/gradle/build/''${APP_MODULE_DIR#.}" ;;
      *)
        if [[ -n $APP_MODULE_DIR && $APP_MODULE_DIR != . ]]; then
          printf '%s\n' "$APP_MODULE_DIR/build"
        else
          echo .
        fi ;;
    esac
  }

  # find_outputs <find tests...>  -> the files under the output roots that
  # pass the tests, or anywhere in the project when there are none there
  find_outputs() {
    local -a roots=() found=()
    mapfile -t roots < <(output_roots)
    mapfile -t found < <(find "''${roots[@]}" \( -name .git -o -name node_modules -o -name .gradle \
                                 -o -name intermediates -o -name tmp \) -prune -o "$@" -print 2>/dev/null || true)
    if (( ''${#found[@]} == 0 )) && [[ ''${roots[*]} != . ]]; then
      mapfile -t found < <(find . \( -name .git -o -name node_modules -o -name .gradle \
                                 -o -name intermediates -o -name tmp \) -prune -o "$@" -print 2>/dev/null || true)
    fi
    if (( ''${#found[@]} )); then printf '%s\n' "''${found[@]}"; fi
    return 0
  }

  # variant_matches <variant> <debug|release>  -> success for that build type
  # (and the flavor built, when one is): release, fdroidRelease
  variant_matches() {
    local v="''${1,,}"
    [[ $v == *"$2" ]] || return 1
    [[ -z $FLAVOR || $v == "''${FLAVOR,,}$2" ]]
  }

  # abi_in_name <file>  -> the ABI its name carries, if any
  abi_in_name() {
    grep -oE 'arm64-v8a|armeabi-v7a|x86_64|x86' <<< "$(basename "$1")" | sed -n 1p || true
  }

  # apk_outputs <debug|release>  -> the APKs of that build type, one line
  # each: "<path><SEP><abi><SEP><variant>". Read from the output-metadata.json
  # Gradle writes next to them (ABI splits and flavors included): the ones
  # this run made, or, when it made none because nothing changed, the ones
  # there are.
  apk_outputs() {
    local type="$1" meta variant apk
    local -a metas=() fresh=() older=()
    mapfile -t metas < <(find_outputs -path '*/outputs/apk/*' -name output-metadata.json)
    for meta in "''${metas[@]}"; do
      variant="$(jq -r '.variantName // empty' "$meta" 2>/dev/null || true)"
      if ! variant_matches "$variant" "$type"; then continue; fi
      if [[ $meta -nt $MARKER ]]; then fresh+=("$meta"); else older+=("$meta"); fi
    done
    if (( ''${#fresh[@]} )); then older=("''${fresh[@]}"); fi
    for meta in "''${older[@]}"; do
      # shellcheck disable=SC2016 # $dir, $sep and $variant are jq's
      jq -r --arg dir "$(dirname "$meta")" --arg sep "$SEP" '
        .variantName as $variant
        | .elements[]?
        | [ ($dir + "/" + .outputFile),
            ([.filters[]? | select(.filterType == "ABI") | .value][0] // ""),
            $variant ]
        | join($sep)' "$meta" 2>/dev/null || true
    done | while IFS= read -r apk; do
      if [[ -n $BUILD_PUBLISH && ! ''${apk%%"$SEP"*} -nt $MARKER ]]; then continue; fi
      if [[ -f ''${apk%%"$SEP"*} ]]; then printf '%s\n' "$apk"; fi
    done
    if (( ''${#older[@]} )); then return 0; fi

    # No metadata (an old Gradle plugin, Flutter's own copies): the APK files.
    find_outputs -name '*.apk' -path "*$type*" -not -path '*androidTest*' \
      | while IFS= read -r apk; do
          if [[ -n $BUILD_PUBLISH && ! $apk -nt $MARKER ]]; then continue; fi
          if [[ -z $FLAVOR || ''${apk,,} == *"''${FLAVOR,,}"* ]]; then
            printf '%s\t%s\n' "$(stat -c %Y "$apk")" "$apk"
          fi
        done | sort -rn | cut -f2- | sed -n 1p \
      | while IFS= read -r apk; do
          printf '%s%s%s%s%s\n' "$apk" "$SEP" "$(abi_in_name "$apk")" "$SEP" "$type"
        done
  }

  # app_apks <debug|release>  -> apk_outputs, without the APKs that can't run:
  # in a Mozilla tree only Gecko's own ABI has Gecko in it
  app_apks() {
    local abi="" line a
    if [[ $PROJECT_TYPE == mach ]]; then abi="$(mach_abi)"; fi
    while IFS= read -r line; do
      IFS="$SEP" read -r _ a _ <<< "$line"
      if [[ -z $abi || -z $a || $a == "$abi" ]]; then printf '%s\n' "$line"; fi
    done < <(apk_outputs "$1")
  }

  # test_apks  -> the APKs a test build keeps, testers needing no more: one
  # for each variant, the arm64 one, else the one for every ABI, else the
  # first
  test_apks() {
    local line abi variant want
    local -a lines=() kept=()
    mapfile -t lines < <(app_apks release)
    for want in arm64-v8a universal any; do
      for line in "''${lines[@]}"; do
        IFS="$SEP" read -r _ abi variant <<< "$line"
        if in_list "$variant" "''${kept[@]}"; then continue; fi
        if [[ $want == arm64-v8a && $abi != arm64-v8a ]] || [[ $want == universal && -n $abi ]]; then continue; fi
        kept+=("$variant")
        printf '%s\n' "$line"
      done
    done
  }

  # aab_outputs <debug|release>  -> the app bundles of that build type, one
  # line each: "<path><SEP><SEP><variant>"
  aab_outputs() {
    local type="$1" aab variant
    local -a found=() fresh=() older=()
    mapfile -t found < <(find_outputs -path '*/outputs/bundle/*' -name '*.aab')
    for aab in "''${found[@]}"; do
      variant="$(basename "$(dirname "$aab")")"
      if ! variant_matches "$variant" "$type"; then continue; fi
      if [[ $aab -nt $MARKER ]]; then fresh+=("$aab$SEP$SEP$variant"); else older+=("$aab$SEP$SEP$variant"); fi
    done
    if (( ''${#fresh[@]} )) || [[ -n $BUILD_PUBLISH ]]; then older=("''${fresh[@]}"); fi
    if (( ''${#older[@]} )); then printf '%s\n' "''${older[@]}"; fi
    return 0
  }

  # output_name <variant> <abi> <debug|release>  -> the name, without its
  # extension, a built file gets in builds/:
  #   release  <app>-v<version>[-<flavor>][-<abi>]
  #   debug    <app>-<branch>-debug[-<flavor>][-<abi>], or
  #            <app>-v<version>-debug[…] outside a branch folder
  output_name() {
    local variant="$1" abi="$2" type="$3" flavor="" name version
    if (( ''${#variant} > ''${#type} )); then flavor="''${variant:0:''${#variant}-''${#type}}"; fi
    # Read from the APK (read_apk_info) before naming; else the project's.
    name="$(slugify "''${APP_LABEL:-$(project_app_name)}")"
    version="''${VERSION_NAME:-''${SET_NAME:-$CUR_NAME}}"
    if [[ $type == release ]]; then
      name+="-v$version"
    elif [[ -n $BRANCH_NAME ]]; then
      name+="-$BRANCH_NAME-debug"
    else
      name+="-v$version-debug"
    fi
    if [[ -n $flavor ]]; then name+="-$flavor"; fi
    if [[ -n $abi ]]; then name+="-$abi"; fi
    printf '%s\n' "$name"
  }

  # ---------------------------------------------------------------- the version
  #
  # Where a project keeps its version, in the order pmc looks:
  #   pubspec    Flutter's pubspec.yaml: version: 2.1.0+7
  #   file       written in a file: the app's build.gradle(.kts) (versionName
  #              "2.1.0"), gradle.properties (VERSION_NAME=2.1.0), the version
  #              catalog, buildSrc — changed there
  #   property   read from a Gradle property (findProperty("versionName"),
  #              Fenix's projectProperties["versionName"]) that no file sets:
  #              given on the command line, -PversionName=2.1.0
  #   none       worked out some other way (from git, say): built as it is

  VER_SOURCE=""       # pubspec | file | property | none
  VER_NAME_FILE=""    # where the name and the code are written
  VER_CODE_FILE=""
  VER_PROP_NAME=""    # the Gradle properties a build reads them from
  VER_PROP_CODE=""
  VER_FROM=""         # where the version it has now was read
  CUR_NAME=""
  CUR_CODE=""
  SET_NAME=""         # the version this run builds, when pmc set it
  SET_CODE=""
  GRADLE_VERSION_ARGS=()
  RELEASE_FILES=()     # what pmc wrote for this release: the version, the F-Droid changelog
  VERSION_SETTLED=0
  VERSION_RAISED=0
  IS_TEST=0           # a test build: the app under a test id, for testers

  # release_file <path>  -> one of RELEASE_FILES (and, in a build sent from
  # another machine, brought back there into the branch folder)
  release_file() {
    local path="$1"
    if ! in_list "$path" "''${RELEASE_FILES[@]}"; then RELEASE_FILES+=("$path"); fi
    if [[ $path != /* ]]; then path="$PWD/$path"; fi
    remote_note release "$(realpath -ms "$path")"
  }

  # A version name or code written as a value: versionName "2.1", versionName
  # = "2.1", const val VERSION_NAME = "2.1", app-version-name = "2.1", and in a
  # .properties file VERSION_NAME=2.1. Matched without regard to case; the
  # third group is the value, the first and fourth what is around it.
  RE_GRADLE_NAME="^([[:space:]]*([A-Za-z_][A-Za-z0-9_.]*[[:space:]]+)*[A-Za-z_.-]*version[-_.]?name[[:space:]]*[=:]?[[:space:]]*[\"'])([^\"'\$]+)([\"'].*)\$"
  RE_GRADLE_CODE="^([[:space:]]*([A-Za-z_][A-Za-z0-9_.]*[[:space:]]+)*[A-Za-z_.-]*version[-_.]?code[[:space:]]*[=:]?[[:space:]]*[\"']?)([0-9]+)([^0-9].*)?\$"
  RE_PROPS_NAME="^(([[:space:]]*)[A-Za-z_.-]*version[-_.]?name[[:space:]]*[=:][[:space:]]*)([^[:space:]#]+)(.*)\$"
  RE_PROPS_CODE="^(([[:space:]]*)[A-Za-z_.-]*version[-_.]?code[[:space:]]*[=:][[:space:]]*)([0-9]+)(.*)\$"

  # version_re <file> <name|code>  -> the pattern for that file
  version_re() {
    case "$1:$2" in
      *.properties:name) printf '%s\n' "$RE_PROPS_NAME" ;;
      *.properties:code) printf '%s\n' "$RE_PROPS_CODE" ;;
      *:name) printf '%s\n' "$RE_GRADLE_NAME" ;;
      *) printf '%s\n' "$RE_GRADLE_CODE" ;;
    esac
  }

  # first_value <file> <pattern>  -> "<line>:<value>" of its first line that
  # matches, or nothing
  first_value() {
    local n
    n="$(grep -niE "$2" "$1" 2>/dev/null | sed -n '1s/:.*//p' || true)"
    if [[ -n $n ]]; then printf '%s:%s\n' "$n" "$(sed -nE "''${n}s|$2|\\3|Ip" "$1")"; fi
    return 0
  }

  # find_value <name|code> <file>...  -> "<file>:<line>:<value>" from the first
  # file that sets one
  find_value() {
    local what="$1" f m
    shift
    for f in "$@"; do
      m="$(first_value "$f" "$(version_re "$f" "$what")")"
      if [[ -n $m ]]; then
        printf '%s:%s\n' "$f" "$m"
        return 0
      fi
    done
    return 0
  }

  # property_read <build file> <name|code>  -> the Gradle property the build
  # reads its version name or code from (versionName), when it does:
  # findProperty("versionName"), projectProperties["versionCode"], …
  property_read() {
    grep -oiE "propert(y|ies)[[:space:]]*[([][[:space:]]*[\"'][A-Za-z_.]*version[-_.]?$2[\"']" "$1" 2>/dev/null \
      | sed -nE "1s/.*[\"']([^\"']+)[\"']\$/\\1/p" || true
  }

  # apk_version <apk>  -> "<versionName><SEP><versionCode>", as the APK says
  apk_version() {
    local aapt2="" badge=""
    aapt2="$(build_tool aapt2 2>/dev/null)" || true
    if [[ -z $aapt2 ]]; then return 0; fi
    badge="$("$aapt2" dump badging "$1" 2>/dev/null | sed -n 1p)" || true
    printf '%s%s%s\n' "$(sed -n "s/.*versionName='\([^']*\)'.*/\1/p" <<< "$badge")" "$SEP" \
      "$(sed -n "s/.*versionCode='\([^']*\)'.*/\1/p" <<< "$badge")"
  }

  # newest_release_apk <folder>  -> the newest APK there that is not a debug build
  newest_release_apk() {
    local f
    while IFS= read -r f; do
      if [[ ''${f,,} == *.apk && $(basename "''${f,,}") != *debug* ]]; then
        printf '%s\n' "$f"
        return 0
      fi
    done < <(build_files "$1")
    return 0
  }

  # The version of a build that is given its version on the command line:
  # what pmc gave it last time, else what the newest release APK in builds/
  # says, else the newest version tag.
  version_elsewhere() {
    local apk line tag
    CUR_NAME="$(state_get versionName)"
    CUR_CODE="$(state_get versionCode)"
    if [[ -n $CUR_NAME ]]; then
      VER_FROM="pmc's last release build"
      return 0
    fi
    apk="$(newest_release_apk "''${OUTPUT:-$(default_output_dir)}")"
    if [[ -n $apk ]]; then
      line="$(apk_version "$apk")"
      CUR_NAME="''${line%%"$SEP"*}"
      CUR_CODE="''${line#*"$SEP"}"
      if [[ -n $CUR_NAME ]]; then
        VER_FROM="$(basename "$apk")"
        return 0
      fi
    fi
    tag="$(git tag --list --sort=-v:refname 2>/dev/null | grep -E '^v?[0-9]+(\.[0-9]+)+$' | sed -n 1p || true)"
    if [[ -n $tag ]]; then
      CUR_NAME="''${tag#v}"
      CUR_CODE=""
      VER_FROM="git tag $tag"
    fi
    return 0
  }

  # find_version_source  -> where this app's version is set (VER_*), and what
  # it is now (CUR_NAME, CUR_CODE)
  find_version_source() {
    local dir="''${APP_MODULE_DIR:-app}" build f hit="" v
    local -a props=() others=()
    VER_SOURCE="none" VER_NAME_FILE="" VER_CODE_FILE="" VER_PROP_NAME="" VER_PROP_CODE=""
    VER_FROM="" CUR_NAME="" CUR_CODE=""

    if [[ $PROJECT_TYPE == flutter ]]; then
      v="$(sed -nE "s/^version:[[:space:]]*[\"']?([^\"'[:space:]#]+).*/\\1/p" pubspec.yaml | sed -n 1p)"
      VER_SOURCE="pubspec" VER_NAME_FILE=pubspec.yaml VER_CODE_FILE=pubspec.yaml VER_FROM=pubspec.yaml
      CUR_NAME="''${v%%+*}"
      if [[ $v == *+* ]]; then CUR_CODE="''${v##*+}"; fi
      return 0
    fi

    build="$(build_file "$dir")"
    for f in gradle.properties "$dir/gradle.properties" version.properties "$dir/version.properties"; do
      f="''${f#./}"
      if [[ -f $f ]] && ! in_list "$f" "''${props[@]}"; then props+=("$f"); fi
    done
    for f in build.gradle.kts build.gradle gradle/libs.versions.toml; do
      if [[ -f $f && $f != "$build" ]]; then others+=("$f"); fi
    done
    for f in buildSrc build-logic; do
      if [[ -d $f ]]; then
        mapfile -t -O "''${#others[@]}" others < <(find "$f" -name build -prune -o -type f \
          \( -name '*.kt' -o -name '*.kts' -o -name '*.gradle' \) -print 2>/dev/null | sort)
      fi
    done

    # 1. Written in the app's own build file.
    if [[ -n $build ]]; then hit="$(find_value name "$build")"; fi
    # 2. Read from a Gradle property, set in a .properties file or else given
    #    on the command line.
    if [[ -z $hit && -n $build ]]; then
      VER_PROP_NAME="$(property_read "$build" name)"
      if [[ -n $VER_PROP_NAME ]]; then
        hit="$(find_value name "''${props[@]}")"
        if [[ -z $hit ]]; then
          VER_SOURCE="property"
          VER_PROP_CODE="$(property_read "$build" code)"
          version_elsewhere
          return 0
        fi
      fi
    fi
    # 3. Written anywhere else a version is kept.
    if [[ -z $hit ]]; then hit="$(find_value name "''${props[@]}" "''${others[@]}")"; fi
    if [[ -z $hit ]]; then return 0; fi

    VER_SOURCE="file"
    VER_NAME_FILE="''${hit%%:*}"
    CUR_NAME="''${hit#*:*:}"
    VER_FROM="$VER_NAME_FILE"
    hit="$(find_value code "$VER_NAME_FILE" ''${build:+"$build"} "''${props[@]}" "''${others[@]}")"
    if [[ -n $hit ]]; then
      VER_CODE_FILE="''${hit%%:*}"
      CUR_CODE="''${hit#*:*:}"
    fi
    return 0
  }

  tag_exists() { git rev-parse -q --verify "refs/tags/$1" >/dev/null 2>&1; }

  # bump_version <name> <0|1|2>  -> the name with that part (major, minor,
  # patch) one higher and the parts after it 0: 2.1.0 1 -> 2.2.0. A name with
  # fewer parts raises its last one. Empty when it does not start with a number.
  bump_version() {
    local core part="$2" i
    local -a parts=()
    core="$(grep -oE '^[0-9]+(\.[0-9]+)*' <<< "$1" || true)"
    if [[ -z $core ]]; then return 0; fi
    IFS=. read -r -a parts <<< "$core"
    if (( part >= ''${#parts[@]} )); then part=$((''${#parts[@]} - 1)); fi
    parts[part]=$((10#''${parts[part]} + 1))
    for (( i = part + 1; i < ''${#parts[@]}; i++ )); do parts[i]=0; done
    local IFS=.
    printf '%s\n' "''${parts[*]}"
  }

  # scheme_value <name> <m1> <m2> <m3>  -> major*m1 + minor*m2 + patch*m3, or
  # nothing when a part does not fit under the multiplier before it
  scheme_value() {
    local core major minor patch
    local -a p=()
    core="$(grep -oE '^[0-9]+(\.[0-9]+){0,2}' <<< "$1" || true)"
    if [[ -z $core ]]; then return 0; fi
    IFS=. read -r -a p <<< "$core"
    major=$((10#''${p[0]}))
    minor=$((10#''${p[1]:-0}))
    patch=$((10#''${p[2]:-0}))
    if (( minor * $3 >= $2 || patch * $4 >= $3 )); then return 0; fi
    echo "$((major * $2 + minor * $3 + patch * $4))"
  }

  # next_code <old name> <old code> <new name>  -> a version code for the new
  # name: by the project's own scheme when the old code follows one (2.1.0 is
  # 2016210100 = 2016190000 + 2*10000 + 1*100 + 0, so 2.3.0 is 2016210300),
  # else the old code + 1; nothing when the old code is not known
  next_code() {
    local old="$1" code="$2" new="$3" scheme a b base
    local -a m=()
    if [[ ! $code =~ ^[0-9]+$ ]]; then return 0; fi
    for scheme in "10000 100 1" "1000000 1000 1" "1000 100 1" "100 10 1"; do
      read -r -a m <<< "$scheme"
      a="$(scheme_value "$old" "''${m[@]}")"
      b="$(scheme_value "$new" "''${m[@]}")"
      if [[ -z $a || -z $b ]]; then continue; fi
      base=$((10#$code - a))
      if (( base >= 0 && base % m[0] == 0 && b > a )); then
        echo "$((base + b))"
        return 0
      fi
    done
    echo "$((10#$code + 1))"
  }

  # write_value <file> <name|code> <value>  -> the value written over the
  # first one the file sets
  write_value() {
    local file="$1" what="$2" value="$3" re m
    re="$(version_re "$file" "$what")"
    m="$(first_value "$file" "$re")"
    if [[ -z $m ]]; then
      caution "No version $what found in $file any more: not changed."
      return 0
    fi
    sed -i -E "''${m%%:*}s|$re|\\1$value\\4|I" "$file"
    m="$(first_value "$file" "$re")"
    if [[ ''${m#*:} != "$value" ]]; then
      caution "$file did not take version $what $value: change it yourself."
      return 0
    fi
    release_file "$file"
    ok "$file: version $what $value"
  }

  # use_version <name> <code>  -> for a build that reads its version from
  # Gradle properties, the -P options that give it
  use_version() {
    GRADLE_VERSION_ARGS=()
    if [[ $VER_SOURCE != property ]]; then return 0; fi
    SET_NAME="$1"
    SET_CODE="$2"
    GRADLE_VERSION_ARGS+=("-P$VER_PROP_NAME=$1")
    if [[ -n $2 && -n $VER_PROP_CODE ]]; then GRADLE_VERSION_ARGS+=("-P$VER_PROP_CODE=$2"); fi
  }

  # apply_version <name> <code>  -> the new version, where the project keeps it
  apply_version() {
    local name="$1" code="$2" line
    SET_NAME="$name"
    SET_CODE="$code"
    case "$VER_SOURCE" in
      pubspec)
        line="$(grep -nE '^version:' pubspec.yaml | sed -n '1s/:.*//p' || true)"
        if [[ -n $line ]]; then
          sed -i -E "''${line}s/^(version:[[:space:]]*)[\"']?[^\"'[:space:]#]+[\"']?/\\1$name''${code:++$code}/" pubspec.yaml
        else
          printf 'version: %s%s\n' "$name" "''${code:++$code}" >> pubspec.yaml
        fi
        release_file pubspec.yaml
        ok "pubspec.yaml: version $name''${code:++$code}" ;;
      file)
        write_value "$VER_NAME_FILE" name "$name"
        if [[ -n $code && -n $VER_CODE_FILE ]]; then write_value "$VER_CODE_FILE" code "$code"; fi ;;
      property)
        use_version "$name" "$code" ;;
    esac
  }

  # version_step <question>  -> shows the version, asks <question> (raise
  # it?) and then the new name and code, suggested from the old ones, and sets
  # them: written where the project keeps them, or given to Gradle.
  # VERSION_RAISED tells whether it was raised. PMC_ANSWER_VERSION (and
  # PMC_ANSWER_CODE) answer it: what pmc settled before running a project's
  # build script, or what you give one.
  version_step() {
    local question="$1" default=n name code suggested patch minor major hint="" by_build=0
    VERSION_SETTLED=1
    VERSION_RAISED=0
    step "Version"
    find_version_source
    if [[ $VER_SOURCE == none ]]; then
      caution "pmc can't tell where this app's version is set, so it is built as it is."
      return 0
    fi
    if [[ $VER_SOURCE == property && -z $VER_PROP_CODE ]] || [[ $VER_SOURCE == file && -z $VER_CODE_FILE ]]; then
      by_build=1
    fi
    # Known by name only (a git tag): the code given to it before, if any.
    if [[ -n $CUR_NAME && -z $CUR_CODE ]]; then CUR_CODE="$(kept_code "$CUR_NAME")"; fi
    if [[ -n ''${PMC_ANSWER_VERSION:-} ]]; then
      name="$PMC_ANSWER_VERSION"
      code="''${PMC_ANSWER_CODE:-}"
      if [[ $name == "$CUR_NAME" && ''${code:-$CUR_CODE} == "$CUR_CODE" ]]; then
        use_version "$CUR_NAME" "$CUR_CODE"
      else
        if [[ -z $code ]]; then code="$(next_code "$CUR_NAME" "$CUR_CODE" "$name")"; fi
        VERSION_RAISED=1
        apply_version "$name" "$code"
      fi
      ok "Version $name''${code:+  (code $code)}"
      return 0
    fi
    if [[ -n $BUILD_PUBLISH ]]; then
      [[ -n $CUR_NAME ]] || die "Set PMC_ANSWER_VERSION before running build-publish."
      if [[ -z $CUR_CODE ]] && (( ! by_build )); then
        die "Set PMC_ANSWER_VERSION and PMC_ANSWER_CODE before running build-publish."
      fi
      use_version "$CUR_NAME" "$CUR_CODE"
      ok "Version $CUR_NAME''${CUR_CODE:+  (code $CUR_CODE)}"
      return 0
    fi
    if [[ -n $CUR_NAME ]]; then
      info "Now:     $C_BOLD$CUR_NAME$C_RESET''${CUR_CODE:+  (code $CUR_CODE)}  ''${C_DIM}from $VER_FROM$C_RESET"
      if tag_exists "v$CUR_NAME" || tag_exists "$CUR_NAME"; then
        info "$CUR_NAME is tagged already, so a new release needs a higher version."
        default=y
      fi
      if ! confirm "$question" "$default"; then
        # Kept as it is, but its code is not known (tagged, never built
        # here): asked, and kept for the next run.
        if [[ -z $CUR_CODE ]] && (( ! by_build )); then
          while true; do
            code="$(ask "Version code of $CUR_NAME")"
            if [[ $code =~ ^[0-9]{1,10}$ ]] && (( 10#$code >= 1 && 10#$code <= 2100000000 )); then break; fi
            caution "A version code is a whole number from 1 to 2100000000."
          done
          CUR_CODE=$((10#$code))
          keep_code "$CUR_NAME" "$CUR_CODE"
        fi
        use_version "$CUR_NAME" "$CUR_CODE"
        return 0
      fi
    else
      info "Now:     not known yet  ''${C_DIM}(nothing built or tagged)''${C_RESET}"
    fi

    patch="$(bump_version "$CUR_NAME" 2)"
    minor="$(bump_version "$CUR_NAME" 1)"
    major="$(bump_version "$CUR_NAME" 0)"
    if [[ -n $patch ]]; then
      hint="$patch ''${C_DIM}patch$C_RESET"
      if [[ $minor != "$patch" ]]; then hint+="   $minor ''${C_DIM}minor$C_RESET"; fi
      if [[ $major != "$minor" && $major != "$patch" ]]; then hint+="   $major ''${C_DIM}major$C_RESET"; fi
      info "Next:    $hint"
    fi
    while true; do
      name="$(ask "New version name" "$patch")"
      case "$name" in
        patch) name="$patch" ;;
        minor) name="$minor" ;;
        major) name="$major" ;;
      esac
      if [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]]; then break; fi
      caution "A version name is letters, numbers and . _ + - (like 2.4.0)."
    done

    code=""
    if (( by_build )); then
      info "The version code is worked out by the build."
    else
      suggested="$(next_code "$CUR_NAME" "$CUR_CODE" "$name")"
      while true; do
        code="$(ask "New version code" "$suggested")"
        # Left to the build, which works one out by itself.
        if [[ -z $code && $VER_SOURCE != file ]]; then break; fi
        if [[ $code =~ ^[0-9]{1,10}$ ]] && (( 10#$code >= 1 && 10#$code <= 2100000000 )); then
          code=$((10#$code))
          if [[ -z $CUR_CODE ]] || (( code > 10#$CUR_CODE )); then break; fi
          caution "$code is not higher than $CUR_CODE: phones with $CUR_NAME would refuse it as an update."
          if confirm "Use $code anyway?" n; then break; fi
          continue
        fi
        caution "A version code is a whole number from 1 to 2100000000."
      done
    fi
    VERSION_RAISED=1
    keep_code "$name" "$code"
    apply_version "$name" "$code"
  }

  # ---------------------------------------------------------------- test builds
  #
  # `pmc build test`: the release build made into a test app — another id
  # (<id>.test), so it installs beside the app from any store and never
  # touches it — signed with the release key, for the testers of a test
  # repository. Its versions count on their own: <coming version>-test.<n>,
  # code 1000000000 + major*1000000 + minor*10000 + patch*100 + n (as Dejavu
  # Test's), so every later test is higher.

  TEST_ARGS=()

  # test_code <coming version> <n>  -> the version code of that test
  test_code() {
    local -a p=()
    IFS=. read -r -a p <<< "$1"
    echo "$((1000000000 + 10#''${p[0]} * 1000000 + 10#''${p[1]} * 10000 + 10#''${p[2]} * 100 + 10#$2))"
  }

  # highest_test_code [coming]  -> the highest test version code there is:
  # pmc's last test build, and every test app in your test repository; with
  # an app per coming version there, only the coming version's own tests
  highest_test_code() {
    local f code high coming="''${1:-}" last
    local -a apks=("$PMC_FDROID_TEST_REPO"/repo/*.test_*.apk)
    high="$(state_get testCode)"
    high="''${high:-0}"
    # A test repository with an app per coming version (<id>.test.v4_1_0):
    # a test only has to come after the tests of its own version, the other
    # versions being other apps.
    if [[ -n $coming ]] && compgen -G "$PMC_FDROID_TEST_REPO/repo/*.test.v*_*_*_*.apk" >/dev/null; then
      last="$(state_get testName)"
      if [[ ''${last%-test.*} != "$coming" ]]; then high=0; fi
      apks=("$PMC_FDROID_TEST_REPO"/repo/*.test.v"''${coming//./_}"_*.apk)
    fi
    for f in "''${apks[@]}"; do
      if [[ ! -f $f ]]; then continue; fi
      code="''${f##*_}"
      code="''${code%.apk}"
      if [[ $code =~ ^[0-9]+$ ]] && (( code > high )); then high="$code"; fi
    done
    echo "$high"
  }

  # test_init_script [id]  -> a Gradle init script for this run that makes the
  # release build the test app: its versions (unless they go in as -P), and
  # with "id" .test after the app's id.
  #
  # Its work is done after the app's build file and before the variants are
  # made: an afterEvaluate registered before the project is evaluated runs
  # ahead of the Android plugin's own (registered when the plugin is applied),
  # and an onVariants registered there runs after the build file's. So .test
  # holds even where the build sets its id in code (Fenix's
  # variant.applicationId.set).
  test_init_script() {
    local file="$WORK/pmc-test.gradle"
    {
      echo "// Written by pmc build test, for one run."
      echo "gradle.beforeProject { project ->"
      echo "  project.afterEvaluate {"
      echo "    project.pluginManager.withPlugin('com.android.application') {"
      echo "      def components = project.extensions.getByName('androidComponents')"
      echo "      components.onVariants(components.selector().withBuildType('release')) { variant ->"
      if [[ ''${1:-} == id ]]; then
        echo "        variant.applicationId.set(variant.applicationId.get() + '.test')"
      fi
      if [[ $VER_SOURCE != property ]]; then
        echo "        variant.outputs.each { output ->"
        echo "          output.versionName.set('$SET_NAME')"
        echo "          output.versionCode.set($SET_CODE)"
        echo "        }"
      fi
      echo "      }"
      echo "    }"
      echo "  }"
      echo "}"
    } > "$file"
    printf '%s\n' "$file"
  }

  # test_switch  -> TEST_ARGS: how this build makes its test app. Its own
  # switch, when the app's build file reads one (Dejavu's -PdejavuTest: its
  # id, name and icon), picked once and kept; else pmc's, which puts .test
  # after the app's id. The versions go in as -P where the build reads them so
  # (Dejavu), else through the init script.
  test_switch() {
    local build saved choice="pmc" n p
    local -a props=() options=()
    TEST_ARGS=()
    build="$(build_file "''${APP_MODULE_DIR:-app}")"
    if [[ -n $build ]]; then
      mapfile -t props < <(grep -oiE "propert(y|ies)[[:space:]]*[([][[:space:]]*[\"'][A-Za-z0-9_.]*test[A-Za-z0-9_.]*[\"']" "$build" \
                             | sed -E "s/.*[\"']([^\"']+)[\"']\$/\\1/" | awk '!seen[$0]++' \
                             | grep -viE '^(testBuildType|benchmarkTest)$|androidtest|testrunner' || true)
    fi
    saved="$(state_get testSwitch)"
    if (( ''${#props[@]} )); then
      if [[ $saved == pmc ]] || { [[ -n $saved ]] && in_list "$saved" "''${props[@]}"; }; then
        choice="$saved"
        if [[ $choice == pmc ]]; then
          info "Test app: .test after the app's id, by pmc  ''${C_DIM}(as last time; pmc forget asks again)''${C_RESET}"
        else
          info "Test app: the build's own switch -P$choice  ''${C_DIM}(as last time; pmc forget asks again)''${C_RESET}"
        fi
      elif [[ -z $BUILD_PUBLISH ]]; then
        info "The app's build reads switches that may make its test app: ''${props[*]}"
        for p in "''${props[@]}"; do options+=("-P$p  the build's own switch"); done
        options+=("none of these: pmc puts .test after the app's id itself (name and icon stay)")
        n="$(choose_n "Which one makes the test app?" "''${options[@]}")"
        if (( n <= ''${#props[@]} )); then choice="''${props[n - 1]}"; fi
        state_set testSwitch "$choice"
      fi
    fi
    if [[ $choice == pmc && $saved != pmc ]]; then
      info "Test app: the release build with .test after its id; its name and icon stay the app's"
    fi
    if [[ $choice == pmc ]]; then
      TEST_ARGS=(--init-script "$(test_init_script id)")
    else
      TEST_ARGS=("-P$choice")
      if [[ $VER_SOURCE != property ]]; then TEST_ARGS+=(--init-script "$(test_init_script)"); fi
    fi
    GRADLE_VERSION_ARGS=()
    if [[ $VER_SOURCE == property ]]; then
      GRADLE_VERSION_ARGS=("-P$VER_PROP_NAME=$SET_NAME")
      if [[ -n $VER_PROP_CODE ]]; then GRADLE_VERSION_ARGS+=("-P$VER_PROP_CODE=$SET_CODE"); fi
    fi
  }

  # test_version_step  -> the test's version (SET_NAME, SET_CODE): the coming
  # version it tests and its number, the next one free; then test_switch.
  # PMC_ANSWER_VERSION (2.4.0-test.1) answers it.
  test_version_step() {
    local last coming n highest re='^([0-9]+)\.([0-9]+)(\.([0-9]+))?$'
    step "Test version"
    find_version_source
    if [[ ''${PMC_ANSWER_VERSION:-} =~ ^([0-9]+\.[0-9]+\.[0-9]+)-test\.([0-9]{1,2})$ ]]; then
      SET_NAME="$PMC_ANSWER_VERSION"
      SET_CODE="$(test_code "''${BASH_REMATCH[1]}" "''${BASH_REMATCH[2]}")"
      ok "Test version $SET_NAME  ''${C_DIM}(code $SET_CODE)''${C_RESET}"
      test_switch
      return 0
    fi
    if [[ -n $BUILD_PUBLISH && -n ''${PMC_ANSWER_VERSION:-} ]]; then
      die "Set PMC_ANSWER_VERSION to a test version such as 2.4.0-test.1."
    fi
    last="$(state_get testName)"
    if [[ -n $CUR_NAME ]]; then info "Released:  $CUR_NAME  ''${C_DIM}from $VER_FROM''${C_RESET}"; fi
    if [[ -n $last ]]; then info "Last test: $last"; fi
    coming="''${last%-test.*}"
    if [[ -z $last ]]; then coming="$(bump_version "''${CUR_NAME:-0.0.0}" 2)"; fi
    # Three parts, as the test's version will have: 2.5 -> 2.5.0
    if [[ $coming =~ ^[0-9]+\.[0-9]+$ ]]; then coming+=".0"; fi
    while true; do
      if [[ -z $BUILD_PUBLISH ]]; then coming="$(ask "The coming version it tests" "$coming")"; fi
      if [[ $coming =~ $re ]] && (( 10#''${BASH_REMATCH[2]} <= 99 && 10#''${BASH_REMATCH[4]:-0} <= 99 )); then break; fi
      [[ -z $BUILD_PUBLISH ]] || die "Cannot infer a test version. Set PMC_ANSWER_VERSION, for example 2.4.0-test.1."
      caution "A version like 2.4.0, its minor and patch below 100."
    done
    coming="$((10#''${BASH_REMATCH[1]})).$((10#''${BASH_REMATCH[2]})).$((10#''${BASH_REMATCH[4]:-0}))"

    # The next number free: after the last test of this version, and above
    # every test version there is.
    n=1
    if [[ ''${last%-test.*} == "$coming" ]]; then n=$((''${last##*-test.} + 1)); fi
    highest="$(highest_test_code "$coming")"
    while (( n < 99 )) && (( $(test_code "$coming" "$n") <= highest )); do n=$((n + 1)); done
    if [[ -n $BUILD_PUBLISH ]] && (( n > 99 || $(test_code "$coming" "$n") <= highest )); then
      die "No free test number for $coming. Set PMC_ANSWER_VERSION for a newer version."
    fi
    while true; do
      if [[ -z $BUILD_PUBLISH ]]; then n="$(ask "Test number" "$n")"; fi
      if [[ $n =~ ^[0-9]{1,2}$ ]] && (( 10#$n >= 1 )); then
        n=$((10#$n))
        if (( $(test_code "$coming" "$n") > highest )); then break; fi
        caution "$coming-test.$n would get code $(test_code "$coming" "$n"), and $highest is out already: testers would not get it."
        if confirm "Use it anyway?" n; then break; fi
      else
        caution "A number from 1 to 99."
      fi
    done
    SET_NAME="$coming-test.$n"
    SET_CODE="$(test_code "$coming" "$n")"
    ok "Test version $SET_NAME  ''${C_DIM}(code $SET_CODE)''${C_RESET}"
    test_switch
  }

  # commit_release_files [note]  -> what pmc wrote for this release (the
  # version, the F-Droid changelog) committed, so a tag carries it (asks)
  COMMITTED=0
  commit_release_files() {
    local f msg
    local -a changed=()
    for f in "''${RELEASE_FILES[@]}"; do
      if [[ -n $(git status --porcelain -- "$f" 2>/dev/null) ]]; then changed+=("$f"); fi
    done
    if (( ''${#changed[@]} == 0 )); then return 0; fi
    caution "Not committed yet: ''${changed[*]}''${1:+ — $1}"
    if confirm "Commit them now (only those files)?" y; then
      msg="Release notes for $APP_LABEL $VERSION_NAME"
      if [[ -n $SET_NAME ]]; then msg="Version $SET_NAME''${SET_CODE:+ ($SET_CODE)}"; fi
      msg="$(ask "Commit message" "$msg")"
      # A new file (a changelog) is not known to git until it is added.
      git add -- "''${changed[@]}"
      git commit -q -m "$msg" -- "''${changed[@]}" || die "git commit failed."
      COMMITTED=1
      ok "Committed: $(git log -1 --format='%h %s')"
    fi
  }

  # ---------------------------------------------------------------- release notes

  # last_release_tag <this tag or version>  -> the release before this one:
  # the highest version tag (v2.1.0, 2.1.0; no -rc) below this one's version,
  # among all the tags — not only those in this branch's history, since a
  # rebased branch (pm sent) leaves its release tags on the commits it had
  # before. Without a version, the highest there is.
  last_release_tag() {
    local self="$1" mine
    mine="$(grep -oE '[0-9]+(\.[0-9]+)+' <<< "$self" | sed -n 1p || true)"
    git tag --list 2>/dev/null | grep -E '^v?[0-9]+(\.[0-9]+)+$' | grep -vxF "$self" \
      | while IFS= read -r t; do printf '%s\t%s\n' "''${t#v}" "$t"; done \
      | { cat; if [[ -n $mine ]]; then printf '%s\t\n' "$mine"; fi; } \
      | sort -t $'\t' -k1,1V \
      | awk -F'\t' -v mine="$mine" '
          mine == "" { last = $2; next }
          $2 == "" { print last; done = 1; exit }
          $1 != mine { last = $2 }
          END { if (mine == "" || !done) print last }' || true
  }

  # commit_notes <since> <ref>  -> "- title" for each commit <ref> has that
  # the release <since> has not, oldest first; without <since>, its last 30.
  # A commit a rebase copied is the same change under another id, so it is
  # left out (--cherry-pick). The branch's own commits only: what a merge
  # brought in from elsewhere (Firefox, for Dejavu) stays out, unless the
  # branch has nothing but merges. As the F-Droid wizard writes them: no id in
  # front (#12 #13), and no empty or throwaway titles.
  commit_notes() {
    local range="$2" titles
    local -a limit=() pick=()
    if [[ -n $1 ]]; then
      # refs/tags/: a branch may have a tag's name (Kaizen's v2.0.0 has both).
      range="refs/tags/$1...$2"
      pick=(--cherry-pick --right-only)
    else
      limit=(-n 30)
    fi
    titles="$(git log --first-parent --no-merges "''${pick[@]}" --format=%s "''${limit[@]}" "$range" 2>/dev/null || true)"
    if [[ -z $titles ]]; then
      titles="$(git log --no-merges "''${pick[@]}" --format=%s "''${limit[@]}" "$range" 2>/dev/null || true)"
    fi
    if [[ -z $titles ]]; then return 0; fi
    # git log gives the newest first; notes read oldest first.
    tac <<< "$titles" \
      | sed -E 's/^(#(\{id\}|[0-9]+)[[:space:]]+)+//' \
      | grep -Eiv '^[[:space:]]*$|^[./]*[a-z0-9_./-]+\.[a-z0-9]+$|^.{0,3}$|^(wip|update|updates|fix|fixes)$' \
      | sed 's/^/- /' || true
  }

  # fastlane_dir  -> the en-US folder of the app's F-Droid (fastlane) store
  # listing: the one there is, else where one goes
  fastlane_dir() {
    local d top
    top="$(git rev-parse --show-toplevel 2>/dev/null || echo .)"
    for d in fastlane/metadata/android/en-US android/fastlane/metadata/android/en-US \
             "$top/fastlane/metadata/android/en-US" metadata/en-US; do
      if [[ -d $d ]]; then
        realpath -m --relative-to=. "$d"
        return 0
      fi
    done
    echo fastlane/metadata/android/en-US
  }

  # plain_notes  -> stdin's release notes as F-Droid shows "What's new": plain
  # text, without markdown headings and the blank lines around them
  plain_notes() {
    awk '/^#+[[:space:]]/ { next }
         /^[[:space:]]*$/ { if (seen) blank = 1; next }
         { if (blank) print ""; blank = 0; seen = 1; print }'
  }

  # changelog_codes <file>...  -> the versionCodes F-Droid may look this
  # version's "What's new" up under: the release's APKs' own, and the ones
  # F-Droid's recipe makes of it (VercodeOperation: 10 * %c + 1, …)
  changelog_codes() {
    local f v op expr re='^[0-9 +*/()-]+$'
    local -a ops=()
    mapfile -t ops < <(awk '/^VercodeOperation:/ { on = 1; next }
                            on && /^[[:space:]]*-/ { sub(/^[[:space:]]*-[[:space:]]*/, ""); gsub(/[\042\047]/, ""); print; next }
                            on { exit }' <<< "$FD_RECIPE")
    {
      printf '%s\n' "$VERSION_CODE"
      for f in "$@"; do
        if [[ ''${f,,} == *.apk ]]; then
          v="$(apk_version "$f")"
          printf '%s\n' "''${v#*"$SEP"}"
        fi
      done
      for op in "''${ops[@]}"; do
        expr="''${op//%c/$VERSION_CODE}"
        if [[ $expr =~ $re ]]; then echo "$((expr))"; fi
      done
    } | grep -E '^[0-9]+$' | awk '!seen[$0]++' || true
  }

  # fdroid_changelog <notes file> <file>...  -> the release notes saved as the
  # app's F-Droid "What's new" (fastlane …/changelogs/<versionCode>.txt), when
  # this version has none yet (asks). They join RELEASE_FILES, so they are
  # committed before the tag is made.
  fdroid_changelog() {
    local notes="$1" dir text code
    local -a codes=() written=()
    shift
    if [[ -z $VERSION_CODE || -z $notes || ! -s $notes ]]; then return 0; fi
    dir="$(fastlane_dir)"
    if [[ -f $dir/changelogs/$VERSION_CODE.txt ]]; then return 0; fi
    text="$(plain_notes < "$notes")"
    if [[ -z $text ]]; then return 0; fi
    info "F-Droid has no \"What's new\" for this version yet ($dir/changelogs/$VERSION_CODE.txt)."
    confirm "Save these release notes there too?" y || return 0
    if (( ''${#text} > 500 )); then
      caution "F-Droid shows up to 500 characters of it, and this is ''${#text}."
      if confirm "Shorten it in nvim first?" y; then
        printf '%s\n' "$text" > "$WORK/changelog.txt"
        open_editor "$WORK/changelog.txt"
        text="$(plain_notes < "$WORK/changelog.txt")"
      fi
    fi
    fdroid_lookup
    mapfile -t codes < <(changelog_codes "$@")
    mkdir -p "$dir/changelogs"
    for code in "''${codes[@]}"; do
      if [[ -f $dir/changelogs/$code.txt ]]; then continue; fi
      printf '%s\n' "$text" > "$dir/changelogs/$code.txt"
      written+=("$dir/changelogs/$code.txt")
      RELEASE_FILES+=("$dir/changelogs/$code.txt")
    done
    if (( ''${#written[@]} )); then ok "F-Droid changelog: ''${written[*]}"; fi
  }

  # ---------------------------------------------------------------- the app's id, version and name

  APP_ID=""
  APP_LABEL=""
  VERSION_NAME=""
  VERSION_CODE=""

  # Read from a built APK: the most reliable source, for every project type.
  read_apk_info() {
    local apk="$1" aapt2="" badge=""
    aapt2="$(build_tool aapt2 2>/dev/null)" || true
    if [[ -n $aapt2 ]]; then badge="$("$aapt2" dump badging "$apk" 2>/dev/null)" || badge=""; fi
    APP_ID="$(sed -n "s/^package: name='\([^']*\)'.*/\1/p" <<< "$badge" | sed -n 1p)"
    VERSION_CODE="$(sed -n "s/^package:.*versionCode='\([^']*\)'.*/\1/p" <<< "$badge" | sed -n 1p)"
    VERSION_NAME="$(sed -n "s/^package:.*versionName='\([^']*\)'.*/\1/p" <<< "$badge" | sed -n 1p)"
    APP_LABEL="$(sed -n "s/^application-label:'\(.*\)'$/\1/p" <<< "$badge" | sed -n 1p)"

    # Fallback: the project's own files.
    if [[ -z $VERSION_NAME ]]; then
      find_version_source
      VERSION_NAME="$CUR_NAME"
      VERSION_CODE="$CUR_CODE"
    fi
    if [[ -z $APP_LABEL && $PROJECT_TYPE == flutter ]]; then
      APP_LABEL="$(sed -n 's/^name:[[:space:]]*//p' pubspec.yaml | sed -n 1p)"
    fi
    [[ -n $APP_LABEL ]] || APP_LABEL="''${APP_ID##*.}"
    [[ -n $APP_LABEL ]] || APP_LABEL="$(basename "$PWD")"
    [[ -n $VERSION_NAME ]] || VERSION_NAME="0.0.0"
    return 0
  }

  # "My Cool App" -> "my-cool-app"
  slugify() {
    local s="''${1,,}"
    s="''${s// /-}"
    s="$(tr -cd 'a-z0-9._-' <<< "$s")"
    printf '%s\n' "''${s:-app}"
  }

  # A short name for the app, from the project's files (names the key file).
  project_app_name() {
    local name=""
    if [[ -f pubspec.yaml ]]; then
      name="$(sed -n 's/^name:[[:space:]]*//p' pubspec.yaml | sed -n 1p)"
    elif [[ -f settings.gradle || -f settings.gradle.kts ]]; then
      name="$(sed -nE "s/.*rootProject\.name[[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" settings.gradle* | sed -n 1p)"
    fi
    [[ -n $name ]] || name="$(basename "$(projects_root)")"
    [[ -n $name && $name != . ]] || name="$(basename "$PWD")"
    slugify "$name"
  }

  # ---------------------------------------------------------------- certificates
  #
  # A signing key is known by the SHA-256 of its certificate: that is what a
  # phone compares before it lets an update replace an installed app.

  normalize_sha() { tr -d ': \t\r' <<< "$1" | tr 'A-F' 'a-f'; }

  # "ab12cd..." -> "AB:12:CD:...", the usual way fingerprints are written
  pretty_sha() { sed 's/../&:/g; s/:$//' <<< "$1" | tr 'a-f' 'A-F'; }

  # cert_sha <apk-or-aab>  -> SHA-256 of its signing certificate (empty if unsigned)
  cert_sha() {
    local out=""
    case "''${1,,}" in
      *.apk) out="$("$(build_tool apksigner)" verify --print-certs "$1" 2>/dev/null \
                    | sed -n 's/.*certificate SHA-256 digest: //p' | sed -n 1p)" || true ;;
      *.aab) out="$(keytool -printcert -jarfile "$1" 2>/dev/null \
                    | sed -n 's/^[[:space:]]*SHA256: //p' | sed -n 1p)" || true ;;
    esac
    normalize_sha "$out"
  }

  # signature_status <file>  -> "release", "debug" or "unsigned"
  signature_status() {
    local file="$1" certs
    case "''${file,,}" in
      *.apk)
        certs="$("$(build_tool apksigner)" verify --print-certs "$file" 2>/dev/null)" || { echo unsigned; return 0; } ;;
      *.aab)
        certs="$(jarsigner -verify "$file" 2>/dev/null || true)"
        grep -q 'jar verified' <<< "$certs" || { echo unsigned; return 0; }
        certs="$(keytool -printcert -jarfile "$file" 2>/dev/null)" ;;
      *) echo unsigned; return 0 ;;
    esac
    if grep -q 'CN=Android Debug' <<< "$certs"; then echo debug; else echo release; fi
  }

  # ---------------------------------------------------------------- the key of the last GitHub release

  GH_REPO=""
  GH_REPO_SEARCHED=0
  PUB_STATE=""   # found / none / unknown
  PUB_SHA=""
  PUB_TAG=""

  # "owner/repo" of the GitHub remote: this folder's, or any branch folder's
  find_github_repo() {
    (( GH_REPO_SEARCHED )) && return 0
    GH_REPO_SEARCHED=1
    local root dir url
    local -a dirs=("$PWD")
    # A sibling branch may have a different origin. Only publish to this one.
    if [[ -z $BUILD_PUBLISH ]]; then
      dirs+=("$ORIG_PWD")
      root="$(projects_root)"
      if [[ -n $root ]]; then
        for dir in "$root"/branches*/*/; do dirs+=("$dir"); done
      fi
    fi
    for dir in "''${dirs[@]}"; do
      url="$(git -C "$dir" remote get-url origin 2>/dev/null)" || continue
      if [[ $url == *github.com[/:]* ]]; then
        url="''${url#*github.com[/:]}"; url="''${url%/}"; url="''${url%.git}"
        GH_REPO="$url"
        return 0
      fi
    done
    return 0
  }

  # Downloads the newest APK (or AAB) of the GitHub releases and reads the
  # SHA-256 of the key that signed it.
  check_published_key() {
    [[ -n $PUB_STATE ]] && return 0
    PUB_STATE=unknown
    find_github_repo
    if [[ -z $GH_REPO ]]; then
      caution "No GitHub remote found — can't compare with earlier releases."
      return 0
    fi
    if ! command -v gh >/dev/null 2>&1 || ! gh auth status >/dev/null 2>&1; then
      caution "GitHub CLI (gh) is missing or not logged in — can't compare with earlier releases."
      return 0
    fi

    # The newest release that is not a draft and has an .apk (preferred) or an
    # .aab -> "tag<TAB>file"
    local line tag asset
    # shellcheck disable=SC2016 # $t is jq's variable, not the shell's
    line="$(gh api "repos/$GH_REPO/releases?per_page=30" --jq '
             .[] | select(.draft | not) | .tag_name as $t
             | ([.assets[] | select(.name | test("\\.apk$"; "i"))]
                + [.assets[] | select(.name | test("\\.aab$"; "i"))])
             | .[0] // empty | "\($t)\t\(.name)"' 2>/dev/null | sed -n 1p)" \
      || { caution "Could not read the releases of $GH_REPO."; return 0; }

    if [[ -z $line ]]; then
      PUB_STATE=none
      info "Nothing published on GitHub ($GH_REPO) yet."
      return 0
    fi

    tag="''${line%%$'\t'*}"; asset="''${line#*$'\t'}"
    if [[ ''${asset,,} == *.apk ]] && ! build_tool apksigner >/dev/null 2>&1; then
      caution "No apksigner here (an Android SDK's build tools), so the key of $tag can't be checked."
      return 0
    fi
    info "Checking the key of the last release: $tag ($asset)…"
    mkdir -p "$WORK/published"
    gh release download "$tag" -R "$GH_REPO" -p "$asset" -D "$WORK/published" --clobber >/dev/null 2>&1 \
      || { caution "Could not download $asset from $tag."; return 0; }
    PUB_SHA="$(cert_sha "$WORK/published/$asset")"
    if [[ -z $PUB_SHA ]]; then caution "$asset in $tag is not signed."; return 0; fi
    PUB_STATE=found
    PUB_TAG="$tag"
    ok "$tag on GitHub is signed with key SHA-256:"
    info "  $(pretty_sha "$PUB_SHA")"
  }

  # ---------------------------------------------------------------- the signing key

  KS_FILE=""
  KS_ALIAS=""
  KEY_LOADED=0

  # <projects>/<name>/secrets (empty outside the projects folder)
  secrets_dir() {
    local root
    root="$(projects_root)"
    if [[ -n $root ]]; then printf '%s\n' "$root/secrets"; fi
    return 0
  }

  # find_key_file <key>  -> full path of a key: a real path, or a name in secrets/
  find_key_file() {
    local key="$1" path dir ext
    path="$(full_path "$key")"
    if [[ -f $path ]]; then printf '%s\n' "$path"; return 0; fi
    dir="$(secrets_dir)"
    if [[ -n $dir ]]; then
      for ext in "" .properties .key .jks .keystore .p12; do
        if [[ -f $dir/$key$ext ]]; then printf '%s\n' "$dir/$key$ext"; return 0; fi
      done
    fi
    die "Key not found: $key"
  }

  # key_in_secrets <dir> <app>  -> key.properties, else <app>.key, else any key
  # file (asks if there are several)
  key_in_secrets() {
    local dir="$1" app="$2" f
    local -a keys=()
    if [[ -f $dir/key.properties ]]; then printf '%s\n' "$dir/key.properties"; return 0; fi
    if [[ -f $dir/$app.key ]]; then printf '%s\n' "$dir/$app.key"; return 0; fi
    for f in "$dir"/*.key "$dir"/*.jks "$dir"/*.keystore "$dir"/*.p12; do
      if [[ -f $f ]]; then keys+=("$f"); fi
    done
    if (( ''${#keys[@]} )); then choose "Which key from secrets/?" "''${keys[@]}" || exit 1; fi
    return 0
  }

  # create_key <secrets-dir> <app>  -> <app>.key (the keystore) and key.properties
  create_key() {
    local dir="$1" app="$2" file alias cn pass pass2
    need keytool
    need python3
    step "Creating a new release key"
    file="$dir/$app.key"
    [[ ! -e $file ]] || die "$file already exists."
    alias="$(ask "Key alias" "$app")"
    cn="$(ask "Your name or organization (shown in the key)" "$(git config user.name 2>/dev/null || echo "$app")")"
    pass="$(ask_secret "Password (leave empty to generate a strong one)")"
    if [[ -z $pass ]]; then
      pass="$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')"
      info "Generated a random password (it is saved in key.properties)."
    else
      pass2="$(ask_secret "Repeat password")"
      [[ $pass == "$pass2" ]] || die "Passwords do not match."
      (( ''${#pass} >= 6 )) || die "Password must be at least 6 characters."
      [[ $pass != *\\* ]] || die "Password must not contain a backslash."
    fi

    mkdir -p "$dir"
    # Passwords through the environment, never the command line, where any
    # user can read them from the process list.
    export PMC_KS_PASS="$pass" PMC_KEY_PASS="$pass"
    keytool -genkeypair -keystore "$file" -storetype PKCS12 \
            -storepass:env PMC_KS_PASS -keypass:env PMC_KEY_PASS \
            -alias "$alias" -keyalg RSA -keysize 4096 -sigalg SHA256withRSA -validity 10000 \
            -dname "CN=''${cn//,/\\,}" >/dev/null 2>&1 \
      || die "keytool could not create the key."

    cat > "$dir/key.properties" <<KEYPROPS
  # Release signing key for $app — created by pmc on $(date +%F)
  # KEEP A BACKUP of this file and $app.key. Without them you can never update the app.
  storeFile=$(basename "$file")
  storePassword=$pass
  keyAlias=$alias
  keyPassword=$pass
  KEYPROPS
    chmod 600 "$file" "$dir/key.properties"
    ok "Created $file"
    ok "Created $dir/key.properties"
    caution "Back up both files somewhere safe — if you lose them you can't update the app anymore."
  }

  # conf_path <path>  -> the path for an app's .conf in your F-Droid
  # repository: under the projects folder written as $PROJECTS/..., which the
  # publish script sets to this machine's projects folder, so the file works
  # on every machine
  # shellcheck disable=SC2016 # $PROJECTS is written as it is, for the publish script
  conf_path() {
    if [[ $1 == "$PMC_PROJECTS_ROOT"/* ]]; then
      printf '$PROJECTS/%q\n' "''${1#"$PMC_PROJECTS_ROOT"/}"
    else
      printf '%q\n' "$1"
    fi
  }

  # prop <file> <name>  -> a value from a .properties file
  prop() { sed -n "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*//p" "$1" | tr -d '\r' | sed -n 1p; }

  # load_key <key>  -> the keystore path, alias and passwords. The passwords go
  # into PMC_KS_PASS / PMC_KEY_PASS, so they never show in the process list.
  load_key() {
    local key_file candidate
    key_file="$(find_key_file "$1")"
    export PMC_KS_PASS="" PMC_KEY_PASS=""

    if [[ $key_file == *.properties ]]; then
      local store dir
      dir="$(dirname "$key_file")"
      store="$(prop "$key_file" storeFile)"
      # Flutter's key.properties paths are relative to android/app. Last, the
      # file of that name beside key.properties: a path written on another
      # machine (/home/<them>/Projects/...) still finds the keystore copied
      # along with it.
      for candidate in "$store" "$dir/$store" "$dir/app/$store" "$dir/$(basename "$store")"; do
        if [[ -f $candidate ]]; then KS_FILE="$(readlink -f "$candidate")"; break; fi
      done
      [[ -n $KS_FILE ]] || die "Keystore '$store' from $key_file was not found."
      KS_ALIAS="$(prop "$key_file" keyAlias)"
      PMC_KS_PASS="$(prop "$key_file" storePassword)"
      PMC_KEY_PASS="$(prop "$key_file" keyPassword)"
    else
      KS_FILE="$key_file"
      KS_ALIAS="''${ANDROID_KEY_ALIAS:-}"
      PMC_KS_PASS="''${ANDROID_KEYSTORE_PASSWORD:-}"
      PMC_KEY_PASS="''${ANDROID_KEY_PASSWORD:-}"
    fi
    info "Using: $key_file"
    [[ -n $PMC_KS_PASS ]] || PMC_KS_PASS="$(ask_secret "Keystore password")"

    need keytool
    local aliases
    aliases="$(keytool -list -keystore "$KS_FILE" -storepass:env PMC_KS_PASS 2>/dev/null \
               | grep -i 'PrivateKeyEntry' | cut -d, -f1)" \
      || die "Could not open the keystore (wrong password?): $KS_FILE"

    if [[ -z $KS_ALIAS ]]; then
      local -a alias_list=()
      mapfile -t alias_list <<< "$aliases"
      if (( ''${#alias_list[@]} > 1 )); then info "Keys in this keystore:"; fi
      KS_ALIAS="$(choose "Key alias" "''${alias_list[@]}")"
    fi
    grep -qxF "$KS_ALIAS" <<< "$aliases" || die "Alias '$KS_ALIAS' is not in $KS_FILE."

    if [[ -z $PMC_KEY_PASS ]]; then
      # A keystore password from the environment: the key uses the same one.
      [[ -n $BUILD_PUBLISH || -n ''${ANDROID_KEYSTORE_PASSWORD:-} ]] \
        || PMC_KEY_PASS="$(ask_secret "Key password (empty = same as keystore)")"
      [[ -n $PMC_KEY_PASS ]] || PMC_KEY_PASS="$PMC_KS_PASS"
    fi

    ok "Keystore: $KS_FILE"
    ok "Alias:    $KS_ALIAS"
  }

  # SHA-256 of the loaded key's certificate
  key_cert_sha() {
    local out
    out="$(keytool -list -v -keystore "$KS_FILE" -alias "$KS_ALIAS" -storepass:env PMC_KS_PASS 2>/dev/null \
           | sed -n 's/^[[:space:]]*SHA256: //p' | sed -n 1p)" || true
    normalize_sha "$out"
  }

  # Warns, and asks, when the loaded key is not the key of the last GitHub
  # release: phones with that release would refuse this one as an update.
  compare_with_published() {
    local mine
    mine="$(key_cert_sha)"
    ok "Key SHA-256: $(pretty_sha "$mine")"
    [[ $PUB_STATE == found ]] || return 0
    if [[ $mine == "$PUB_SHA" ]]; then
      ok "Same key as $PUB_TAG on GitHub — updates will work."
    else
      caution "''${C_ERROR}This key is NOT the key used for $PUB_TAG on GitHub!''${C_RESET}"
      caution "  GitHub:   $(pretty_sha "$PUB_SHA")"
      caution "  This key: $(pretty_sha "$mine")"
      caution "Phones with the old version will refuse to install this update."
      confirm "Use this key anyway?" n || die "Cancelled. Use the key that signed $PUB_TAG."
    fi
  }

  # select_key [key]  -> picks, loads and checks the signing key, once a run:
  #   1. look up the key of the last GitHub release
  #   2. use the given key, or a key from secrets/
  #   3. nothing found and nothing published -> offer to make a new key
  select_key() {
    (( KEY_LOADED )) && return 0
    local key="''${1:-$KEY}" secrets app
    secrets="$(secrets_dir)"
    app="$(project_app_name)"

    step "Signing key"
    check_published_key

    if [[ -z $key && -n $secrets && -d $secrets ]]; then
      key="$(key_in_secrets "$secrets" "$app")"
    fi

    if [[ -z $key ]]; then
      [[ -z $BUILD_PUBLISH ]] || die "Set --key or put the signing key in secrets/ before running build-publish."
      if [[ $PUB_STATE == found ]]; then
        caution "No key in secrets/, but $PUB_TAG on GitHub was signed with a key."
        caution "You need that same key — put it in secrets/ (key.properties or $app.key)."
        key="$(ask "Path to that key (keystore or key.properties)")"
      elif [[ -n $secrets ]]; then
        local default=y
        if [[ $PUB_STATE == unknown ]]; then
          caution "If this app was published before, use that key instead of making a new one."
          default=n
        fi
        if confirm "No signing key found. Create a new one in $secrets?" "$default"; then
          create_key "$secrets" "$app"
          key="$secrets/key.properties"
        else
          key="$(ask "Signing key (keystore or key.properties path)")"
        fi
      else
        key="$(ask "Signing key (keystore or key.properties path)")"
      fi
    fi
    [[ -n $key ]] || die "A signing key is needed."

    load_key "$key"
    compare_with_published
    KEY_LOADED=1
  }

  # ---------------------------------------------------------------- signing

  sign_apk() {
    local in="$1" out="$2" aligned="$WORK/aligned.apk"
    "$(build_tool zipalign)" -p -f 4 "$in" "$aligned"
    "$(build_tool apksigner)" sign \
        --ks "$KS_FILE" --ks-key-alias "$KS_ALIAS" \
        --ks-pass env:PMC_KS_PASS --key-pass env:PMC_KEY_PASS \
        --v4-signing-enabled false \
        --out "$out" "$aligned"
    "$(build_tool apksigner)" verify "$out" >/dev/null || die "Signed APK failed verification: $out"
    ok "Signed APK: $out"
  }

  # Removes an old signature from an AAB, so it can be signed cleanly.
  strip_jar_signature() {
    python3 - "$1" <<'STRIPJAR'
  import re, shutil, sys, zipfile
  path = sys.argv[1]
  tmp = path + ".tmp"
  sig = re.compile(r"^META-INF/(MANIFEST\.MF|[^/]+\.(SF|RSA|DSA|EC))$", re.I)
  with zipfile.ZipFile(path) as src, zipfile.ZipFile(tmp, "w") as dst:
      for item in src.infolist():
          if not sig.match(item.filename):
              dst.writestr(item, src.read(item.filename))
  shutil.move(tmp, path)
  STRIPJAR
  }

  sign_aab() {
    local in="$1" out="$2"
    need jarsigner
    need python3
    [[ $(readlink -f "$in") == $(readlink -f "$out") ]] || cp -f "$in" "$out"
    strip_jar_signature "$out"
    jarsigner -keystore "$KS_FILE" -storepass:env PMC_KS_PASS -keypass:env PMC_KEY_PASS \
              "$out" "$KS_ALIAS" >/dev/null
    ok "Signed AAB: $out"
  }

  sign_file() {
    case "''${1,,}" in
      *.apk) sign_apk "$1" "$2" ;;
      *.aab) sign_aab "$1" "$2" ;;
      *)     die "Only .apk and .aab files can be signed: $1" ;;
    esac
  }

  # ---------------------------------------------------------------- devices

  connected_devices() { adb devices 2>/dev/null | awk 'NR > 1 && $2 == "device" { print $1 }' || true; }

  # wifi_connect  -> a phone connected over Wireless debugging, paired first
  # when it asks for that (Android 11 and newer)
  wifi_connect() {
    local addr pair code out
    info "On the phone: Developer options → Wireless debugging shows its IP address and port."
    addr="$(ask "Address (ip:port)")"
    [[ -n $addr ]] || die "Cancelled."
    out="$(adb connect "$addr" 2>&1 || true)"
    if [[ $out == *"connected to"* && $out != *fail* ]]; then
      ok "Connected to $addr"
      return 0
    fi
    caution "Could not connect: $out"
    confirm "Pair with the phone first (Wireless debugging → Pair device with pairing code)?" y || die "Cancelled."
    pair="$(ask "Pairing address (the ip:port shown with the code)")"
    code="$(ask "Pairing code")"
    adb pair "$pair" "$code" >&2 || die "Pairing failed."
    out="$(adb connect "$addr" 2>&1 || true)"
    [[ $out == *"connected to"* && $out != *fail* ]] || die "Could not connect to $addr: $out"
    ok "Connected to $addr"
  }

  # no_device  -> waits for a phone, or connects one over Wi-Fi
  no_device() {
    local waiting choice tries=0
    waiting="$(adb devices 2>/dev/null | awk 'NR > 1 && $2 == "unauthorized" { print $1 }' || true)"
    if [[ -n $waiting ]]; then
      caution "$waiting is waiting for you: allow USB debugging on the phone's screen."
      info "Waiting…  ''${C_DIM}(Ctrl+C to stop)''${C_RESET}"
      while [[ -z $(connected_devices) ]] && (( tries < 120 )); do
        sleep 1
        tries=$((tries + 1))
      done
      return 0
    fi
    caution "No phone or emulator is connected."
    choice="$(choose "What now?" "Wait for a phone (plug it in, with USB debugging on)" \
                                 "Connect one over Wi-Fi (Wireless debugging)")"
    case "$choice" in
      Wait*)
        info "Waiting…  ''${C_DIM}(Ctrl+C to stop)''${C_RESET}"
        adb wait-for-device
        sleep 1 ;;
      *) wifi_connect ;;
    esac
  }

  # pick_device [device]  -> DEVICE: the one asked for (or PMC_ANSWER_DEVICE),
  # the only one there is, or a choice; with none, waits for one or connects
  # one over Wi-Fi
  DEVICE=""
  pick_device() {
    local wanted="''${1:-''${PMC_ANSWER_DEVICE:-}}" devices d picked
    local -a items=()
    need adb
    devices="$(connected_devices)"
    if [[ -n $wanted ]]; then
      grep -qxF "$wanted" <<< "$devices" || die "Device '$wanted' is not connected. Connected: ''${devices:-none}"
      DEVICE="$wanted"
      return 0
    fi
    while [[ -z $devices ]]; do
      no_device
      devices="$(connected_devices)"
    done
    while read -r d; do
      items+=("$d  ($(adb -s "$d" shell getprop ro.product.model </dev/null 2>/dev/null | tr -d '\r'))")
    done <<< "$devices"
    if (( ''${#items[@]} > 1 )); then
      prompt_has_tty || die "No terminal to ask on: which of the connected devices (give it as PMC_ANSWER_DEVICE=<serial>)"
      info "Connected devices:"
    fi
    picked="$(choose "Device" "''${items[@]}")"
    DEVICE="''${picked%% *}"
  }

  # apk_for_device <device>  -> the debug APK this device runs best: the first
  # of its ABIs (ro.product.cpu.abilist) there is an APK for, else one for
  # every ABI, else the first
  apk_for_device() {
    local device="$1" abi line path a v
    local -a lines=() abis=()
    mapfile -t lines < <(app_apks debug)
    if (( ''${#lines[@]} == 0 )); then return 0; fi
    IFS=, read -r -a abis <<< "$(adb -s "$device" shell getprop ro.product.cpu.abilist </dev/null 2>/dev/null | tr -d '\r')"
    for abi in "''${abis[@]}" ""; do
      for line in "''${lines[@]}"; do
        IFS="$SEP" read -r path a v <<< "$line"
        if [[ $a == "$abi" ]]; then
          printf '%s\n' "$path"
          return 0
        fi
      done
    done
    printf '%s\n' "''${lines[0]%%"$SEP"*}"
  }

  # install_apk <device> <apk>  -> installed, or past the usual refusals: a
  # different signing key (uninstall first) or an older version (allow it)
  install_apk() {
    local device="$1" apk="$2" out
    memory_scope
    if out="$(adb -s "$device" install -r "$apk" 2>&1)"; then
      ok "Installed $(basename "$apk")"
      return 0
    fi
    case "$out" in
      *INSTALL_FAILED_UPDATE_INCOMPATIBLE* | *"signatures do not match"*)
        caution "The $APP_ID on the device is signed with another key, so it can't be updated."
        confirm "Uninstall it (its data on the device is lost) and install this one?" n || die "Cancelled."
        adb -s "$device" uninstall "$APP_ID" >/dev/null 2>&1 || true
        out="$(adb -s "$device" install "$apk" 2>&1)" || die "Install failed: $out" ;;
      *INSTALL_FAILED_VERSION_DOWNGRADE*)
        caution "The $APP_ID on the device is a newer version than this build."
        confirm "Install this older one over it (keeps its data)?" y || die "Cancelled."
        out="$(adb -s "$device" install -r -d "$apk" 2>&1)" || die "Install failed: $out" ;;
      *) die "Install failed: $out" ;;
    esac
    ok "Installed $(basename "$apk")"
  }

  # ---------------------------------------------------------------- F-Droid, after a release
  #
  # Once a version is out on GitHub, two more places can take it:
  #
  #   your repository  your own F-Droid repository: the folder
  #                    pmc.fdroidRepo names (~/Opt/fdroid-repo), published by
  #                    the scripts/publish-apk-release of one of your projects
  #                    (the one naming PMC_FDROID_REPO), with one
  #                    apps/<app>.conf and .yml per app. The version goes in,
  #                    or the app itself first when it is not there.
  #   F-Droid          f-droid.org, through a merge request on fdroiddata, sent
  #                    by the F-Droid wizard with its own settings (its
  #                    fdroiddata clone, your fork). Your merge request for the
  #                    app, when one is still open, is found by itself, and the
  #                    new version goes into it.

  WIZARD_DIR="''${XDG_CONFIG_HOME:-$HOME/.config}/storepublisher"

  # wizard_setting <NAME> [app]  -> one of the F-Droid wizard's saved answers:
  # this app's own (its task: GLUSER, LICENSE, FDROIDDATA, …), else — unless
  # only the app's will do — the ones kept for every app (last.conf:
  # SAVED_GLUSER, SAVED_FDROIDDATA, …)
  wizard_setting() {
    local v="" task="$WIZARD_DIR/tasks/fdroid-$APP_ID.conf"
    if [[ -n $APP_ID && -f $task ]]; then v="$(sed -n "s/^REM\[$1\]=//p" "$task" | sed -n 1p)"; fi
    if [[ -z $v && ''${2:-} != app && -f $WIZARD_DIR/last.conf ]]; then
      v="$(sed -n "s/^SAVED_$1=//p" "$WIZARD_DIR/last.conf" | sed -n 1p)"
    fi
    # Written with printf %q: quotes around an empty one, a backslash before a space.
    v="''${v#\'}"
    v="''${v%\'}"
    printf '%s\n' "''${v//\\/}"
  }

  # norm_url <git or web url>  -> host/owner/repo: the same for a repository's
  # ssh and https addresses
  norm_url() {
    local u="''${1,,}"
    u="''${u#*://}"
    u="''${u#*@}"
    u="''${u/://}"
    u="''${u%/}"
    printf '%s\n' "''${u%.git}"
  }

  # recipe_field <recipe> <Field>  -> a top-level field of an F-Droid recipe
  recipe_field() { sed -n "s/^$2:[[:space:]]*//p" <<< "$1" | sed -n 1p; }

  # recipe_categories <recipe>  -> its categories, comma separated
  recipe_categories() {
    awk '/^Categories:/ { on = 1; next }
         on && /^[[:space:]]*-/ { sub(/^[[:space:]]*-[[:space:]]*/, ""); out = out (out ? ", " : "") $0; next }
         on { exit }
         END { print out }' <<< "$1"
  }

  # recipe_versions <recipe>  -> the versionNames of its build entries
  recipe_versions() {
    sed -nE "s/^[[:space:]]*-?[[:space:]]*versionName:[[:space:]]*['\"]?([^'\"]+)['\"]?[[:space:]]*\$/\\1/p" <<< "$1"
  }

  FD_LOOKED=0
  FD_OUT=""          # the newest version f-droid.org has out
  FD_RECIPE=""       # the app's recipe: fdroiddata's master, or your merge request's branch
  FD_RECIPE_FROM=""
  FD_MR_IID=""       # your merge request for the app that is still open
  FD_MR_URL=""
  FD_MR_TITLE=""
  FD_MR_DRAFT=""
  FD_MR_BRANCH=""

  # fdroid_lookup  -> where this app stands with F-Droid (FD_*), once a run.
  # Your merge request is found among the open ones of your GitLab user (the
  # F-Droid wizard's, or glab's): the one whose branch is the app id, or
  # starts with it (the wizard names its branches so).
  fdroid_lookup() {
    local user line spid ref
    if (( FD_LOOKED )) || [[ -z $APP_ID ]]; then return 0; fi
    FD_LOOKED=1
    FD_OUT="$(curl -fsS --max-time 20 "https://f-droid.org/api/v1/packages/$APP_ID" 2>/dev/null \
              | jq -r '.packages[0].versionName // empty' 2>/dev/null || true)"
    FD_RECIPE="$(curl -fsS --max-time 20 "https://gitlab.com/fdroid/fdroiddata/-/raw/master/metadata/$APP_ID.yml" 2>/dev/null || true)"
    if [[ -n $FD_RECIPE ]]; then FD_RECIPE_FROM="fdroiddata's master"; fi

    user="$(wizard_setting GLUSER)"
    if [[ -z $user ]] && command -v glab >/dev/null 2>&1; then
      user="$(glab api user 2>/dev/null | jq -r '.username // empty' 2>/dev/null || true)"
    fi
    local query="author_username=$user"
    if [[ -z $user ]]; then query="source_branch=$APP_ID"; fi
    # shellcheck disable=SC2016 # $id and $sep are jq's
    line="$(curl -fsS --max-time 20 \
              "https://gitlab.com/api/v4/projects/fdroid%2Ffdroiddata/merge_requests?state=opened&per_page=100&$query" 2>/dev/null \
            | jq -r --arg id "$APP_ID" --arg sep "$SEP" '
                [.[] | select(.source_branch == $id or (.source_branch | startswith($id + "-")))][0] // empty
                | [(.iid | tostring), .web_url, .title, (.draft | tostring), .source_branch, (.source_project_id | tostring)]
                | join($sep)' 2>/dev/null || true)"
    if [[ -z $line ]]; then return 0; fi
    IFS="$SEP" read -r FD_MR_IID FD_MR_URL FD_MR_TITLE FD_MR_DRAFT FD_MR_BRANCH spid <<< "$line"
    # A new app is in no recipe on master yet: its merge request's branch has it.
    if [[ -z $FD_RECIPE ]]; then
      # shellcheck disable=SC2016 # $b is jq's
      ref="$(jq -rn --arg b "$FD_MR_BRANCH" '$b | @uri')"
      FD_RECIPE="$(curl -fsS --max-time 20 \
                     "https://gitlab.com/api/v4/projects/$spid/repository/files/metadata%2F$APP_ID.yml/raw?ref=$ref" 2>/dev/null || true)"
      if [[ -n $FD_RECIPE ]]; then FD_RECIPE_FROM="your merge request's branch"; fi
    fi
    return 0
  }

  OWN_REPO=""     # your F-Droid repository: the folder with apps/ and config.yml
  OWN_SCRIPT=""   # the script that publishes it
  OWN_LOOKED=0

  # find_own_repo  -> OWN_REPO and OWN_SCRIPT: the folder PMC_FDROID_REPO
  # names (pmc.fdroidRepo, ~/Opt/fdroid-repo), when it has apps/, and the
  # project script that publishes it
  find_own_repo() {
    local script
    if (( OWN_LOOKED )); then return 0; fi
    OWN_LOOKED=1
    if [[ ! -d $PMC_FDROID_REPO/apps ]]; then return 0; fi
    script="$(repo_script release)"
    if [[ -z $script ]]; then
      caution "No project has a scripts/publish-apk-release that publishes $PMC_FDROID_REPO (one naming PMC_FDROID_REPO)."
      return 0
    fi
    OWN_REPO="''${PMC_FDROID_REPO%/}"
    OWN_SCRIPT="$script"
  }

  # own_app_conf  -> this app's apps/<app>.conf in your repository, if it has one
  own_app_conf() {
    grep -lxF "APP_ID=$APP_ID" "$OWN_REPO"/apps/*.conf 2>/dev/null | sed -n 1p || true
  }

  # own_value <apps/app.conf> <NAME>  -> one of an app's settings
  own_value() {
    sed -n "s/^$2=//p" "$1" | sed -n 1p | sed -E "s/^'(.*)'\$/\\1/; s/^\"(.*)\"\$/\\1/"
  }

  # assets_for <version> <old ASSETS> <apk>...  -> an ASSETS line for these
  # APKs, the version written {v}: the ones per ABI (those the old line had,
  # when it named any), else the one there is. A universal APK never goes in
  # beside ones per ABI: they share a versionCode, and the repository keeps one
  # file per versionCode.
  assets_for() {
    local version="$1" old="$2" f name abi out="" mark='{v}'
    local -a split=() single=() olds=() want=() pick=()
    shift 2
    for f in "$@"; do
      name="$(basename "$f")"
      if [[ -n $(abi_in_name "$name") ]]; then split+=("$name"); else single+=("$name"); fi
    done
    if (( ''${#split[@]} )); then
      pick=("''${split[@]}")
      read -r -a olds <<< "$old"
      for f in "''${olds[@]}"; do
        abi="$(abi_in_name "$f")"
        if [[ -n $abi ]]; then want+=("$abi"); fi
      done
      if (( ''${#want[@]} )); then
        pick=()
        for name in "''${split[@]}"; do
          if in_list "$(abi_in_name "$name")" "''${want[@]}"; then pick+=("$name"); fi
        done
        if (( ''${#pick[@]} == 0 )); then pick=("''${split[@]}"); fi
      fi
    else
      pick=("''${single[0]}")
    fi
    for name in "''${pick[@]}"; do out+="''${out:+ }''${name/"$version"/$mark}"; done
    printf '%s\n' "$out"
  }

  # own_assets_check <conf> <version> <tag> <apk>...  -> OWN_OK=1 when the
  # publish script will find this release's APKs: its TAG names this tag, and
  # every name in its ASSETS is a file of the release — or ASSETS is changed to
  # name them, when you say so
  OWN_OK=0
  own_assets_check() {
    local conf="$1" version="$2" tag="$3" pattern assets a new mark='{v}'
    local -a names=() olds=() missing=()
    shift 3
    OWN_OK=0
    for a in "$@"; do names+=("$(basename "$a")"); done
    pattern="$(own_value "$conf" TAG)"
    if [[ ''${pattern//"$mark"/$version} != "$tag" ]]; then
      caution "$(basename "$conf") takes the release tagged ''${pattern//"$mark"/$version}, not $tag: not published there."
      return 0
    fi
    assets="$(own_value "$conf" ASSETS)"
    read -r -a olds <<< "$assets"
    for a in "''${olds[@]}"; do
      if ! in_list "''${a//"$mark"/$version}" "''${names[@]}"; then missing+=("''${a//"$mark"/$version}"); fi
    done
    if (( ''${#missing[@]} == 0 )); then
      OWN_OK=1
      return 0
    fi
    caution "$(basename "$conf") takes ''${missing[*]} from the release, which has ''${names[*]}."
    new="$(assets_for "$version" "$assets" "$@")"
    if confirm "Change its ASSETS to '$new'?" y; then
      sed -i -E "s|^ASSETS=.*|ASSETS='$new'|" "$conf"
      ok "$(basename "$conf"): ASSETS='$new'"
      OWN_OK=1
    fi
  }

  # spdx_license  -> the SPDX id of the project's licence file, for the common ones
  spdx_license() {
    local f text
    for f in LICEN[CS]E* COPYING* Lisence*; do
      if [[ ! -f $f ]]; then continue; fi
      text="$(head -n 40 "$f" | tr -s '[:space:]' ' ')"
      case "''${text,,}" in
        *"gnu affero general public license"*) echo AGPL-3.0-only ;;
        *"gnu lesser general public license"*"version 2.1"*) echo LGPL-2.1-only ;;
        *"gnu lesser general public license"*) echo LGPL-3.0-only ;;
        *"gnu general public license"*"version 2,"*) echo GPL-2.0-only ;;
        *"gnu general public license"*) echo GPL-3.0-only ;;
        *"mozilla public license"*) echo MPL-2.0 ;;
        *"apache license"*) echo Apache-2.0 ;;
        *"mit license"* | *"permission is hereby granted, free of charge"*) echo MIT ;;
        *"neither the name"*) echo BSD-3-Clause ;;
        *"redistribution and use in source and binary forms"*) echo BSD-2-Clause ;;
        *"unlicense"* | *"free and unencumbered software"*) echo Unlicense ;;
        *"eclipse public license"*) echo EPL-2.0 ;;
        *) continue ;;
      esac
      return 0
    done
    return 0
  }

  # own_repo_add <version> <tag> <apk>...  -> apps/<name>.conf and .yml for
  # this app in your repository (OWN_NAME), as the ones there are written:
  # from F-Droid's recipe when it has one, the F-Droid wizard's answers, the
  # release and the project. OWN_NAME stays empty when it can't be added.
  OWN_NAME=""
  own_repo_add() {
    local version="$1" tag="$2" top listing cert assets name cats license author email web c mark='{v}'
    local -a list=()
    shift 2
    OWN_NAME=""
    top="$(git rev-parse --show-toplevel)"
    # The repository shows the app with the store listing at the release tag.
    listing="$(git -C "$top" ls-tree -r --name-only "$tag" 2>/dev/null \
               | sed -nE 's#^(.*)/en-US/(title|short_description|full_description)\.txt$#\1#p' | sort -u | sed -n 1p || true)"
    if [[ -z $listing ]]; then
      caution "$tag has no store listing (fastlane/metadata/android/en-US: title.txt, short_description.txt, full_description.txt)."
      info "The repository shows the app with it: add one, and publish the next version there."
      return 0
    fi
    cert="$(cert_sha "$1")"
    if [[ -z $cert ]]; then
      caution "$(basename "$1") is not signed: the repository takes only signed APKs."
      return 0
    fi
    assets="$(assets_for "$version" "" "$@")"
    while true; do
      name="$(ask "Its name in the repository (apps/<name>.conf)" "$(slugify "$APP_LABEL")")"
      if [[ ! $name =~ ^[a-z0-9][a-z0-9._-]*$ ]]; then
        caution "Lower-case letters, numbers and . _ - only."
      elif [[ -e $OWN_REPO/apps/$name.conf ]]; then
        caution "apps/$name.conf is another app's."
      else
        break
      fi
    done

    # The store details: F-Droid's recipe when it has the app, else the
    # wizard's answers and the project, and what is left is asked.
    cats="$(recipe_categories "$FD_RECIPE")"
    while [[ -z $cats ]]; do
      info "Categories, as F-Droid names them: Internet, Browser, Reading, Bookmark, Multimedia, System, App Manager, Security, Connectivity, …"
      cats="$(ask "Categories (comma separated)")"
    done
    license="$(recipe_field "$FD_RECIPE" License)"
    if [[ -z $license ]]; then license="$(wizard_setting LICENSE app)"; fi
    if [[ -z $license ]]; then license="$(spdx_license)"; fi
    license="$(ask "License (an SPDX id)" "$license")"
    while [[ -z $license ]]; do license="$(ask "License (an SPDX id, like GPL-3.0-only)")"; done
    author="$(recipe_field "$FD_RECIPE" AuthorName)"
    if [[ -z $author ]]; then author="$(wizard_setting AUTHORNAME)"; fi
    if [[ -z $author ]]; then author="$(git config user.name 2>/dev/null || true)"; fi
    author="$(ask "Author name" "$author")"
    email="$(recipe_field "$FD_RECIPE" AuthorEmail)"
    if [[ -z $email ]]; then email="$(wizard_setting AUTHOREMAIL)"; fi
    web="$(recipe_field "$FD_RECIPE" WebSite)"

    {
      printf '# %s. Read by scripts/%s; {v} stands for the version being published.\n' "$APP_LABEL" "$(basename "$OWN_SCRIPT")"
      printf '# Added by pmc on %s.\n' "$(date +%F)"
      printf 'APP_ID=%s\n' "$APP_ID"
      printf 'GITHUB=%s\n' "$GH_REPO"
      printf "TAG='%s'\n" "''${tag/"$version"/$mark}"
      printf '# The checkout releases are made from, and where the store listing is in it.\n'
      printf 'SOURCE=%s\n' "$(conf_path "$top")"
      printf "LISTINGS='%s'\n" "$listing"
      printf "# The release's APKs: taken from LOCAL_DIR when they are there, otherwise downloaded from the GitHub release.\n"
      printf "ASSETS='%s'\n" "$assets"
      printf 'LOCAL_DIR=%s\n' "$(conf_path "''${OUTPUT:-$(default_output_dir)}")"
      printf '# SHA-256 of the certificate every APK of the app must be signed with.\n'
      printf 'RELEASE_CERT=%s\n' "$cert"
    } > "$OWN_REPO/apps/$name.conf"
    IFS=, read -r -a list <<< "$cats"
    {
      printf 'Categories:\n'
      for c in "''${list[@]}"; do
        c="$(sed 's/^[[:space:]]*//; s/[[:space:]]*$//' <<< "$c")"
        if [[ -n $c ]]; then printf '  - %s\n' "$c"; fi
      done
      printf 'License: %s\n' "$license"
      printf 'AuthorName: %s\n' "$author"
      if [[ -n $email ]]; then printf 'AuthorEmail: %s\n' "$email"; fi
      if [[ -n $web ]]; then printf 'WebSite: %s\n' "$web"; fi
      printf 'SourceCode: https://github.com/%s\n' "$GH_REPO"
      printf 'IssueTracker: https://github.com/%s/issues\n' "$GH_REPO"
      printf 'Changelog: https://github.com/%s/releases\n' "$GH_REPO"
      printf '\nAutoName: %s\n' "$APP_LABEL"
    } > "$OWN_REPO/apps/$name.yml"
    ok "Added apps/$name.conf and apps/$name.yml:"
    sed 's/^/      │ /' "$OWN_REPO/apps/$name.conf" "$OWN_REPO/apps/$name.yml" >&2
    OWN_NAME="$name"
  }

  # own_repo_step <version> <tag> <file>...  -> the release in your own
  # F-Droid repository: its version published there, or the app added first
  # when it is not in it yet
  own_repo_step() {
    local version="$1" tag="$2" conf name f
    local -a apks=()
    shift 2
    find_own_repo
    if [[ -z $OWN_REPO ]]; then return 0; fi
    for f in "$@"; do
      if [[ ''${f,,} == *.apk ]]; then apks+=("$f"); fi
    done
    step "Your F-Droid repository"
    info "Repository: $OWN_REPO"
    if (( ''${#apks[@]} == 0 )) || [[ -z $APP_ID ]]; then
      info "This release has no APK, which is what the repository serves: nothing to add."
      return 0
    fi
    # The script takes the release from its GitHub tag (the APKs, the store
    # listing at that commit).
    # build-publish has just uploaded this exact set of files to GitHub.
    if [[ -z $BUILD_PUBLISH ]] && [[ -z $(git ls-remote --tags origin "refs/tags/$tag" 2>/dev/null) ]]; then
      caution "There is no tag $tag on GitHub, which the repository takes the release from: publish to GitHub too."
      return 0
    fi
    conf="$(own_app_conf)"
    if [[ -n $conf ]]; then
      name="$(basename "$conf" .conf)"
      ok "$APP_LABEL is in it: apps/$name.conf"
      own_assets_check "$conf" "$version" "$tag" "''${apks[@]}"
      if (( ! OWN_OK )); then
        [[ -z $BUILD_PUBLISH ]] || die "The repository settings do not match this build."
        return 0
      fi
    else
      [[ -z $BUILD_PUBLISH ]] || die "Configure the app first with pmc publish repo."
      info "$APP_LABEL ($APP_ID) is not in it yet: it is added."
      own_repo_add "$version" "$tag" "''${apks[@]}"
      if [[ -z $OWN_NAME ]]; then return 0; fi
      name="$OWN_NAME"
    fi

    step "Publishing $version to your F-Droid repository"
    info "''${C_DIM}$OWN_SCRIPT, for $name $version''${C_RESET}"
    if run_script -q "$OWN_SCRIPT" PMC_ANSWER_APP="$name" PMC_ANSWER_VERSION="$version" PMC_ANSWER_UPLOAD=y \
        PMC_ANSWER_TAG="$tag" PMC_ANSWER_FILES="$(printf '%s\n' "''${apks[@]}")"; then
      ok "$APP_LABEL $version is in your F-Droid repository"
    else
      [[ -z $BUILD_PUBLISH ]] || die "Publishing to your F-Droid repository failed."
      caution "The publish script stopped (see above). To run it again: pmc publish repo (or $OWN_SCRIPT)"
    fi
  }

  # fdroid_built_elsewhere  -> success when F-Droid's recipe for the app
  # builds another repository than this one (Dejavu's: dejavubuild)
  fdroid_built_elsewhere() {
    local recipe_repo here
    recipe_repo="$(recipe_field "$FD_RECIPE" Repo)"
    here="$(git remote get-url origin 2>/dev/null || true)"
    [[ -n $recipe_repo && -n $here && $(norm_url "$recipe_repo") != "$(norm_url "$here")" ]]
  }

  TEST_REPO=""     # your test repository: an F-Droid repository testers add
  TEST_SCRIPT=""   # the script that publishes it
  TEST_LOOKED=0

  # find_test_repo  -> TEST_REPO and TEST_SCRIPT: the folder
  # PMC_FDROID_TEST_REPO names (pmc.fdroidTestRepo, ~/Opt/fdroid-test-repo),
  # when the project script that publishes it publishes this app (its APP_ID=
  # line, Dejavu Test's com.byarchitect.dejavu.test)
  find_test_repo() {
    local script
    if (( TEST_LOOKED )); then return 0; fi
    TEST_LOOKED=1
    if [[ ! -d $PMC_FDROID_TEST_REPO ]]; then return 0; fi
    script="$(repo_script test)"
    if [[ -n $script ]]; then
      TEST_REPO="''${PMC_FDROID_TEST_REPO%/}"
      TEST_SCRIPT="$script"
    fi
    return 0
  }

  # test_repo_step <file>...  -> the build in your test repository, with the
  # release notes as its what's new (notes/<version>.txt) when it has none
  test_repo_step() {
    local f note_file text
    local -a apks=()
    step "Test repository"
    info "Repository: $TEST_REPO"
    for f in "$@"; do
      if [[ ''${f,,} == *.apk ]]; then apks+=("$f"); fi
    done
    if (( ''${#apks[@]} == 0 )); then
      info "No APK among the files: nothing for the test repository."
      return 0
    fi
    note_file="$TEST_REPO/notes/$VERSION_NAME.txt"
    if [[ -f $note_file ]]; then
      ok "What's new: $note_file"
    elif [[ -n $NOTES && -s $NOTES ]]; then
      text="$(plain_notes < "$NOTES")"
      if [[ -n $text ]]; then
        mkdir -p "$TEST_REPO/notes"
        printf '%s\n' "$text" > "$note_file"
        ok "What's new, from the release notes: $note_file"
      fi
    fi
    step "Publishing $VERSION_NAME to the test repository"
    info "''${C_DIM}$TEST_SCRIPT, for ''${apks[*]}''${C_RESET}"
    if run_script -q "$TEST_SCRIPT" PMC_ANSWER_FILES="$(printf '%s\n' "''${apks[@]}")" PMC_ANSWER_UPLOAD=y \
        PMC_ANSWER_VERSION="$VERSION_NAME" PMC_ANSWER_TAG="$RELEASE_TAG"; then
      ok "$APP_LABEL $VERSION_NAME is in the test repository"
    else
      [[ -z $BUILD_PUBLISH ]] || die "Publishing to the test repository failed."
      caution "The publish script stopped (see above). To run it again: pmc publish testrepo (or $TEST_SCRIPT)"
    fi
  }

  # fdroid_step <version>  -> where the app stands on F-Droid, then the version
  # offered to it with the F-Droid wizard: into your open merge request, a new
  # update, or the app's first submission
  fdroid_step() {
    local version="$1" recipe_repo how known=0 draft=""
    local -a args=() versions=()
    if [[ -z $FDROID_SUBMIT || ! -x $FDROID_SUBMIT || -z $APP_ID ]]; then return 0; fi
    step "F-Droid"
    fdroid_lookup
    if [[ -n $FD_OUT ]]; then ok "On F-Droid: $FD_OUT"; else info "Not out on F-Droid."; fi
    if [[ -n $FD_MR_IID ]]; then
      if [[ $FD_MR_DRAFT == true ]]; then draft=" (a draft)"; fi
      ok "Your merge request !$FD_MR_IID is open: $FD_MR_TITLE$draft"
      info "  $FD_MR_URL"
    elif [[ -n $FD_RECIPE ]]; then
      info "In fdroiddata, with no merge request of yours open: an update opens one."
    fi
    if [[ -n $FD_OUT || -n $FD_RECIPE || -n $FD_MR_IID ]]; then known=1; fi

    mapfile -t versions < <(recipe_versions "$FD_RECIPE")
    recipe_repo="$(recipe_field "$FD_RECIPE" Repo)"
    if fdroid_built_elsewhere; then
      # The wizard writes recipes that build the app's own repository.
      caution "F-Droid builds $APP_LABEL from $recipe_repo, not from this repository:"
      info "its recipe ($FD_RECIPE_FROM) is updated where that is built."
      confirm "Run the F-Droid wizard on this repository anyway?" n || return 0
    elif in_list "$version" "''${versions[@]}"; then
      ok "$version is in its recipe already ($FD_RECIPE_FROM)."
      return 0
    elif (( ! known )); then
      info "$APP_LABEL is not on F-Droid, nor in a merge request of yours: the wizard submits it."
    fi

    args=(--repo "$(git rev-parse --show-toplevel)" --app "$APP_ID")
    if (( known )); then
      how="$(choose "How should the F-Droid wizard go?" \
               "step by step: it shows each part and asks" \
               "by itself (--yes): it takes what it finds, and stops only on a problem")"
      if [[ $how == by* ]]; then args+=(--yes); fi
    fi
    step "The F-Droid wizard"
    info "''${C_DIM}its own settings: fdroiddata in $(wizard_setting FDROIDDATA), your fork $(wizard_setting FORKURL)''${C_RESET}"
    "$FDROID_SUBMIT" "''${args[@]}" || caution "The F-Droid wizard stopped. To run it again: pmc fdroid ''${args[*]}"
  }

  # ---------------------------------------------------------------- project scripts
  #
  # A project can do a step its own way, with a script in its scripts/ folder
  # (<projects>/<name>/scripts, or the repository's own scripts/) named for
  # what it does, never for the app:
  #
  #   <action>-<kind>-<variant>  build-apk-release, build-apk-test,
  #                              run-apk-debug, build-ios-debug,
  #                              build-xpi-release, publish-web-release
  #   test-<kind>-<what>         test-apk-unit, test-xpi-e2e: its checks
  #
  # pmc runs a build- or run- script in place of its own build or run, and
  # offers a publish- script as one more place to publish to (an Android
  # app's publish-apk-release and publish-apk-test, naming PMC_FDROID_REPO and
  # PMC_FDROID_TEST_REPO, publish your F-Droid repository and test
  # repository). Scripts take no options: they ask what they need, with pmc's
  # own questions, loading pmc as a library (after checking it is new enough:
  # an older pmc, loaded, only prints its help) —
  #
  #   pmc_lib="$(command -v pmc || true)"
  #   grep -qs PMC_AS_LIB "$pmc_lib" || { echo "needs pmc 1.5" >&2; exit 1; }
  #   PMC_AS_LIB=1 source "$pmc_lib"
  #   pmc_script "Build release"
  #
  # — and what pmc knows already it hands them as PMC_* settings (the
  # version, the device, the files: PMC_ANSWER_*), so nothing is asked twice.
  # The same settings run a script without questions. The rules, and a
  # template: <projects>/Common/docs/project-scripts.md.

  # script_dirs  -> where this project's scripts are: <projects>/<name>/scripts,
  # then the repository's own scripts/
  script_dirs() {
    local root top
    root="$(projects_root)"
    if [[ -n $root && -d $root/scripts ]]; then printf '%s\n' "$root/scripts"; fi
    top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
    if [[ -n $top && -d $top/scripts && $top != "$root" ]]; then printf '%s\n' "$top/scripts"; fi
    return 0
  }

  # project_scripts  -> every script in them: not notes (README.md), settings,
  # nor a helper the others load (lib-*)
  project_scripts() {
    local dir
    while IFS= read -r dir; do
      find "$dir" -maxdepth 1 -type f ! -name '.*' ! -name 'lib-*' ! -name '*.md' ! -name '*.txt' \
        ! -name '*.pyc' ! -name '*.conf' ! -name '*.json' -printf '%p\n' 2>/dev/null | LC_ALL=C sort
    done < <(script_dirs)
  }

  # find_script <action> <kind> [variant]  -> the project's script for that
  # step: <action>-<kind>-<variant>, with an ending (.sh, .py) or none
  find_script() {
    local name="$1-$2''${3:+-$3}" f n
    while IFS= read -r f; do
      n="$(basename "$f")"
      if [[ $n == "$name" || ''${n%.*} == "$name" ]]; then
        printf '%s\n' "$f"
        return 0
      fi
    done < <(project_scripts)
    return 0
  }

  # script_steps <action> [kind]  -> <kind>-<variant> of each script for that
  # action (build-xpi-release.sh -> xpi-release)
  script_steps() {
    local f n
    while IFS= read -r f; do
      n="$(basename "$f")"
      n="''${n%.*}"
      if [[ $n == "$1"-*-* && ( -z ''${2:-} || $n == "$1-$2"-* ) ]]; then printf '%s\n' "''${n#"$1"-}"; fi
    done < <(project_scripts)
  }

  # script_kinds [action]  -> the kinds the project's build-, run- and
  # publish- scripts (or only the ones for that action) are for: apk, xpi, …
  script_kinds() {
    local a
    local -a actions=(build run publish)
    if [[ -n ''${1:-} ]]; then actions=("$1"); fi
    for a in "''${actions[@]}"; do script_steps "$a"; done | cut -d- -f1 | awk 'NF && !seen[$0]++'
  }

  # publish_scripts <kind>  -> the project's publish-<kind>-* scripts
  publish_scripts() {
    local s
    while IFS= read -r s; do
      case "$BUILD_PUBLISH:''${s#*-}" in
        test:test*) ;;
        test:* | release:test* | release:debug*) continue ;;
      esac
      find_script publish "''${s%%-*}" "''${s#*-}"
    done < <(script_steps publish "$1" | awk '!seen[$0]++')
  }

  # script_description <script>  -> what it does: the first line of the
  # comment at its top (after #!), or of a Python script's docstring
  script_description() {
    awk 'NR == 1 && /^#!/ { next }
         doc { sub(/^[[:space:]]+/, ""); sub(/"""[[:space:]]*$/, ""); if ($0 != "") { print; exit } next }
         /^[[:space:]]*$/ || /^# -\*-/ { next }
         /^#/ { sub(/^#+[[:space:]]*/, ""); if ($0 != "") { print; exit } next }
         /^"""/ { sub(/^"""[[:space:]]*/, ""); sub(/"""[[:space:]]*$/, ""); if ($0 != "") { print; exit } doc = 1; next }
         { exit }' "$1" 2>/dev/null | cut -c1-120
  }

  # run_script [-q] <script> [NAME=value]...  -> the project's script, run
  # where pmc is (the project folder it entered), with these settings and
  # pmc's options handed over; -q: without a step line of its own
  run_script() {
    local quiet=0 script desc key
    local -a settings=() invoke=()
    if [[ $1 == -q ]]; then quiet=1; shift; fi
    script="$1"
    shift
    memory_scope "$script"
    if (( ! quiet )); then
      step "$(basename "$script")  ''${C_DIM}the project's own script''${C_RESET}"
      desc="$(script_description "$script")"
      if [[ -n $desc ]]; then info "$desc"; fi
    fi
    settings=(PMC_PROJECT_SHOWN="$PWD")
    if [[ -n $OUTPUT ]]; then settings+=(PMC_OUTPUT="$OUTPUT"); fi
    if [[ -n $KEY ]]; then
      # A path typed where pmc started means the same to the script.
      key="$KEY"
      if [[ -e $(full_path "$KEY") ]]; then key="$(full_path "$KEY")"; fi
      settings+=(PMC_KEY="$key")
    fi
    if [[ -n $MODULE ]]; then settings+=(PMC_MODULE="$MODULE"); fi
    if [[ -n $FLAVOR_OPT ]]; then settings+=(PMC_FLAVOR="$FLAVOR_OPT"); fi
    if [[ -n $MEMORY_MAX ]]; then settings+=(PMC_MEMORY="$MEMORY_MAX")
    elif [[ -n $MEMORY_OPT ]]; then settings+=(PMC_MEMORY="$MEMORY_OPT"); fi
    local rc=0
    case "$script" in
      *.py) invoke=(python3) ;;
      *) if [[ ! -x $script ]]; then invoke=(bash); fi ;;
    esac
    if [[ -n $BUILD_PUBLISH ]]; then
      # A project script may open /dev/tty itself, even with stdin closed.
      settings+=(PMC_BUILD_PUBLISH="$BUILD_PUBLISH")
      if [[ $(basename "$script") == publish-* ]]; then settings+=(PMC_ANSWER_UPLOAD=y); fi
      setsid --wait env "''${settings[@]}" "$@" "''${invoke[@]}" "$script" </dev/null || rc=$?
    else
      env "''${settings[@]}" "$@" "''${invoke[@]}" "$script" || rc=$?
    fi
    # A script that stops without a word (a failing command under set -e)
    # would otherwise just drop back to the prompt.
    if (( rc != 0 && rc != 130 )); then caution "$(basename "$script") stopped (exit code $rc)."; fi
    return "$rc"
  }

  # pmc_script "<title>"  -> a project script set up the way pmc runs: the
  # settings pmc handed over (PMC_*), SCRIPT_HOME (the folder its scripts/
  # folder is in: <projects>/<name>), scratch space ($WORK, removed at the
  # end; a script that sets an EXIT trap of its own removes it there) and its
  # title, and all of it moved among the builds (memory_scope). Started
  # outside its project, it moves into the project folder, so the branch
  # folder is asked among the project's own.
  SCRIPT_HOME=""
  pmc_script() {
    BUILD_PUBLISH="''${PMC_BUILD_PUBLISH:-}"
    OUTPUT="''${PMC_OUTPUT:-}"
    if [[ -n $OUTPUT ]]; then OUTPUT="$(full_path "$OUTPUT")"; fi
    KEY="''${PMC_KEY:-}"
    MODULE="''${PMC_MODULE:-}"
    FLAVOR_OPT="''${PMC_FLAVOR:-}"
    MEMORY_OPT="''${PMC_MEMORY:-}"
    SCRIPT_HOME="$(dirname "$(dirname "$(realpath "$0")")")"
    if [[ $PWD != "$SCRIPT_HOME" && $PWD != "$SCRIPT_HOME"/* ]]; then cd "$SCRIPT_HOME"; fi
    WORK="$(mktemp -d)"
    MARKER="$WORK/build-start"
    touch "$MARKER"
    trap 'rm -rf "$WORK"; memory_release' EXIT
    step "$1"
    # All of it among the builds, on swap past their share of RAM: what it
    # runs bare (java, ./gradlew, node, ffmpeg) too.
    memory_scope "$0"
  }

  # answer <NAME> "Question" [default]  -> PMC_ANSWER_<NAME> when it is set,
  # even to nothing (pmc hands it over, or you set it to run a script
  # without questions), else the answer asked
  answer() {
    local var="PMC_ANSWER_$1"
    if [[ -v $var ]]; then
      info "$2: ''${!var}"
      printf '%s\n' "''${!var}"
      return 0
    fi
    if [[ -n $BUILD_PUBLISH && $# -ge 3 ]]; then printf '%s\n' "$3"; return 0; fi
    prompt_has_tty || die "No terminal to ask on: $2 (give the answer as $var=…)"
    ask "$2" "''${3:-}"
  }

  # answer_yes <NAME> "Question" [y|n]  -> success for yes: PMC_ANSWER_<NAME>
  # (y or n) when it is set, else asked; y is the default
  answer_yes() {
    local var="PMC_ANSWER_$1"
    case "''${!var:-}" in
      [yY]*) info "$2 yes"; return 0 ;;
      [nN]*) info "$2 no"; return 1 ;;
    esac
    if [[ -n $BUILD_PUBLISH && $# -ge 3 ]]; then [[ $3 == y ]]; return; fi
    prompt_has_tty || die "No terminal to ask on: $2 (give the answer as $var=y or n)"
    confirm "$2" "''${3:-y}"
  }

  # answer_choice <NAME> "Question" item...  -> the chosen item: the one
  # PMC_ANSWER_<NAME> names (all of it, or its first word) when it is set,
  # else asked
  answer_choice() {
    local var="PMC_ANSWER_$1" item
    shift
    if [[ -n ''${!var:-} ]]; then
      for item in "''${@:2}"; do
        if [[ $item == "''${!var}" || ''${item%% *} == "''${!var}" ]]; then
          info "$1 $item"
          printf '%s\n' "$item"
          return 0
        fi
      done
      die "$var=''${!var} is not one of the answers to: $1"
    fi
    prompt_has_tty || die "No terminal to ask on: $1 (give the answer as $var=<its first word>)"
    choose "$@"
  }

  # output_dir  -> the folder built files go to (builds/, or --output), made
  output_dir() {
    local dir="''${OUTPUT:-$(default_output_dir)}"
    mkdir -p "$dir"
    printf '%s\n' "$dir"
  }

  # save_file <file> [name]  -> copied into the output folder (as <name>),
  # and listed in BUILT_FILES
  save_file() {
    local out
    out="$(output_dir)/''${2:-$(basename "$1")}"
    cp -f "$1" "$out"
    BUILT_FILES+=("$out")
    ok "Saved: $out"
  }

  # save_apk <apk> <name>, save_aab <aab> <name>  -> signed with the key
  # picked (select_key) into the output folder, and listed in BUILT_FILES
  save_apk() {
    local out
    out="$(output_dir)/$2"
    sign_apk "$1" "$out"
    BUILT_FILES+=("$out")
  }
  save_aab() {
    local out
    out="$(output_dir)/$2"
    sign_aab "$1" "$out"
    BUILT_FILES+=("$out")
  }

  # build_by_script <script>  -> the project's own build script run in place
  # of pmc's, with the version settled already handed over; the files it
  # saves in the output folder (its APKs and AABs, and what goes with them,
  # like checksums) are BUILT_FILES
  build_by_script() {
    local script="$1" dir f name code
    local -a settings=()
    dir="$(output_dir)"
    if (( VERSION_SETTLED )); then
      name="''${SET_NAME:-$CUR_NAME}"
      code="''${SET_CODE:-$CUR_CODE}"
      if [[ -n $name ]]; then settings+=(PMC_ANSWER_VERSION="$name"); fi
      if [[ -n $name && -n $code ]]; then settings+=(PMC_ANSWER_CODE="$code"); fi
    fi
    if [[ -n $BUILD_PUBLISH ]]; then
      # The child's BUILT_FILES isn't visible here. Give it an empty output
      # folder so even simultaneous writes to builds/ cannot enter the list.
      mkdir "$WORK/built"
      settings+=(PMC_OUTPUT="$WORK/built")
    fi
    run_script "$script" "''${settings[@]}" || die "$(basename "$script") stopped (see above)."
    if [[ -n $BUILD_PUBLISH ]]; then
      while IFS= read -r -d "" f; do
        mv -fT "$f" "$dir/''${f##*/}"
        BUILT_FILES+=("$dir/''${f##*/}")
      done < <(find "$WORK/built" -maxdepth 1 -type f ! -name '.*' ! -name '*.tsv' -print0 | sort -z)
    else
      mapfile -t BUILT_FILES < <(find "$dir" -maxdepth 1 -type f -newer "$MARKER" ! -name '.*' ! -name '*.tsv' \
                                   -printf '%T@\t%p\n' | sort -n | cut -f2-)
      printf '%s\n' "''${BUILT_FILES[@]}" | grep -qiE '\.(apk|aab)$' || die "$(basename "$script") saved no APK or AAB in $dir."
    fi
    step "Built by $(basename "$script")"
    for f in "''${BUILT_FILES[@]}"; do info "$f"; done
  }

  # The scripts pmc publishes your repositories with: a project's
  # publish-apk-release that takes your F-Droid repository from
  # PMC_FDROID_REPO, and publish-apk-test that takes the test repository
  # from PMC_FDROID_TEST_REPO.

  # is_repo_script <script>  -> success when it is one of those
  is_repo_script() {
    local n
    n="$(basename "$1")"
    case "''${n%.sh}" in
      publish-apk-release) grep -qw PMC_FDROID_REPO "$1" ;;
      publish-apk-test) grep -qw PMC_FDROID_TEST_REPO "$1" ;;
      *) return 1 ;;
    esac
  }

  # repo_script <release|test>  -> the one that publishes your F-Droid
  # repository, or the test repository, in one of your projects' scripts/
  repo_script() {
    local f base="$APP_ID"
    # Version-specific test apps also use the publisher of their base id.
    if [[ $APP_ID =~ ^(.+)\.v[0-9]+_[0-9]+_[0-9]+$ ]]; then base="''${BASH_REMATCH[1]}"; fi
    for f in "$PMC_PROJECTS_ROOT"/*/scripts/publish-apk-"$1" "$PMC_PROJECTS_ROOT"/*/scripts/publish-apk-"$1".sh; do
      if [[ ! -f $f ]] || ! is_repo_script "$f"; then continue; fi
      if [[ $1 == test ]] && ! grep -qxF -e "APP_ID=$APP_ID" -e "APP_ID=$base" "$f"; then continue; fi
      printf '%s\n' "$f"
      return 0
    done
    return 0
  }

  # pmc scripts [<name>]  -> the project's scripts, each with what it does;
  # the one picked (or named) is run
  cmd_scripts() {
    local f n
    local -a files=() labels=() found=()
    mapfile -t files < <(project_scripts)
    (( ''${#files[@]} )) || die "This project has no scripts (in <project>/scripts, or the repository's scripts/)."
    if [[ -n ''${1:-} ]]; then
      for f in "''${files[@]}"; do
        n="$(basename "$f")"
        if [[ $n == "$1" || ''${n%.*} == "$1" ]]; then run_script "$f"; return; fi
        if [[ $n == "$1"* ]]; then found+=("$f"); fi
      done
      (( ''${#found[@]} )) || die "No script $1 here. pmc scripts lists them."
      files=("''${found[@]}")
    fi
    for f in "''${files[@]}"; do
      labels+=("$(printf '%-34s %s' "$(basename "$f")" "$C_DIM$(script_description "$f")$C_RESET")")
    done
    if (( ''${#files[@]} > 1 )); then info "Scripts of $(basename "''${files[0]%/scripts/*}"):"; fi
    n="$(choose_n "Run which?" "''${labels[@]}")"
    run_script "''${files[n - 1]}"
  }

  # ---------------------------------------------------------------- other kinds of projects
  #
  # Besides Android apps, pmc builds and runs what the usual build systems
  # make, known by their files, the way editors' build plugins
  # (compiler.nvim, overseer.nvim) know them:
  #
  #   apk     an Android app      Flutter, Gradle, a Mozilla tree (the parts above)
  #   cmake   CMakeLists.txt      build/<variant>; its programs run
  #   meson   meson.build         build/<variant>, meson compile
  #   make    Makefile            make, or its release/debug/run target
  #   cargo   Cargo.toml          cargo build [--release], cargo run
  #   go      go.mod              go build into build/<variant>, go run .
  #   zig     build.zig           zig build [-Doptimize=ReleaseSafe], zig build run
  #   node    package.json        its build script (npm, pnpm, yarn or bun); dev or start to run
  #   deno    deno.json           deno task build; deno task dev or start
  #   python  pyproject.toml, …   uv build or python -m build; main.py, app.py or a package to run
  #   dotnet  *.sln, *.csproj     dotnet build and run -c Debug|Release
  #   maven   pom.xml             mvn package; java -jar
  #   gradle  build.gradle        not Android: gradle assemble, gradle run
  #   nix     flake.nix           nix build, nix run
  #   just    justfile            just build, just run
  #   c, cpp  *.c or *.cpp only   cc or c++ into build/<variant>/<folder name>
  #
  # A release's files (programs, packages) are copied into builds/, for pmc
  # publish. Any other kind is the project's own, named by its scripts
  # (build-xpi-release, publish-web-release). A tool that is not installed
  # runs in the project's nix develop shell, when it has one.

  BUILT_IN_KINDS=(apk cmake meson cargo go zig dotnet maven gradle node deno python nix just make cpp c)
  PASS_ARGS=()   # what goes to the program a run starts: the words after --

  # kind_name <word>  -> the kind a word names (rust is cargo, npm is node,
  # c++ is cpp, …), or nothing
  kind_name() {
    case "''${1,,}" in
      apk | aab | android | flutter) echo apk ;;
      ios | xcode | swift) echo ios ;;
      cmake | meson | make | cargo | go | zig | node | deno | python | dotnet | maven | gradle | nix | just | c | cpp)
        echo "''${1,,}" ;;
      rust | rs) echo cargo ;;
      golang) echo go ;;
      c++ | cxx | cc) echo cpp ;;
      npm | pnpm | yarn | bun | js | javascript | ts | typescript) echo node ;;
      py | uv | poetry | pip) echo python ;;
      csharp | cs | fsharp | net) echo dotnet ;;
      mvn) echo maven ;;
      java | kotlin | jvm) echo gradle ;;
      makefile) echo make ;;
      justfile) echo just ;;
    esac
    return 0
  }

  # kind_label <kind>  -> how it is shown
  kind_label() {
    case "$1" in
      apk) echo "Android app" ;;
      ios) echo "iOS app" ;;
      cmake) echo "CMake" ;;
      meson) echo "Meson" ;;
      make) echo "Make" ;;
      cargo) echo "Rust (cargo)" ;;
      go) echo "Go" ;;
      zig) echo "Zig" ;;
      node) echo "JavaScript (package.json)" ;;
      deno) echo "Deno" ;;
      python) echo "Python" ;;
      dotnet) echo ".NET" ;;
      maven) echo "Maven" ;;
      gradle) echo "Gradle (not Android)" ;;
      nix) echo "Nix flake" ;;
      just) echo "just" ;;
      c) echo "C, no build system" ;;
      cpp) echo "C++, no build system" ;;
      *) echo "$1, by the project's scripts" ;;
    esac
  }

  # android_gradle <dir>  -> success when the Gradle build there makes an
  # Android app or library
  android_gradle() {
    if is_mach_root "$1"; then return 0; fi
    if grep -qsE 'com\.android\.(application|library)|com-android-application' \
         "$1"/settings.gradle* "$1"/build.gradle* "$1"/gradle/libs.versions.toml "$1"/*/build.gradle*; then
      return 0
    fi
    [[ -n $(find "$1" -maxdepth 4 -path '*/src/main/AndroidManifest.xml' -print -quit 2>/dev/null) ]]
  }

  # kind_found <kind> <dir>  -> success when <dir> is a project of that kind
  kind_found() {
    local d="$2"
    case "$1" in
      apk) is_flutter_root "$d" || { is_android_root "$d" && android_gradle "$d"; } ;;
      cmake) [[ -f $d/CMakeLists.txt ]] ;;
      meson) [[ -f $d/meson.build ]] ;;
      make) any_file "$d/GNUmakefile" "$d/Makefile" "$d/makefile" ;;
      cargo) [[ -f $d/Cargo.toml ]] ;;
      go) [[ -f $d/go.mod ]] ;;
      zig) [[ -f $d/build.zig ]] ;;
      node) [[ -f $d/package.json ]] ;;
      deno) any_file "$d/deno.json" "$d/deno.jsonc" ;;
      python) any_file "$d/pyproject.toml" "$d/setup.py" "$d/setup.cfg" "$d/requirements.txt" "$d/main.py" "$d/app.py" ;;
      dotnet) any_file "$d"/*.sln "$d"/*.slnx "$d"/*.csproj "$d"/*.fsproj ;;
      maven) [[ -f $d/pom.xml ]] ;;
      gradle)
        any_file "$d/build.gradle" "$d/build.gradle.kts" "$d/settings.gradle" "$d/settings.gradle.kts" \
          && ! is_flutter_root "$d" && ! android_gradle "$d" ;;
      nix) [[ -f $d/flake.nix ]] ;;
      just) any_file "$d/justfile" "$d/Justfile" "$d/.justfile" ;;
      cpp) any_file "$d"/*.cpp "$d"/*.cc "$d"/*.cxx ;;
      c) any_file "$d"/*.c ;;
      *) return 1 ;;
    esac
  }

  # kind_stop  -> how far up a project is looked for: the branch folder pmc
  # is in, else the top of the repository, else here
  kind_stop() {
    local root d
    root="$(projects_root)"
    if [[ -n $root ]]; then
      for d in "$root"/branches*/*/; do
        d="''${d%/}"
        if [[ $PWD == "$d" || $PWD == "$d"/* ]]; then printf '%s\n' "$d"; return 0; fi
      done
    fi
    git rev-parse --show-toplevel 2>/dev/null || printf '%s\n' "$PWD"
  }

  # detect_kinds  -> the kinds of project here, in the order of
  # BUILT_IN_KINDS: this folder's and the ones' above it up to kind_stop, and
  # an Android app below it (Capacitor's android/). C and C++ without a build
  # system count only when there is nothing else.
  detect_kinds() {
    local dir="$PWD" stop k other=0
    local -A seen=()
    stop="$(kind_stop)"
    while true; do
      for k in "''${BUILT_IN_KINDS[@]}"; do
        if [[ -z ''${seen[$k]:-} ]] && kind_found "$k" "$dir"; then seen[$k]=1; fi
      done
      if [[ $dir == "$stop" || $dir == / ]]; then break; fi
      dir="$(dirname "$dir")"
    done
    if [[ -z ''${seen[apk]:-} && -n $(projects_below "$PWD" | sed -n 1p) ]]; then seen[apk]=1; fi
    for k in "''${BUILT_IN_KINDS[@]}"; do
      if [[ -n ''${seen[$k]:-} && $k != c && $k != cpp ]]; then other=1; fi
    done
    for k in "''${BUILT_IN_KINDS[@]}"; do
      if [[ -z ''${seen[$k]:-} ]] || { (( other )) && [[ $k == c || $k == cpp ]]; }; then continue; fi
      printf '%s\n' "$k"
    done
  }

  # enter_branch [top]  -> into the branch folder to work in, when pmc runs
  # in a project but outside its branch folders (asks which, when it has
  # several) or another one is answered beforehand (PMC_ANSWER_BRANCH); in
  # the one it runs in it stays where it is, or with top moves to the branch
  # folder's top. BRANCH_DIR and BRANCH_NAME say which it is.
  BRANCH_DIR=""
  enter_branch() {
    local root d inside=""
    local -a branches=()
    root="$(projects_root)"
    if [[ -z $root ]]; then return 0; fi
    for d in "$root"/branches*/*/; do
      if [[ -d $d ]]; then branches+=("''${d%/}"); fi
    done
    if (( ''${#branches[@]} == 0 )); then return 0; fi
    for d in "''${branches[@]}"; do
      if [[ $PWD == "$d" || $PWD == "$d"/* ]]; then inside="$d"; break; fi
    done
    if [[ -n $inside && -z ''${PMC_ANSWER_BRANCH:-} ]]; then
      d="$inside"
    else
      d="$(pick_branch "$root" "''${branches[@]}")" || exit 1
    fi
    BRANCH_DIR="$d"
    BRANCH_NAME="''${PMC_BRANCH_NAME:-$(basename "$d")}"
    if [[ $d != "$inside" || ''${1:-} == top ]]; then cd "$d"; fi
  }

  # pick_branch <project folder> <branch folder>...  -> the branch folder to
  # work in: the one PMC_ANSWER_BRANCH names (main, or branches-web/main),
  # else asked when there are several
  pick_branch() {
    local root="$1" d
    local -a labels=()
    shift
    if [[ -n ''${PMC_ANSWER_BRANCH:-} ]]; then
      for d in "$@"; do
        if [[ ''${d#"$root"/} == "$PMC_ANSWER_BRANCH" || $(basename "$d") == "$PMC_ANSWER_BRANCH" ]]; then
          info "Branch folder: ''${d#"$root"/}"
          printf '%s\n' "$d"
          return 0
        fi
      done
      die "PMC_ANSWER_BRANCH=$PMC_ANSWER_BRANCH is not a branch folder of $(basename "$root")."
    fi
    for d in "$@"; do labels+=("''${d#"$root"/}"); done
    if (( $# > 1 )); then
      prompt_has_tty || die "No terminal to ask on: which branch folder of $(basename "$root") (give it as PMC_ANSWER_BRANCH=<its name>)"
      info "Branch folders of $(basename "$root"):"
    fi
    d="$(choose "Branch folder" "''${labels[@]}")" || exit 1
    printf '%s\n' "$root/$d"
  }

  # pick_kind <action>  -> KIND: what this project is built as. Named (pmc
  # cmake build), else an Android app when it is one, else the one kind
  # there is, else asked once and kept (pmc forget asks again). The kinds the
  # project's scripts for the action name count too.
  KIND=""
  pick_kind() {
    local action="$1" kept k
    local -a kinds=() labels=()
    if [[ -n $KIND ]]; then return 0; fi
    mapfile -t kinds < <({ detect_kinds; script_kinds "$action"; } | awk 'NF && !seen[$0]++')
    if in_list apk "''${kinds[@]}"; then
      KIND=apk
      return 0
    fi
    if (( ''${#kinds[@]} == 0 )); then
      die "pmc can't tell what to $action here: no Android app, CMakeLists.txt, Cargo.toml, package.json, … nor a scripts/$action-<kind>-<variant>. Name the kind: pmc <kind> $action"
    fi
    if (( ''${#kinds[@]} == 1 )); then
      KIND="''${kinds[0]}"
      return 0
    fi
    kept="$(state_get kind)"
    if [[ -n $kept ]] && in_list "$kept" "''${kinds[@]}"; then
      KIND="$kept"
      info "Kind:    $KIND  ''${C_DIM}(as last time; pmc forget asks again, pmc <kind> $action takes another)''${C_RESET}"
      return 0
    fi
    for k in "''${kinds[@]}"; do labels+=("$(printf '%-8s %s' "$k" "$C_DIM$(kind_label "$k")$C_RESET")"); done
    prompt_has_tty || die "No terminal to ask which kind this is (''${kinds[*]}): name it, like pmc ''${kinds[0]} $action"
    info "This project can be built more than one way:"
    k="$(choose "Which is it?" "''${labels[@]}")"
    KIND="''${k%% *}"
    state_set kind "$KIND"
  }

  # project_kind <action>  -> in the branch folder to work in, with KIND
  # settled. A kind of the project's own that it has scripts for needs
  # neither: the script asks what it needs.
  project_kind() {
    if [[ -z $KIND ]] || in_list "$KIND" "''${BUILT_IN_KINDS[@]}" || [[ -z $(script_steps "$1" "$KIND") ]]; then
      enter_branch
      pick_kind "$1"
    fi
    # Decide after auto-detection and before any script, build or device prompt.
    if [[ -n $PMC_SHELL_PYTHON ]] && shell_system_kind "$KIND"; then memory_scope; fi
  }

  # kind_enter <kind>  -> into that kind's project folder: the outermost one
  # from here up to kind_stop (for C and C++, the nearest)
  kind_enter() {
    local kind="$1" dir="$PWD" stop top=""
    stop="$(kind_stop)"
    while true; do
      if kind_found "$kind" "$dir"; then
        top="$dir"
        if [[ $kind == c || $kind == cpp ]]; then break; fi
      fi
      if [[ $dir == "$stop" || $dir == / ]]; then break; fi
      dir="$(dirname "$dir")"
    done
    [[ -n $top ]] || die "No $(kind_label "$kind") project here: not in $PWD, nor above it up to $stop."
    cd "$top"
    if [[ -n $BRANCH_NAME ]]; then info "Branch:  $C_BOLD$BRANCH_NAME$C_RESET"; fi
    info "Project: $PWD"
    info "Type:    $C_BOLD$(kind_label "$kind")$C_RESET"
    APP_LABEL="$(basename "$(projects_root)")"
    if [[ -z $APP_LABEL || $APP_LABEL == . ]]; then APP_LABEL="$(basename "$PWD")"; fi
  }

  # run_tool <command> [argument]...  -> the command; when it is not
  # installed, in the project's nix develop shell (flake.nix) or nix-shell
  # (shell.nix), else stopped with where to get it
  run_tool() {
    if command -v "$1" >/dev/null 2>&1; then
      "$@"
      return
    fi
    if [[ -f flake.nix ]] && command -v nix >/dev/null 2>&1; then
      info "''${C_DIM}$1 is not installed: run in the project's nix develop shell''${C_RESET}"
      nix develop --command "$@"
      return
    fi
    if [[ -f shell.nix ]] && command -v nix-shell >/dev/null 2>&1; then
      info "''${C_DIM}$1 is not installed: run in the project's nix-shell''${C_RESET}"
      nix-shell --run "$(printf '%q ' "$@")"
      return
    fi
    die "'$1' is not installed or not in PATH (on NixOS: nix shell nixpkgs#$1)."
  }

  # make_target <name>  -> success when the Makefile has that target
  make_target() { grep -qsE "^$1[[:space:]]*:" GNUmakefile Makefile makefile; }

  # node_pm  -> the package manager this JavaScript project uses
  node_pm() {
    if [[ -f yarn.lock ]]; then echo yarn
    elif [[ -f pnpm-lock.yaml ]]; then echo pnpm
    elif any_file bun.lock bun.lockb; then echo bun
    else echo npm
    fi
  }

  # node_install <package manager>  -> the packages installed first, when
  # they are not (asks)
  node_install() {
    if [[ -d node_modules ]]; then return 0; fi
    caution "The JavaScript packages are not installed (no node_modules)."
    [[ -n $BUILD_PUBLISH ]] || confirm "Run $1 install?" y || return 0
    limited run_tool "$1" install || die "$1 install failed."
  }

  # package_script <file> <name>...  -> the first of these scripts (tasks, in
  # deno.json) the file has
  package_script() {
    local file="$1" s
    shift
    for s in "$@"; do
      if jq -e --arg s "$s" '(.scripts // .tasks // {}) | has($s)' "$file" >/dev/null 2>&1; then
        printf '%s\n' "$s"
        return 0
      fi
    done
    return 0
  }

  # kind_version <kind>  -> the project's version as its own files give it
  # (Cargo.toml, package.json, pyproject.toml, CMakeLists.txt, meson.build),
  # else its newest version tag
  kind_version() {
    local v=""
    case "$1" in
      cargo)
        v="$(sed -nE '/^\[(package|workspace\.package)\]/,/^\[/ s/^version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' \
               Cargo.toml 2>/dev/null | sed -n 1p || true)" ;;
      node) v="$(jq -r '.version // empty' package.json 2>/dev/null || true)" ;;
      deno) v="$(jq -r '.version // empty' deno.json 2>/dev/null || true)" ;;
      python)
        v="$(sed -nE '/^\[(project|tool\.poetry)\]/,/^\[/ s/^version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' \
               pyproject.toml 2>/dev/null | sed -n 1p || true)" ;;
      cmake)
        v="$(grep -oiE 'project\([^)]*version[[:space:]]+[0-9][0-9.]*' CMakeLists.txt 2>/dev/null \
               | grep -oE '[0-9][0-9.]*$' | sed -n 1p || true)" ;;
      meson)
        v="$(grep -oE "version[[:space:]]*:[[:space:]]*'[^']+'" meson.build 2>/dev/null \
               | sed -nE "1s/.*'([^']+)'/\\1/p" || true)" ;;
      gradle)
        v="$(sed -nE "s/^[[:space:]]*version[[:space:]]*=?[[:space:]]*[\"']([^\"']+)[\"'].*/\\1/p" build.gradle.kts build.gradle \
               2>/dev/null | sed -n 1p || true)"
        if [[ -z $v ]]; then
          v="$(sed -nE 's/^version[[:space:]]*=[[:space:]]*([^[:space:]#]+).*/\1/p' gradle.properties 2>/dev/null | sed -n 1p || true)"
        fi ;;
      maven)
        v="$(awk '/<parent>/ { p = 1 } /<\/parent>/ { p = 0; next }
                  !p && /<version>/ { gsub(/.*<version>|<\/version>.*/, ""); print; exit }' pom.xml 2>/dev/null || true)" ;;
    esac
    if [[ -z $v ]]; then
      v="$(git tag --list --sort=-v:refname 2>/dev/null | grep -E '^v?[0-9]+(\.[0-9]+)+$' | sed -n 1p || true)"
      v="''${v#v}"
    fi
    printf '%s\n' "$v"
  }

  # kind_outputs <kind>  -> a release's files: the programs and packages in
  # pmc's own build folder (build/release) or the build system's (cargo's
  # target folder, zig-out/bin, dist/), and for Make what it made just now
  kind_outputs() {
    local -a exe=(-type f -perm -u+x ! -name '*.so' ! -name '*.so.*' ! -name '*.o' ! -name '*.a' ! -name '*.d' ! -name '*.sh')
    local dir v n
    case "$1" in
      cmake | meson | go | c | cpp)
        find build/release -maxdepth 2 \( \( "''${exe[@]}" ! -path '*/CMakeFiles/*' ! -path '*/meson-*' \) -o \( -type f \
          \( -name '*.deb' -o -name '*.rpm' -o -name '*.tar.gz' -o -name '*.zip' -o -name '*.AppImage' \) \) \) \
          -print 2>/dev/null || true ;;
      make) find . build bin -maxdepth 1 "''${exe[@]}" -newer "$MARKER" -print 2>/dev/null | LC_ALL=C sort -u || true ;;
      cargo)
        # Its target folder can be anywhere (CARGO_TARGET_DIR): cargo says
        # where, and which programs the project has.
        dir="$(cargo metadata --format-version 1 --no-deps 2>/dev/null | jq -r '.target_directory // empty' || true)"
        while IFS= read -r n; do
          if [[ -n $n && -x ''${dir:-target}/release/$n ]]; then printf '%s\n' "''${dir:-target}/release/$n"; fi
        done < <(cargo metadata --format-version 1 --no-deps 2>/dev/null \
                   | jq -r '.packages[].targets[] | select(.kind | index("bin")) | .name' || true) ;;
      zig) find zig-out/bin -maxdepth 1 "''${exe[@]}" -print 2>/dev/null || true ;;
      python) find dist -maxdepth 1 -type f -newer "$MARKER" \( -name '*.whl' -o -name '*.tar.gz' \) -print 2>/dev/null || true ;;
      maven | gradle)
        # Earlier versions' files stay there too: the ones of this version.
        v="$(kind_version "$1")"
        find . -maxdepth 4 -type f \( -path './target/*.jar' -o -path '*/build/libs/*.jar' -o -path '*/build/distributions/*' \) \
             ! -name 'original-*' ! -name '*-sources.jar' ! -name '*-javadoc.jar' -print 2>/dev/null \
          | { if [[ -n $v ]]; then grep -F -- "$v"; else cat; fi; } || true ;;
    esac
  }

  # kind_save <kind>  -> a release's files copied into the output folder
  # (BUILT_FILES), named with the project's version when they are not
  kind_save() {
    local f name base ext version dir
    local -a files=()
    mapfile -t files < <(kind_outputs "$1" | LC_ALL=C sort -u)
    if (( ''${#files[@]} == 0 )); then
      case "$1" in
        node | deno | nix | just | dotnet) info "Its files stay where the build writes them; pmc publish takes them from builds/." ;;
        *) caution "No program or package found that this build made: nothing copied into builds/." ;;
      esac
      return 0
    fi
    version="$(kind_version "$1")"
    dir="$(output_dir)"
    step "Saving files"
    for f in "''${files[@]}"; do
      if [[ -n $BUILD_PUBLISH && ! $f -nt $MARKER ]]; then continue; fi
      name="$(basename "$f")"
      if [[ -n $version && $name != *"$version"* ]]; then
        base="$name"
        ext=""
        if [[ $name =~ ^(.+)(\.(tar\.gz|tar\.xz|tgz|zip|jar|deb|rpm|AppImage|exe))$ ]]; then
          base="''${BASH_REMATCH[1]}"
          ext="''${BASH_REMATCH[2]}"
        fi
        name="$base-v$version$ext"
      fi
      cp -f "$f" "$dir/$name"
      BUILT_FILES+=("$dir/$name")
      ok "$dir/$name"
    done
  }

  # c_build <c|cpp> <variant>  -> this folder's .c (or .cpp) files built into
  # one program: build/<variant>/<name>, the folder's name (the project's,
  # in a branch folder)
  c_build() {
    local compiler out name
    local -a srcs=() flags=(-g -O0)
    if [[ $1 == c ]]; then
      compiler="''${CC:-cc}"
      mapfile -t srcs < <(find . -maxdepth 1 -name '*.c' | LC_ALL=C sort)
    else
      compiler="''${CXX:-c++}"
      mapfile -t srcs < <(find . -maxdepth 1 \( -name '*.cpp' -o -name '*.cc' -o -name '*.cxx' \) | LC_ALL=C sort)
    fi
    if [[ $2 == release ]]; then flags=(-O2 -DNDEBUG); fi
    name="$(basename "$PWD")"
    if [[ $PWD == "$(kind_stop)" && -n $(projects_root) ]]; then name="$(slugify "$(basename "$(projects_root)")")"; fi
    out="build/$2/$name"
    mkdir -p "build/$2"
    info "''${C_DIM}$compiler ''${flags[*]} -Wall -o $out ''${srcs[*]#./}''${C_RESET}"
    limited run_tool "$compiler" "''${flags[@]}" -Wall -o "$out" "''${srcs[@]}" -lm || die "The build failed (see $compiler's output above)."
    ok "Built: $out"
  }

  # kind_build <kind> <debug|release> [nosave]  -> built as that kind is
  # (see the top of this part); a release's files saved into builds/
  # (BUILT_FILES), unless nosave
  kind_build() {
    local kind="$1" variant="$2" dir="build/$2" pm s
    BUILT_FILES=()
    memory_limit
    step "Building ($variant)"
    case "$kind" in
      cmake)
        limited run_tool cmake -S . -B "$dir" -DCMAKE_BUILD_TYPE="''${variant^}" || die "cmake could not set up $dir."
        limited run_tool cmake --build "$dir" --parallel || die "The build failed (see cmake's output above)." ;;
      meson)
        if [[ ! -f $dir/build.ninja ]]; then
          limited run_tool meson setup "$dir" --buildtype="$variant" || die "meson could not set up $dir."
        fi
        limited run_tool meson compile -C "$dir" || die "The build failed (see meson's output above)." ;;
      make)
        s=""
        if make_target "$variant"; then s="$variant"; fi
        limited run_tool make ''${s:+"$s"} || die "The build failed (see make's output above)." ;;
      cargo)
        if [[ $variant == release ]]; then limited run_tool cargo build --release
        else limited run_tool cargo build; fi || die "The build failed (see cargo's output above)." ;;
      go)
        mkdir -p "$dir"
        if [[ $variant == release ]]; then limited run_tool go build -trimpath -ldflags='-s -w' -o "$dir/" ./...
        else limited run_tool go build -o "$dir/" ./...; fi || die "The build failed (see go's output above)." ;;
      zig)
        if [[ $variant == release ]]; then limited run_tool zig build -Doptimize=ReleaseSafe
        else limited run_tool zig build; fi || die "The build failed (see zig's output above)." ;;
      node)
        pm="$(node_pm)"
        node_install "$pm"
        s="$(package_script package.json build)"
        [[ -n $s ]] || die "package.json has no build script (a scripts/build-node-$variant can build it)."
        if [[ $variant == release ]]; then NODE_ENV=production limited run_tool "$pm" run build
        else limited run_tool "$pm" run build; fi || die "The build failed (see $pm's output above)." ;;
      deno)
        limited run_tool deno task build || die "The build failed (see deno's output above)." ;;
      python)
        if [[ $variant == debug ]]; then
          info "Python runs from its source: a debug build has nothing to build (pmc python run starts it)."
          return 0
        fi
        if command -v uv >/dev/null 2>&1; then limited uv build
        else limited run_tool python3 -m build; fi || die "Building the package failed (python -m build needs the build package)." ;;
      dotnet)
        limited run_tool dotnet build -c "''${variant^}" || die "The build failed (see dotnet's output above)." ;;
      maven)
        limited run_tool mvn package || die "The build failed (see maven's output above)." ;;
      gradle)
        run_gradle assemble || die "The build failed (see Gradle's output above)." ;;
      nix)
        limited run_tool nix build || die "The build failed (see nix's output above)." ;;
      just)
        limited run_tool just build || die "The build failed (see just's output above)." ;;
      c | cpp)
        c_build "$kind" "$variant" ;;
      *) die "pmc does not build $kind itself." ;;
    esac
    if [[ $variant == release && ''${3:-} != nosave ]]; then kind_save "$kind"; fi
  }

  # program_run <kind> <variant>  -> one of the programs the build made,
  # started with the arguments after -- (asks which when it made several,
  # and keeps the answer)
  program_run() {
    local kind="$1" variant="$2" kept prog="" p
    local -a progs=()
    case "$kind" in
      make)
        mapfile -t progs < <(find . build bin -maxdepth 1 -type f -perm -u+x ! -name '*.*' ! -path './.git/*' 2>/dev/null | LC_ALL=C sort -u) ;;
      maven)
        mapfile -t progs < <(find target -maxdepth 1 -type f -name '*.jar' ! -name 'original-*' ! -name '*-sources.jar' \
                               ! -name '*-javadoc.jar' 2>/dev/null | LC_ALL=C sort) ;;
      *)
        mapfile -t progs < <(find "build/$variant" -type f -perm -u+x ! -path '*/CMakeFiles/*' ! -name '*.so' ! -name '*.so.*' \
                               ! -name '*.sh' 2>/dev/null | LC_ALL=C sort) ;;
    esac
    (( ''${#progs[@]} )) || die "The build made no program to run."
    # Kept by its name, the same in a debug and a release build.
    kept="$(state_get program)"
    for p in "''${progs[@]}"; do
      if [[ -n $kept && $(basename "$p") == "$kept" ]]; then prog="$p"; fi
    done
    if (( ''${#progs[@]} == 1 )); then
      prog="''${progs[0]}"
    elif [[ -n $prog ]]; then
      info "Program: $prog  ''${C_DIM}(as last time; pmc forget asks again)''${C_RESET}"
    else
      prog="$(choose "Run which?" "''${progs[@]}")"
      state_set program "$(basename "$prog")"
    fi
    step "Running $prog  ''${C_DIM}(Ctrl+C to stop)''${C_RESET}"
    if [[ $kind == maven ]]; then
      limited run_tool java -jar "$prog" "''${PASS_ARGS[@]}"
    else
      limited "$prog" "''${PASS_ARGS[@]}"
    fi
  }

  # python_run  -> the program started: main.py, app.py or __main__.py here,
  # a package with a __main__.py (here or in src/), or manage.py runserver;
  # through uv or poetry when the project uses them, else its .venv, else
  # python3 (asks which when there are several, and keeps the answer)
  python_run() {
    local f kept entry
    local -a entries=() runner=(python3) cmd=()
    for f in main.py app.py __main__.py manage.py; do
      if [[ -f $f ]]; then entries+=("$f"); fi
    done
    while IFS= read -r f; do
      entries+=("-m $(basename "$(dirname "$f")")")
    done < <(find . src -mindepth 2 -maxdepth 2 -name __main__.py 2>/dev/null | LC_ALL=C sort)
    (( ''${#entries[@]} )) || die "No main.py, app.py, __main__.py or package with a __main__.py here (a scripts/run-python-<variant> can start it)."
    kept="$(state_get program)"
    if (( ''${#entries[@]} == 1 )); then
      entry="''${entries[0]}"
    elif [[ -n $kept ]] && in_list "$kept" "''${entries[@]}"; then
      entry="$kept"
    else
      entry="$(choose "Run which?" "''${entries[@]}")"
      state_set program "$entry"
    fi
    if [[ -f uv.lock ]]; then runner=(uv run python)
    elif [[ -f poetry.lock ]]; then runner=(poetry run python)
    elif [[ -x .venv/bin/python ]]; then runner=(.venv/bin/python)
    fi
    case "$entry" in
      "-m "*) cmd=(-m "''${entry#-m }") ;;
      manage.py) cmd=(manage.py runserver) ;;
      *) cmd=("$entry") ;;
    esac
    step "''${runner[*]} ''${cmd[*]}  ''${C_DIM}(Ctrl+C to stop)''${C_RESET}"
    limited run_tool "''${runner[@]}" "''${cmd[@]}" "''${PASS_ARGS[@]}"
  }

  # kind_run <kind> <debug|release>  -> built and started here, with the
  # arguments after -- (pmc cargo run -- --help)
  kind_run() {
    local kind="$1" variant="$2" pm s
    memory_limit
    case "$kind" in
      cargo)
        step "cargo run"
        if [[ $variant == release ]]; then limited run_tool cargo run --release -- "''${PASS_ARGS[@]}"
        else limited run_tool cargo run -- "''${PASS_ARGS[@]}"; fi ;;
      go)
        step "go run ."
        limited run_tool go run . "''${PASS_ARGS[@]}" ;;
      zig)
        step "zig build run"
        if [[ $variant == release ]]; then limited run_tool zig build run -Doptimize=ReleaseSafe -- "''${PASS_ARGS[@]}"
        else limited run_tool zig build run -- "''${PASS_ARGS[@]}"; fi ;;
      node)
        pm="$(node_pm)"
        node_install "$pm"
        if [[ $variant == release ]]; then s="$(package_script package.json start preview serve)"
        else s="$(package_script package.json dev start serve)"; fi
        [[ -n $s ]] || die "package.json has no dev, start or serve script (a scripts/run-node-$variant can start it)."
        step "$pm run $s"
        limited run_tool "$pm" run "$s" "''${PASS_ARGS[@]}" ;;
      deno)
        if [[ $variant == release ]]; then s="$(package_script deno.json start serve)"
        else s="$(package_script deno.json dev start serve)"; fi
        [[ -n $s ]] || die "deno.json has no dev, start or serve task (a scripts/run-deno-$variant can start it)."
        step "deno task $s"
        limited run_tool deno task "$s" "''${PASS_ARGS[@]}" ;;
      python)
        python_run ;;
      dotnet)
        step "dotnet run"
        limited run_tool dotnet run -c "''${variant^}" -- "''${PASS_ARGS[@]}" ;;
      gradle)
        step "gradle run"
        if (( ''${#PASS_ARGS[@]} )); then run_gradle run --args="''${PASS_ARGS[*]}"; else run_gradle run; fi ;;
      nix)
        step "nix run"
        limited run_tool nix run . -- "''${PASS_ARGS[@]}" ;;
      just)
        step "just run"
        limited run_tool just run "''${PASS_ARGS[@]}" ;;
      make)
        if make_target run; then
          step "make run"
          limited run_tool make run
        else
          kind_build make "$variant" nosave
          program_run make "$variant"
        fi ;;
      cmake | meson | c | cpp | maven)
        kind_build "$kind" "$variant" nosave
        program_run "$kind" "$variant" ;;
      *) die "pmc does not run $kind itself." ;;
    esac
  }

  # kind_publish <github|""> [<file>...]  -> a release of a project that is
  # not an Android app. A kind pmc builds: a GitHub release of its files
  # (built now, or picked from builds/), and the project's publish- scripts
  # for it, as you pick. Any other kind: its publish- script.
  kind_publish() {
    local dest="$1" f n version
    local -a files=() scripts=() ids=() labels=() suggest=() settings=()
    shift
    for f in "$@"; do
      f="$(full_path "$f")"
      [[ -f $f ]] || die "File not found: $f"
      files+=("$f")
    done
    mapfile -t scripts < <(publish_scripts "$KIND")
    if (( ''${#files[@]} )); then settings+=(PMC_ANSWER_FILES="$(printf '%s\n' "''${files[@]}")"); fi
    if [[ -z $BUILD_PUBLISH ]] && ! in_list "$KIND" "''${BUILT_IN_KINDS[@]}"; then
      (( ''${#scripts[@]} )) || die "This project has no scripts/publish-$KIND-<variant>: nothing publishes $KIND."
      for f in "''${scripts[@]}"; do
        labels+=("$(printf '%-28s %s' "$(basename "$f")" "$C_DIM$(script_description "$f")$C_RESET")")
      done
      n="$(choose_n "Publish with" "''${labels[@]}")"
      run_script "''${scripts[n - 1]}" "''${settings[@]}"
      return
    fi

    if [[ -z $BUILD_PUBLISH ]]; then
      need git
      git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "$PWD is not a git repository."
      kind_enter "$KIND"
    fi
    if (( ''${#files[@]} == 0 )); then
      if confirm "Build a new release first?" y; then
        kind_build "$KIND" release
        files=("''${BUILT_FILES[@]}")
      fi
      if (( ''${#files[@]} == 0 )); then
        step "Files to publish"
        PICK_ANY=1
        pick_files "Files to publish" "$(output_dir)" set
        files=("''${PICKED[@]}")
      fi
    fi
    version="$(version_prefix "$(basename "''${files[0]}")")"
    version="$(grep -oE '[0-9]+(\.[0-9]+)+([-.+][0-9A-Za-z.]+)?$' <<< "$version" || true)"
    if [[ -n $BUILD_PUBLISH ]]; then version="''${PMC_ANSWER_VERSION:-$version}"; fi
    if [[ -z $version ]]; then version="$(kind_version "$KIND")"; fi
    if [[ -z $BUILD_PUBLISH ]]; then
      version="$(ask "Version to release" "$version")"
      [[ -n $version ]] || die "A release needs a version."
    fi
    VERSION_NAME="$version"

    step "Where to publish"
    if [[ $BUILD_PUBLISH != test ]] && in_list "$KIND" "''${BUILT_IN_KINDS[@]}"; then find_github_repo; fi
    if [[ -n $GH_REPO ]]; then
      [[ -n $version ]] || die "A GitHub release needs a version. Set PMC_ANSWER_VERSION."
      if [[ -z $APP_LABEL ]]; then APP_LABEL="$(basename "$PWD")"; fi
      ids+=(github)
      labels=("GitHub                   ''${C_DIM}a release on $GH_REPO''${C_RESET}")
      suggest+=(1)
    fi
    for f in "''${scripts[@]}"; do
      ids+=("script:$f")
      labels+=("$(printf '%-24s %s' "$(basename "$f")" "$C_DIM$(script_description "$f")$C_RESET")")
    done
    (( ''${#ids[@]} )) || die "Nowhere to publish from here: no GitHub remote, nor a scripts/publish-$KIND-<variant>."
    TARGETS=()
    if [[ -n $BUILD_PUBLISH ]]; then
      TARGETS=("''${ids[@]}")
    elif [[ $dest == github ]]; then
      in_list github "''${ids[@]}" || die "No GitHub remote here to publish to."
      TARGETS=(github)
    elif (( ''${#ids[@]} == 1 )); then
      TARGETS=("''${ids[0]}")
      info "To: ''${labels[0]}"
    else
      choose_many "Publish to" "''${suggest[*]}" "''${labels[@]}"
      for n in "''${CHOSEN[@]}"; do TARGETS+=("''${ids[n - 1]}"); done
    fi
    RELEASE_TAG="''${version:+v$version}"
    if in_list github "''${TARGETS[@]}"; then github_step "$version" "''${files[@]}"; fi
    settings=(PMC_ANSWER_VERSION="$version" PMC_ANSWER_TAG="$RELEASE_TAG" PMC_ANSWER_FILES="$(printf '%s\n' "''${files[@]}")")
    for f in "''${TARGETS[@]}"; do
      if [[ $f == script:* ]]; then publish_script "''${f#script:}" "''${settings[@]}"; fi
    done
  }

  # Interactive publish can continue after a failed script. Automation
  # needs a failing exit status so it can tell an upload didn't finish.
  publish_script() {
    if ! run_script "$@"; then
      [[ -z $BUILD_PUBLISH ]] || die "Publishing with $(basename "$1") failed."
      caution "$(basename "$1") stopped (see above)."
    fi
  }

  # ---------------------------------------------------------------- commands

  # pmc run [debug|release|test] [<device>]  -> the project's run- script for
  # it, else pmc's own run of the kind
  cmd_run() {
    local variant=debug script
    local -a settings=()
    case "''${1:-}" in
      debug | release | test) variant="$1"; shift ;;
    esac
    project_kind run
    script="$(find_script run "$KIND" "$variant")"
    if [[ -n $script ]]; then
      if [[ -n ''${1:-} ]]; then settings+=(PMC_ANSWER_DEVICE="$1"); fi
      run_script "$script" "''${settings[@]}"
      return
    fi
    case "$KIND" in
      apk)
        [[ $variant == debug ]] || die "pmc runs an app's debug build. A $variant build is made with pmc build $variant (a scripts/run-apk-$variant can run one)."
        apk_run "''${1:-}" ;;
      *)
        in_list "$KIND" "''${BUILT_IN_KINDS[@]}" || die "This project has no scripts/run-$KIND-$variant, and pmc does not run $KIND itself."
        [[ $variant != test ]] || die "A test build is an Android app's: pmc $KIND run [debug|release]"
        PASS_ARGS=("$@" "''${PASS_ARGS[@]}")
        kind_enter "$KIND"
        kind_run "$KIND" "$variant" ;;
    esac
  }

  # apk_run [<device>]  -> an app's debug build installed on the device and
  # started, with its logs
  apk_run() {
    step "Run debug build"
    open_project
    pick_app
    local device
    pick_device "''${1:-}"
    device="$DEVICE"
    ok "Device: $device"

    if [[ $PROJECT_TYPE == flutter ]]; then
      step "Starting with flutter run (logs below, press q to quit)"
      run_flutter run --debug -d "$device" "''${FLUTTER_ARGS[@]}"
      return 0
    fi

    prepare_tools
    step "Building debug APK"
    run_gradle "$(gradle_task assemble debug)" || die "The build failed (see Gradle's output above)."
    local apk
    apk="$(apk_for_device "$device")"
    [[ -n $apk ]] || die "Debug APK not found after the build."
    read_apk_info "$apk"
    [[ -n $APP_ID ]] || die "Could not read the app id from $apk (is aapt2 installed?)."

    step "Installing $APP_ID on $device"
    install_apk "$device" "$apk"

    step "Starting app"
    adb -s "$device" logcat -c
    adb -s "$device" shell monkey -p "$APP_ID" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 \
      || die "Could not start $APP_ID."
    local pid="" tries=0
    while [[ -z $pid && $tries -lt 20 ]]; do
      pid="$(adb -s "$device" shell pidof "$APP_ID" 2>/dev/null | tr -d '\r' || true)"
      tries=$((tries + 1))
      if [[ -z $pid ]]; then sleep 0.5; fi
    done
    [[ -n $pid ]] || die "The app did not start (it may have crashed). Check: adb logcat"
    ok "Running (pid $pid)"

    step "Logs for $APP_ID  ''${C_DIM}(Ctrl+C to stop)''${C_RESET}"
    adb -s "$device" logcat --pid="$pid" -v color
  }

  # build_app <debug|release|test>  -> the app built and its files saved in
  # the output folder (BUILT_FILES); a release is signed with your key, at the
  # version settled first, and a test is a release made the test app, one
  # APK of it (test_apks). The project's build-apk-<type> script builds it
  # instead, when it has one.
  BUILT_FILES=()
  build_app() {
    local type="$1" out_dir line path abi variant name script
    local -a apks=() aabs=()
    script="$(find_script build apk "$type")"
    if [[ -n $script ]]; then
      build_by_script "$script"
      return 0
    fi
    pick_app
    if [[ $type == release ]]; then
      if (( ! VERSION_SETTLED )); then version_step "Raise the version?"; fi
      # The key is chosen BEFORE building, so a wrong key or password fails fast.
      select_key
    elif [[ $type == test ]]; then
      IS_TEST=1
      test_version_step
      select_key
    fi
    memory_limit
    prepare_tools
    out_dir="$(output_dir)"

    step "Building (this can take a while)"
    if [[ $type == test ]]; then
      # A release build, made the test app; APKs only (a bundle is for Google
      # Play, which a test app does not go to). Flutter's own tool takes no
      # init script, so its Gradle project is built directly, for arm64 only:
      # its app compiled once, not once for each ABI.
      if [[ $PROJECT_TYPE == flutter ]]; then
        ( cd android && gradle_sdk_env && memory_scope \
            && exec ./gradlew "$(gradle_task assemble release)" -Ptarget-platform=android-arm64 \
                 "''${TEST_ARGS[@]}" "''${GRADLE_VERSION_ARGS[@]}" ) \
          || { memory_stopped "$?" || true; die "The build failed (see Gradle's output above)."; }
      else
        run_gradle "$(gradle_task assemble release)" "''${TEST_ARGS[@]}" "''${GRADLE_VERSION_ARGS[@]}" \
          || die "The build failed (see Gradle's output above)."
      fi
    elif [[ $PROJECT_TYPE == flutter ]]; then
      run_flutter build apk "--$type" "''${FLUTTER_ARGS[@]}" || die "The build failed (see flutter's output above)."
      if [[ $type == release ]]; then
        run_flutter build appbundle --release "''${FLUTTER_ARGS[@]}" || die "Building the app bundle failed."
      fi
    else
      run_gradle "$(gradle_task assemble "$type")" "''${GRADLE_VERSION_ARGS[@]}" \
        || die "The build failed (see Gradle's output above)."
      if [[ $type == release ]]; then
        # A run of its own: some builds turn their APKs per ABI off when a
        # bundle is built in the same run (Fenix does).
        run_gradle "$(gradle_task bundle release)" "''${GRADLE_VERSION_ARGS[@]}" \
          || die "Building the app bundle failed (see Gradle's output above)."
      fi
    fi

    if [[ $type == test ]]; then
      mapfile -t apks < <(test_apks)
    else
      mapfile -t apks < <(app_apks "$type")
    fi
    (( ''${#apks[@]} )) || die "No APK found after the build."
    if [[ $type == release ]]; then
      mapfile -t aabs < <(aab_outputs release)
      (( ''${#aabs[@]} )) || die "No app bundle (AAB) found after the build."
    fi

    IFS="$SEP" read -r path abi variant <<< "''${apks[0]}"
    read_apk_info "$path"
    if [[ -n $SET_NAME && $VERSION_NAME != "$SET_NAME" ]]; then
      caution "The build says version $VERSION_NAME, not the $SET_NAME pmc set: something else sets it too."
    fi
    # A test that kept the app's own id would replace the app on testers'
    # phones: not saved.
    if [[ $type == test && ''${APP_ID,,} != *test* ]]; then
      die "The test build kept the app's own id ($APP_ID): its build sets the id in code, past pmc's .test. Give it a switch of its own (like Dejavu's -PdejavuTest), then: pmc forget, pmc build test."
    fi

    step "Saving files"
    BUILT_FILES=()
    for line in "''${apks[@]}"; do
      IFS="$SEP" read -r path abi variant <<< "$line"
      if [[ $type == test ]]; then
        name="$(output_name "$variant" "$abi" release)"
      else
        name="$(output_name "$variant" "$abi" "$type")"
      fi
      if [[ $type == debug ]]; then
        cp -f "$path" "$out_dir/$name.apk"
        ok "Debug APK: $out_dir/$name.apk"
      else
        sign_apk "$path" "$out_dir/$name.apk"
      fi
      BUILT_FILES+=("$out_dir/$name.apk")
    done
    for line in "''${aabs[@]}"; do
      IFS="$SEP" read -r path abi variant <<< "$line"
      name="$(output_name "$variant" "" release)"
      sign_aab "$path" "$out_dir/$name.aab"
      BUILT_FILES+=("$out_dir/$name.aab")
    done
    build_done "$type"
  }

  # build_done <debug|release|test>  -> what was built (BUILT_FILES), said
  # the way pmc's own builds say it, and its version kept as they keep it:
  # the end of a project's build script too
  build_done() {
    local type="$1" f path
    local -a pending=()
    for f in "''${BUILT_FILES[@]}"; do
      if [[ ''${f,,} == *.apk ]]; then read_apk_info "$f"; break; fi
    done
    if [[ $type == release && $VER_SOURCE == property && -n $VERSION_NAME ]]; then
      state_set versionName "$VERSION_NAME"
      state_set versionCode "$VERSION_CODE"
    fi
    if [[ $type == test && -n $VERSION_NAME ]]; then
      state_set testName "$VERSION_NAME"
      state_set testCode "$VERSION_CODE"
    fi

    step "Done"
    if [[ -n $APP_ID ]]; then
      info "App:      $APP_LABEL  ($APP_ID)"
      info "Version:  $VERSION_NAME  (code $VERSION_CODE)"
    fi
    if [[ -n $BRANCH_NAME ]]; then info "Branch:   $BRANCH_NAME"; fi
    for f in "''${BUILT_FILES[@]}"; do info "File:     $f"; done
    if [[ $type == release && -n $APP_ID ]]; then
      info "Git tag:  v$VERSION_NAME   ''${C_DIM}(use this tag for GitHub & F-Droid)''${C_RESET}"
      for path in "''${RELEASE_FILES[@]}"; do
        if [[ -n $(git status --porcelain -- "$path" 2>/dev/null) ]]; then pending+=("$path"); fi
      done
      if (( ''${#pending[@]} )); then
        caution "The new version is in ''${pending[*]}, not committed yet (pmc publish offers to commit and tag it)."
      fi
    elif [[ $type == test && -n $APP_ID && -z $BUILD_PUBLISH ]]; then
      info "Testers:  pmc publish takes it to your test repository  ''${C_DIM}(a test app beside $APP_LABEL's real one)''${C_RESET}"
    fi
  }

  # build_variant [variant]  -> what to build: the variant given, else asked
  # from the ones there are for KIND (pmc's own, and the project's scripts')
  build_variant() {
    local v="''${1:-}" s choice
    local -a variants=() labels=()
    case "$KIND" in
      apk) variants=(debug release test) ;;
      python) variants=(release) ;;
      *) if in_list "$KIND" "''${BUILT_IN_KINDS[@]}"; then variants=(debug release); fi ;;
    esac
    while IFS= read -r s; do
      if ! in_list "''${s#*-}" "''${variants[@]}"; then variants+=("''${s#*-}"); fi
    done < <(script_steps build "$KIND")
    if [[ -n $v ]]; then
      in_list "$v" "''${variants[@]}" || die "pmc build makes ''${variants[*]:-nothing} here, not $v."
      printf '%s\n' "$v"
      return 0
    fi
    (( ''${#variants[@]} )) || die "Nothing builds $KIND here: no scripts/build-$KIND-<variant>."
    for v in "''${variants[@]}"; do
      s="$(find_script build "$KIND" "$v")"
      if [[ -n $s ]]; then
        labels+=("$(printf '%-8s %s' "$v" "$C_DIM$(basename "$s"): $(script_description "$s")$C_RESET")")
        continue
      fi
      case "$KIND:$v" in
        apk:debug) labels+=("debug    to try out on a phone") ;;
        apk:release) labels+=("release  signed, to publish") ;;
        apk:test) labels+=("test     a test app beside the real one (its id + .test), for testers") ;;
        *:debug) labels+=("debug    to try out") ;;
        *) labels+=("release  optimized, its files into builds/ to publish") ;;
      esac
    done
    choice="$(choose "Build which?" "''${labels[@]}")"
    printf '%s\n' "''${choice%% *}"
  }

  # pmc build [variant]  -> the project's build- script for it, else pmc's
  # own build of the kind
  cmd_build() {
    local variant script f
    project_kind build
    variant="$(build_variant "''${1:-}")" || exit 1
    script="$(find_script build "$KIND" "$variant")"
    if [[ -n $script ]]; then
      if [[ -n $BUILD_PUBLISH ]]; then build_by_script "$script"; else run_script "$script"; fi
      return
    fi
    step "Build $variant"
    if [[ $KIND == apk ]]; then
      open_project
      build_app "$variant"
      return
    fi
    kind_enter "$KIND"
    kind_build "$KIND" "$variant"
    step "Done"
    if [[ -n $BRANCH_NAME ]]; then info "Branch:   $BRANCH_NAME"; fi
    info "Built in: $PWD"
    for f in "''${BUILT_FILES[@]}"; do info "File:     $f"; done
  }

  # One build, in this process and memory scope. An empty file list would
  # let ordinary publish build again or offer older files from builds/.
  cmd_build_publish() {
    if [[ $# != 1 || ( $1 != test && $1 != release ) ]] || (( ''${#PASS_ARGS[@]} )); then
      die "Usage: pmc [<kind>] build-publish <test|release> [build options]"
    fi
    BUILD_PUBLISH="$1"
    export GIT_TERMINAL_PROMPT=0 GH_PROMPT_DISABLED=1
    unset PMC_ANSWER_FILES
    cmd_build "$BUILD_PUBLISH" </dev/null
    (( ''${#BUILT_FILES[@]} )) || die "No files saved by this build. Project scripts must use output_dir or PMC_OUTPUT."
    local f
    for f in "''${BUILT_FILES[@]}"; do
      [[ $f != *$'\n'* ]] || die "A path with a newline cannot be passed to a publisher."
    done
    if [[ $KIND == apk ]]; then apk_publish "" "''${BUILT_FILES[@]}"
    else kind_publish "" "''${BUILT_FILES[@]}"; fi
  }

  cmd_sign() {
    local a f out
    local -a files=() keys=()
    for a in "$@"; do
      case "''${a,,}" in
        *.apk | *.aab)
          f="$(full_path "$a")"
          [[ -f $f ]] || die "File not found: $f"
          files+=("$f") ;;
        *) keys+=("$a") ;;
      esac
    done
    (( ''${#keys[@]} <= 1 )) || die "pmc sign takes .apk and .aab files and one key, not: ''${keys[*]}"
    if (( ''${#files[@]} == 0 )); then
      step "Files to sign"
      pick_files "Files to sign" "''${OUTPUT:-$(default_output_dir)}" one
      files=("''${PICKED[@]}")
    fi

    select_key "''${keys[0]:-}"
    for f in "''${files[@]}"; do
      out="$(signed_path "$f" "-signed")"
      step "Signing $(basename "$f")"
      sign_file "$f" "$out"
    done
  }

  # release_notes <tag> <title> <exists>  -> NOTES: the release notes, picked
  # from what there is: written in nvim, the F-Droid changelog of this
  # version, the titles of the commits since the last release, a file, or (a
  # release that exists) its own. Empty when its own are kept.
  NOTES=""
  release_notes() {
    local tag="$1" title="$2" exists="$3" suggestion="" choice fl since upto log_notes="" count=0 commits_label=""
    local -a options=()
    NOTES=""
    step "Release notes"
    fl="$(fastlane_dir)"
    if (( ! IS_TEST )) && [[ -n $VERSION_CODE && -f $fl/changelogs/$VERSION_CODE.txt ]]; then
      # The F-Droid (fastlane) changelog of this version, when there is one.
      suggestion="$fl/changelogs/$VERSION_CODE.txt"
      info "Found F-Droid changelog: $suggestion"
    fi
    # The commits since the release before this one: up to the tag, or to
    # HEAD, where the tag is going to be made.
    upto=HEAD
    if [[ -n $tag ]] && tag_exists "$tag"; then upto="refs/tags/$tag"; fi
    since="$(last_release_tag "''${tag:-v$VERSION_NAME}")"
    log_notes="$(commit_notes "$since" "$upto")"
    if [[ -n $BUILD_PUBLISH ]]; then
      NOTES="$suggestion"
      if [[ -z $NOTES ]]; then
        NOTES="$WORK/release-notes.md"
        printf '%s\n' "''${log_notes:-$title}" > "$NOTES"
      fi
      return 0
    fi
    if [[ -n $log_notes ]]; then
      count="$(grep -c "" <<< "$log_notes")"
      commits_label="The titles of the $count commit$([[ $count == 1 ]] || echo s)"
      if [[ -n $since ]]; then commits_label+=" since $since"; else commits_label+=" before it (no earlier release)"; fi
    fi
    options=("Write them in nvim")
    if [[ -n $suggestion ]]; then options+=("Use the F-Droid changelog"); fi
    if [[ -n $commits_label ]]; then options+=("$commits_label"); fi
    options+=("Use a notes file")
    if (( exists )); then options+=("Keep the current release notes"); fi
    choice="$(choose "How do you want to add release notes?" "''${options[@]}")"

    case "$choice" in
      "Write them in nvim")
        NOTES="$WORK/release-notes.md"
        if (( exists )); then
          # Start from the current notes.
          gh release view "$tag" --json body -q .body > "$NOTES" 2>/dev/null || true
        elif [[ -n $suggestion ]]; then
          # Start from the F-Droid changelog.
          cp "$suggestion" "$NOTES"
        else
          printf '## %s\n\n- \n' "$title" > "$NOTES"
        fi
        open_editor "$NOTES"
        [[ -n $(tr -d '[:space:]-' < "$NOTES") ]] || die "Release notes are empty — cancelled." ;;
      "Use the F-Droid changelog")
        NOTES="$suggestion" ;;
      "The titles of"*)
        NOTES="$WORK/release-notes.md"
        printf '%s\n' "$log_notes" > "$NOTES" ;;
      "Use a notes file")
        NOTES="$(full_path "$(ask "Notes file path")")"
        [[ -f $NOTES ]] || die "Notes file not found: $NOTES" ;;
      *)
        NOTES="" ;;
    esac
    if [[ -n $NOTES ]]; then
      info "Release notes:"
      sed 's/^/      │ /' "$NOTES" >&2
      if [[ $choice == "The titles of"* ]] && confirm "Edit them first (nvim)?" n; then
        open_editor "$NOTES"
        [[ -n $(tr -d '[:space:]-' < "$NOTES") ]] || die "Release notes are empty — cancelled."
      fi
    fi
  }

  # github_step <version> <file>...  -> the files in a GitHub release
  # (RELEASE_TAG): its tag and title, its notes, F-Droid's changelog when this
  # version has none, the tag made and pushed, then the upload. A test build
  # goes out as a pre-release.
  RELEASE_TAG=""
  github_step() {
    local version="$1" tag exists=0 title changelog_notes f
    local -a pre=()
    shift
    need gh
    gh auth status >/dev/null 2>&1 || die "GitHub CLI is not logged in. Run: gh auth login"

    # The tag's name and the title. The tag itself is made once the notes are
    # written, so a changelog written for this version is in it.
    step "GitHub release"
    if [[ -n $BUILD_PUBLISH ]]; then
      # Let GitHub tag the pushed commit. Never make a local commit, edit
      # the working tree or replace existing release assets unattended.
      tag="v$version"
      title="$APP_LABEL $tag"
      RELEASE_TAG="$tag"
      if gh release view "$tag" -R "$GH_REPO" >/dev/null 2>&1; then
        gh release upload "$tag" "$@" -R "$GH_REPO"
      else
        local commit
        commit="$(git rev-parse HEAD)"
        release_notes "$tag" "$title" 0
        gh release create "$tag" "$@" --target "$commit" --title "$title" --notes-file "$NOTES" -R "$GH_REPO"
      fi
      ok "Published $tag on GitHub"
      return 0
    fi
    tag="$(ask "Tag name" "''${version:+v$version}")"
    [[ -n $tag ]] || die "A tag name is needed."
    RELEASE_TAG="$tag"
    if gh release view "$tag" >/dev/null 2>&1; then exists=1; fi
    if (( exists )); then ok "Release $tag already exists — files will be added to it"
    else info "Release $tag does not exist yet — it will be created"; fi
    title="$(ask "Release title" "$APP_LABEL $tag")"

    release_notes "$tag" "$title" "$exists"
    # F-Droid's "What's new" for this version: these notes, when it has none.
    # Not for a test build, whose version codes are not the app's, nor for
    # what is not an Android app.
    if (( ! IS_TEST )) && [[ $KIND == apk ]]; then
      changelog_notes="$NOTES"
      if [[ -z $NOTES ]] && (( exists )); then
        changelog_notes="$WORK/current-notes.md"
        gh release view "$tag" --json body -q .body > "$changelog_notes" 2>/dev/null || true
      fi
      fdroid_changelog "$changelog_notes" "$@"
    fi

    # The tag, with what pmc wrote for this release committed first.
    step "Tag"
    if tag_exists "$tag"; then
      ok "Tag $tag exists locally"
      commit_release_files "they come after tag $tag, which exists already"
    else
      commit_release_files
      caution "Tag $tag does not exist yet"
      info "It will point to: $(git log -1 --format='%h %s')"
      [[ -z $(git status --porcelain --untracked-files=no) ]] || caution "You have uncommitted changes — they are NOT part of this tag."
      confirm "Create tag $tag?" y || die "Cancelled."
      git tag -a "$tag" -m "$tag"
      ok "Created tag $tag"
    fi
    if [[ -z $(git ls-remote --tags origin "refs/tags/$tag" 2>/dev/null) ]]; then
      confirm "Push tag $tag to GitHub?" y || die "Cancelled (the release needs the tag on GitHub)."
      git push origin "refs/tags/$tag"
      ok "Pushed tag $tag"
    else
      ok "Tag $tag is on GitHub"
    fi
    # The commit pmc just made, on GitHub's branch too.
    if (( COMMITTED )) && git rev-parse --abbrev-ref '@{u}' >/dev/null 2>&1; then
      if confirm "Push $(git branch --show-current) to GitHub as well (it has the commit pmc made)?" y; then
        git push || caution "Pushing the branch failed; the tag and the release do not need it."
      fi
    fi

    # The upload.
    step "Publishing to GitHub"
    info "Tag:   $tag"
    info "Title: $title"
    if (( IS_TEST )); then
      pre=(--prerelease)
      info "Kind:  a pre-release (a test build)"
    fi
    for f in "$@"; do info "File:  $f"; done
    confirm "Publish now?" y || die "Cancelled."
    if (( exists )); then
      gh release upload "$tag" "$@" --clobber
      if [[ -n $NOTES ]]; then gh release edit "$tag" --title "$title" --notes-file "$NOTES" "''${pre[@]}"
      else gh release edit "$tag" --title "$title" "''${pre[@]}"; fi
    else
      gh release create "$tag" "$@" --verify-tag --title "$title" --notes-file "$NOTES" "''${pre[@]}"
    fi
    ok "Published: $(gh release view "$tag" --json url -q .url 2>/dev/null || echo "$tag")"
  }

  # choose_many "Question" <suggested numbers> item...  -> CHOSEN: the numbers
  # of the items picked (1 3, or 1-3); Enter takes the suggestion, marked •
  CHOSEN=()
  choose_many() {
    local question="$1" suggested="$2" item reply word first last n i=0 bad mark
    local -a words=()
    shift 2
    for item in "$@"; do
      i=$((i + 1))
      mark=" "
      if [[ " $suggested " == *" $i "* ]]; then mark="$C_SUCCESS•$C_RESET"; fi
      printf '    %s%2d%s %s %s\n' "$C_ACCENT" "$i" "$C_RESET" "$mark" "$item" >&2
    done
    while true; do
      reply="$(ask "$question (numbers)" "$suggested")"
      if [[ $reply == q ]]; then die "Cancelled."; fi
      CHOSEN=()
      bad=""
      read -r -a words <<< "$reply"
      for word in "''${words[@]}"; do
        if [[ $word =~ ^([0-9]+)(-([0-9]+))?$ ]]; then
          first=$((10#''${BASH_REMATCH[1]}))
          last=$((10#''${BASH_REMATCH[3]:-''${BASH_REMATCH[1]}}))
          if (( first >= 1 && last <= $# && first <= last )); then
            for (( n = first; n <= last; n++ )); do
              if ! in_list "$n" "''${CHOSEN[@]}"; then CHOSEN+=("$n"); fi
            done
            continue
          fi
        fi
        bad="$word"
      done
      if [[ -n $bad ]]; then
        caution "Not a number from the list: $bad"
      elif (( ''${#CHOSEN[@]} == 0 )); then
        caution "Pick at least one."
      else
        return 0
      fi
    done
  }

  # publish_targets [github|repo|testrepo]  -> TARGETS: where these files go,
  # picked from the places there are here — GitHub, your F-Droid repository,
  # the test repository, F-Droid, the project's own publish-apk- scripts —
  # with the likely ones suggested; or the one named. A test build goes to
  # the test repository (or GitHub, as a pre-release) and the project's
  # publish-apk-test scripts, never to the others.
  TARGETS=()
  publish_targets() {
    local dest="''${1:-}" n conf what s v
    local -a ids=() labels=() suggest=()
    step "Where to publish"
    find_github_repo
    if [[ -n $GH_REPO && $BUILD_PUBLISH != test ]]; then
      ids+=(github)
      what="a release on $GH_REPO"
      if (( IS_TEST )); then what="a pre-release on $GH_REPO"; fi
      labels+=("GitHub                   $C_DIM$what$C_RESET")
      if (( ! IS_TEST )); then suggest+=("''${#ids[@]}"); fi
    fi
    if (( ! IS_TEST )) && [[ -n $APP_ID ]]; then
      find_own_repo
      if [[ -n $OWN_REPO ]]; then
        conf="$(own_app_conf)"
        if [[ -n $conf ]]; then
          if [[ -n $BUILD_PUBLISH && -z $GH_REPO ]]; then die "Your F-Droid repository needs a GitHub release of this build."; fi
          ids+=(own)
          labels+=("Your F-Droid repository  $C_DIM$OWN_REPO, as $(basename "$conf" .conf)$C_RESET")
          suggest+=("''${#ids[@]}")
        elif [[ -z $BUILD_PUBLISH ]]; then
          ids+=(own)
          labels+=("Your F-Droid repository  $C_DIM$OWN_REPO — $APP_LABEL is not in it yet$C_RESET")
        fi
      fi
    fi
    if [[ -n $APP_ID && $BUILD_PUBLISH != release ]]; then
      find_test_repo
      if [[ -n $TEST_REPO ]]; then
        ids+=(test)
        labels+=("Test repository          $C_DIM$TEST_REPO, for testers$C_RESET")
        if (( IS_TEST )); then suggest+=("''${#ids[@]}"); fi
      fi
    fi
    if (( ! IS_TEST )) && [[ -z $BUILD_PUBLISH && -n $APP_ID && -n $FDROID_SUBMIT && -x $FDROID_SUBMIT ]]; then
      fdroid_lookup
      ids+=(fdroid)
      if fdroid_built_elsewhere; then
        what="built from $(recipe_field "$FD_RECIPE" Repo): updated there"
      elif [[ -n $FD_MR_IID ]]; then
        what="into your merge request !$FD_MR_IID"
        suggest+=("''${#ids[@]}")
      elif [[ -n $FD_OUT || -n $FD_RECIPE ]]; then
        what="an update, in a new merge request"
        suggest+=("''${#ids[@]}")
      else
        what="not on F-Droid yet: a first submission"
      fi
      labels+=("F-Droid                  $C_DIM$what$C_RESET")
    fi
    # The project's own publish-apk- scripts: for a test build its test ones
    # (publish-apk-test…), for a release the others.
    while IFS= read -r s; do
      if [[ -z $s ]] || is_repo_script "$s"; then continue; fi
      v="$(basename "''${s%.*}")"
      v="''${v#publish-apk-}"
      if (( IS_TEST )) && [[ $v != test* ]]; then continue; fi
      if (( ! IS_TEST )) && [[ $v == test* ]]; then continue; fi
      ids+=("script:$s")
      labels+=("$(printf '%-24s %s' "$(basename "$s")" "$C_DIM$(script_description "$s")$C_RESET")")
    done < <(publish_scripts apk)
    if [[ -n $BUILD_PUBLISH ]]; then
      (( ''${#ids[@]} )) || die "No configured destination for this $BUILD_PUBLISH build of $APP_LABEL."
      TARGETS=("''${ids[@]}")
      for n in "''${labels[@]}"; do info "To: $n"; done
      return 0
    fi
    (( ''${#ids[@]} )) || die "Nowhere to publish from here: no GitHub remote, F-Droid repository or F-Droid wizard."
    TARGETS=()
    if [[ -n $dest ]]; then
      case "$dest" in
        repo) n=own ;;
        testrepo) n="test" ;;
        *) n="$dest" ;;
      esac
      if [[ $n == own && ! -d $PMC_FDROID_REPO/apps ]]; then
        die "Your F-Droid repository is not at $PMC_FDROID_REPO (no apps/ there; pmc.fdroidRepo, or PMC_FDROID_REPO, names another)."
      fi
      in_list "$n" "''${ids[@]}" || die "$(publish_place "$dest") is not a place this can be published to here."
      TARGETS=("$n")
      info "To: $(publish_place "$dest")"
      return 0
    fi
    choose_many "Publish to" "''${suggest[*]}" "''${labels[@]}"
    for n in "''${CHOSEN[@]}"; do TARGETS+=("''${ids[n - 1]}"); done
  }

  # publish_place <github|repo|testrepo>  -> how that place is called
  publish_place() {
    case "$1" in
      github) echo "GitHub" ;;
      repo) echo "Your F-Droid repository" ;;
      testrepo) echo "The test repository" ;;
      *) echo "$1" ;;
    esac
  }

  # pmc publish [github|repo|testrepo] [<file>...]  -> a release, published
  # where you pick (or to the place named): an Android app's by pmc
  # (apk_publish), any other kind's by kind_publish
  cmd_publish() {
    local dest=""
    case "''${1:-}" in
      github | repo | testrepo) dest="$1"; shift ;;
      test-repo) dest=testrepo; shift ;;
    esac
    project_kind publish
    if [[ $KIND == apk ]]; then
      apk_publish "$dest" "$@"
    else
      [[ $dest == "" || $dest == github ]] || die "$(publish_place "$dest") takes Android apps; this is $(kind_label "$KIND")."
      kind_publish "$dest" "$@"
    fi
  }

  # apk_publish <github|repo|testrepo|""> [<file>...]  -> an Android app's
  # release: signatures checked, then published where you pick
  apk_publish() {
    local dest="$1"
    shift
    need git

    # Paths are taken as typed where pmc started (full_path).
    local -a files=()
    local f
    for f in "$@"; do
      f="$(full_path "$f")"
      [[ -f $f ]] || die "File not found: $f"
      files+=("$f")
    done

    if [[ -z $BUILD_PUBLISH ]]; then
      step "Project"
      open_project
      git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "$PWD is not a git repository."
    fi

    # --- No files given: a new version built now, or files from builds/
    if (( ''${#files[@]} == 0 )); then
      pick_app
      version_step "Raise the version and build a new release?"
      if (( VERSION_RAISED )) || { [[ $VER_SOURCE == none ]] && confirm "Build a new release first?" n; }; then
        build_app release
        files=("''${BUILT_FILES[@]}")
      else
        step "Files to publish"
        pick_files "Files to publish" "''${OUTPUT:-$(default_output_dir)}" set
        files=("''${PICKED[@]}")
      fi
    fi

    # --- The signatures, and that the key matches the last release
    step "Checking signatures"
    check_published_key
    local i status sha problem out
    for i in "''${!files[@]}"; do
      f="''${files[$i]}"
      case "''${f,,}" in
        *.apk | *.aab) ;;
        *)
          info "$(basename "$f") — not an APK or AAB, attached as it is"
          continue ;;
      esac
      problem=0
      status="$(signature_status "$f")"
      case "$status" in
        release)
          sha="$(cert_sha "$f")"
          if [[ $PUB_STATE == found && $sha != "$PUB_SHA" ]]; then
            caution "$(basename "$f") — signed with a DIFFERENT key than $PUB_TAG"
            problem=1
          else
            ok "$(basename "$f") — signed"
          fi ;;
        debug)
          caution "$(basename "$f") — signed with a DEBUG key (not for release)"
          problem=1 ;;
        unsigned)
          caution "$(basename "$f") — NOT signed"
          problem=1 ;;
      esac
      if (( problem )) && [[ -n $BUILD_PUBLISH ]]; then die "Check the signing key before publishing $f."; fi
      if (( problem )) && confirm "Sign $(basename "$f") with your release key now?" y; then
        select_key
        out="$(signed_path "$f" "")"
        sign_file "$f" "$out"
        files[i]="$out"
      fi
    done

    # --- What the files are: read from an APK, a release one rather than a
    # debug build. A test build (its id or version says so) goes to testers.
    local version="" first_apk=""
    for f in "''${files[@]}"; do
      if [[ ''${f,,} == *.apk && -z $first_apk ]]; then first_apk="$f"; fi
      if [[ ''${f,,} == *.apk && $(basename "''${f,,}") != *debug* ]]; then first_apk="$f"; break; fi
    done
    if [[ -n $first_apk ]]; then
      read_apk_info "$first_apk"
      version="$VERSION_NAME"
      if [[ -n $BUILD_PUBLISH ]]; then
        [[ -n $APP_ID ]] || die "Cannot read the app id from $first_apk. Check aapt2."
        # One batch has one destination, so every APK must belong there.
        local app="$APP_ID"
        for f in "''${files[@]}"; do
          if [[ ''${f,,} != *.apk || $f == "$first_apk" ]]; then continue; fi
          read_apk_info "$f"
          if [[ $APP_ID != "$app" || $VERSION_NAME != "$version" ]]; then
            die "The APKs contain different apps or versions. Select a single app and flavor."
          fi
        done
      fi
    else
      [[ -z $BUILD_PUBLISH ]] || die "No APK saved by this build."
      # An AAB only: the version comes from its name (…-v1.2.3.aab).
      version="$(basename "''${files[0]}" | sed -n 's/.*[-_]v\{0,1\}\([0-9][0-9A-Za-z.]*[0-9A-Za-z]\).*/\1/p')"
      APP_LABEL="$(basename "''${files[0]}" | sed 's/[-_]v\{0,1\}[0-9].*//; s/\.[^.]*$//')"
    fi
    IS_TEST=0
    if [[ $APP_ID == *.test || $APP_ID =~ \.test\.v[0-9]+_[0-9]+_[0-9]+$ || $version == *-test.* ]]; then
      IS_TEST=1
      info "A test build: $APP_LABEL $version''${APP_ID:+ ($APP_ID)}"
    fi
    if [[ $BUILD_PUBLISH == test && $IS_TEST == 0 || $BUILD_PUBLISH == release && $IS_TEST == 1 ]]; then
      die "The APK ($APP_ID $version) does not match the requested $BUILD_PUBLISH build."
    fi

    # --- Where to, then each place: GitHub first, the others take its tag
    publish_targets "$dest"
    RELEASE_TAG="v$version"
    if in_list github "''${TARGETS[@]}"; then
      github_step "$version" "''${files[@]}"
    elif in_list test "''${TARGETS[@]}"; then
      # No GitHub release: the notes are what's new in the test repository.
      release_notes "" "$APP_LABEL $version" 0
    fi
    if in_list own "''${TARGETS[@]}"; then own_repo_step "$version" "$RELEASE_TAG" "''${files[@]}"; fi
    if in_list test "''${TARGETS[@]}"; then test_repo_step "''${files[@]}"; fi
    if in_list fdroid "''${TARGETS[@]}"; then fdroid_step "$version"; fi
    for f in "''${TARGETS[@]}"; do
      if [[ $f != script:* ]]; then continue; fi
      publish_script "''${f#script:}" PMC_ANSWER_VERSION="$version" PMC_ANSWER_TAG="$RELEASE_TAG" \
        PMC_ANSWER_FILES="$(printf '%s\n' "''${files[@]}")"
    done
  }

  # pmc limited [--memory <size>] <command> [argument]...  -> the command run
  # the way pmc runs builds: among them, in their share of RAM, on swap past
  # it (see "memory: builds on swap"). For anything heavy that is not one of
  # pmc's steps: tests, lint, a one-off Gradle task, java -jar, cargo, npm.
  # pmc's status is the command's.
  cmd_limited() {
    local rc=0
    case "''${1:-}" in
      -h | --help) help_output limited; exit 0 ;;
      --memory) [[ -n ''${2:-} ]] || die "--memory needs a size (like 12G or 75%) or none"; MEMORY_OPT="$2"; shift 2 ;;
      --memory=*) MEMORY_OPT="''${1#*=}"; shift ;;
    esac
    if [[ ''${1:-} == -- ]]; then shift; fi
    [[ $# -gt 0 ]] || die "Which command? pmc limited ./gradlew test"
    trap memory_release EXIT
    memory_limit
    memory_scope "$@"
    "$@" || rc=$?
    exit "$rc"
  }

  # What pmc kept for this project (the app, the flavor, a version, the
  # kind), gone.
  cmd_forget() {
    local kept line
    if [[ -z $(projects_root) ]]; then enter_project; fi
    # shellcheck disable=SC2016 # $k is jq's
    kept="$(jq -r --arg k "$(state_key)" '.[$k] // {} | to_entries[] | "\(.key): \(.value)"' "$PMC_STATE" 2>/dev/null || true)"
    if [[ -z $kept ]]; then
      ok "Nothing kept for $(state_key)"
      return 0
    fi
    info "Kept for $(state_key):"
    while IFS= read -r line; do info "  $line"; done <<< "$kept"
    # shellcheck disable=SC2016 # $k is jq's
    state_edit 'del(.[$k])'
    ok "Forgotten: the next build asks again"
  }

  # ---------------------------------------------------------------- F-Droid
  #
  # The F-Droid wizard is its own program (fdroid-submit.sh, next to this
  # file), run as it is. These are its options under readable names; anything
  # else after `pmc fdroid` goes to the wizard unchanged.

  cmd_fdroid() {
    [[ -n $FDROID_SUBMIT && -x $FDROID_SUBMIT ]] || die "the F-Droid wizard is not built into this pmc"
    # It can build the app (fdroid build): among the builds, like pmc's own.
    memory_scope
    case "''${1:-}" in
      status) shift; exec "$FDROID_SUBMIT" --status "$@" ;;
      pr) shift; exec "$FDROID_SUBMIT" --pull-request "$@" ;;
      forget) shift; fdroid_forget "$@" ;;
      *) exec "$FDROID_SUBMIT" "$@" ;;
    esac
  }

  # Forgetting is not undoable, and forgetting everything takes every app's
  # task with it, so that one asks first (-y answers for you).
  fdroid_forget() {
    local what="" name="" yes=0
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --app | --task)
          [ -z "$what" ] || die "pmc fdroid forget: --app or --task, not both"
          what="''${1#--}"
          name="''${2:-}"
          if [ -z "$name" ] && [ "$what" = app ]; then die "which app? pmc fdroid forget --app <application-id>"; fi
          [ -n "$name" ] || die "which task? pmc fdroid forget --task <name>"
          shift 2 ;;
        -y | --yes) yes=1; shift ;;
        *) die "pmc fdroid forget takes nothing, --app <application-id> or --task <name>" ;;
      esac
    done
    case "$what" in
      app) exec "$FDROID_SUBMIT" --forget-app "$name" ;;
      task) exec "$FDROID_SUBMIT" --forget-task "$name" ;;
    esac
    if [ "$yes" = 0 ]; then
      confirm "Forget every remembered answer and every app's F-Droid task?" n || die "Cancelled."
    fi
    exec "$FDROID_SUBMIT" --forget
  }

  # ---------------------------------------------------------------- building on another machine
  #
  # `pmc build … -m [<machine>]` builds on another of your machines (from
  # the Matrix at the last rebuild: not this one, not a phone, not one on
  # the open internet), picked from a list unless named. The projects are
  # pm's there too, so nothing is copied: git takes the branch there.
  #
  #   1. Here: the branch must be on origin with this branch folder's
  #      commits (pushing them is offered). What is not committed is not in
  #      the build, and pmc says so. A build of the project still going
  #      there stops it (pmc remote-check): both would use its <group>/main.
  #      Its secrets/ and scripts/, when Syncthing has not brought them, are
  #      offered to copy from here (into the report folder there, carry/).
  #   2. There, in a tmux session (pmc remote-attach starts it and attaches
  #      this terminal; pmc remote-run runs the steps), so the build goes on
  #      when this terminal closes or detaches:
  #      a. pmc remote-prepare: the project's <group>/main, made first when
  #         that machine has none (pm clone; into a project folder Syncthing
  #         made, main is cloned), switched to the branch and brought up to
  #         origin's; then carry/ goes into the project.
  #      b. pmc remote-build: built by pmc there, with its questions on this
  #         terminal, its secrets/ and scripts/. The files go
  #         into its builds/, which Syncthing shares between the machines.
  #      A build that is done, or stopped with Ctrl+C, closes the session; one
  #      that failed leaves it, showing why. Detached, it is waited for here
  #      (pmc remote-state). With no terminal here, there is no tmux: pmc
  #      remote-run runs over SSH, as long as this does.
  #   3. Back here: the version the build wrote (pubspec.yaml,
  #      build.gradle), into this branch folder, as a build here leaves it;
  #      there, those files go back to what git has, so the next build
  #      updates cleanly. And what it kept (the app, the flavor, a version),
  #      into this machine's answers (PMC_REMOTE_REPORT).
  #
  # The help does not show the remote-* commands; PMC_REMOTE_MIN is the
  # first pmc that answers them this way.

  PMC_REMOTE_MIN="1.8.0"
  MACHINE=""          # -m: the machine named, or ? to ask which
  MACHINE_NAME=""
  MACHINE_DESC=""
  MACHINE_HOST=""     # user@address
  MACHINE_SSH=()      # ssh's options for it: its port, and how long to wait
  MACHINE_WATCH=""    # the command that watches a tmux session there, given its name

  # remote_note <what> <value>...  -> in a build sent from another machine, a
  # line of PMC_REMOTE_REPORT: what pmc there brings back or keeps too
  remote_note() {
    local IFS=$'\t'
    if [[ -n ''${PMC_REMOTE_REPORT:-} ]]; then
      printf '%s\n' "$*" >> "$PMC_REMOTE_REPORT" 2>/dev/null || true
    fi
    return 0
  }

  # machines  -> the machines a build can be sent to, one line each: name,
  # user, address, SSH port, description (tab-separated)
  machines() {
    local line
    while IFS= read -r line; do
      if [[ -n $line && ''${line%%$'\t'*} != "''${HOSTNAME:-}" ]]; then printf '%s\n' "$line"; fi
    done <<< "$PMC_MACHINES"
  }

  # is_machine <word>  -> success when it names one of them, or this machine
  is_machine() {
    local -a names=()
    if [[ $1 == "''${HOSTNAME:-}" ]]; then return 0; fi
    mapfile -t names < <(machines | cut -f1)
    in_list "$1" "''${names[@]}"
  }

  # pick_machine  -> MACHINE_NAME, its description and how to reach it: the
  # one -m named, else picked from the list, even when it has only one
  pick_machine() {
    local line name user ip port desc n
    local -a lines=() names=() labels=()
    mapfile -t lines < <(machines)
    for line in "''${lines[@]}"; do
      IFS=$'\t' read -r name user ip port desc <<< "$line"
      names+=("$name")
      labels+=("$(printf '%-16s %s' "$name" "$C_DIM$desc$C_RESET")")
    done
    (( ''${#names[@]} )) || die "No other machine to build on: the Matrix has none but this one and phones."
    if [[ $MACHINE != "?" ]]; then
      n="$(list_index "$MACHINE" "''${names[@]}")"
      (( n > 0 )) || die "Not a machine to build on: $MACHINE (they are: ''${names[*]})"
    else
      prompt_has_tty || die "No terminal to ask which machine to build on: name it, like pmc build -m ''${names[0]}"
      n="$(prompt_choice "Build on which machine?" "''${labels[@]}")" || die "Cancelled."
    fi
    IFS=$'\t' read -r MACHINE_NAME user ip port MACHINE_DESC <<< "''${lines[n - 1]}"
    MACHINE_HOST="$user@$ip"
    MACHINE_SSH=(-p "$port" -o ConnectTimeout=10 -o LogLevel=ERROR)
    MACHINE_WATCH="ssh -t -p $port $MACHINE_HOST pmc remote-attach"
  }

  # on_machine <command> [argument]...  -> the command run there, without a
  # terminal (for what pmc reads), in the home folder
  on_machine() {
    ssh -T "''${MACHINE_SSH[@]}" "$MACHINE_HOST" "$(printf '%q ' "$@")"
  }

  # machine_failed <status> <its error output>  -> why pmc there could not
  # be asked, said, and stopped
  machine_failed() {
    local rc="$1" err="$2"
    if [[ $rc == 127 ]] || grep -qsi 'command not found' "$err"; then
      die "$MACHINE_NAME has no pmc: it comes with the cli-android or ide-android profile (services.project-manager.pmc.enable)."
    fi
    tail -n 5 "$err" >&2 2>/dev/null || true
    if [[ $rc == 255 ]]; then die "Could not reach $MACHINE_NAME over SSH (is it on, and on Tailscale?)."; fi
    die "pmc on $MACHINE_NAME failed (exit code $rc)."
  }

  # machine_key  -> --key the way pmc there finds it: a file in secrets/ by
  # its name there (Syncthing keeps secrets/ the same), anything else as typed
  machine_key() {
    local f root
    f="$(full_path "$KEY")"
    root="$(projects_root)"
    if [[ ! -e $f ]]; then printf '%s\n' "$KEY"; return 0; fi
    if [[ -n $root && $f == "$root/secrets/"* ]]; then printf '%s\n' "''${f#"$root/secrets/"}"; return 0; fi
    die "--key $KEY is a file on this machine only: put it in secrets/ (Syncthing takes it to $MACHINE_NAME), or build here."
  }

  # branch_on_origin <branch>  -> the branch on origin with this branch
  # folder's commits, when you say so (pushing them is offered); what is not
  # committed here, and what origin has that this folder has not, said
  branch_on_origin() {
    local branch="$1" ahead behind
    local -a changed=()
    mapfile -t changed < <(git -C "$BRANCH_DIR" status --porcelain 2>/dev/null)
    if (( ''${#changed[@]} )); then
      caution "What is not committed here is not in the build (git status lists it)."
    fi
    git -C "$BRANCH_DIR" fetch -q origin "$branch" 2>/dev/null || true
    if ! git -C "$BRANCH_DIR" rev-parse -q --verify "refs/remotes/origin/$branch" >/dev/null; then
      caution "$branch is not on origin, where $MACHINE_NAME takes it from."
      confirm "Push $branch to origin?" y || die "Nothing to build there: $branch is not on origin."
      git -C "$BRANCH_DIR" push -u origin "$branch" || die "git push failed (see above)."
      return 0
    fi
    ahead="$(git -C "$BRANCH_DIR" rev-list --count "origin/$branch..HEAD")"
    behind="$(git -C "$BRANCH_DIR" rev-list --count "HEAD..origin/$branch")"
    if (( ahead > 0 )); then
      caution "Not on origin yet: the last $ahead of this folder's commits (git log origin/$branch..)."
      if confirm "Push them first?" y; then
        git -C "$BRANCH_DIR" push origin "HEAD:refs/heads/$branch" \
          || die "git push failed (see above). If origin has commits this folder has not, pm pl brings them first."
      else
        caution "$MACHINE_NAME builds origin's $branch, without them."
      fi
    fi
    if (( behind > 0 )); then
      caution "Not here yet: $behind of origin's commits (git log ..origin/$branch). They are in the build; pm pl brings them here."
    fi
    return 0
  }

  # machine_tty <command> [argument]...  -> the command run there on this
  # terminal, for its questions (without one when there is none here)
  machine_tty() {
    if prompt_has_tty; then
      ssh -t "''${MACHINE_SSH[@]}" "$MACHINE_HOST" "$(printf '%q ' "$@")" < /dev/tty >&2
    else
      ssh -T "''${MACHINE_SSH[@]}" "$MACHINE_HOST" "$(printf '%q ' "$@")" < /dev/null >&2
    fi
  }

  # machine_wait <session> <project> <group> <report>  -> MACHINE_RC, the
  # exit code of the build in that tmux session there, once this terminal is
  # back from it; MACHINE_KEPT=1 when the session stays, showing why it
  # failed. Still going (detached, or the connection dropped), it is waited
  # for: Enter watches it again, to answer what it asks; Ctrl+C stops the
  # waiting, not the build.
  MACHINE_RC=0
  MACHINE_KEPT=0
  machine_wait() {
    local session="$1" state said=0
    shift
    while :; do
      state="$(on_machine pmc remote-state "$@" "$session" 2>/dev/null)" || state=""
      case "$state" in
        done$'\t'*)
          MACHINE_RC="''${state#*$'\t'}"
          [[ $MACHINE_RC =~ ^[0-9]+$ ]] || MACHINE_RC=1
          MACHINE_KEPT=0
          if (( MACHINE_RC != 0 && MACHINE_RC != 130 )); then MACHINE_KEPT=1; fi
          return 0
          ;;
        stopped)
          caution "It ended without saying how: its tmux session was closed, or $MACHINE_NAME restarted."
          MACHINE_RC=1
          MACHINE_KEPT=0
          return 0
          ;;
      esac
      if (( ! said )); then
        step "Still building on $MACHINE_NAME, in its tmux session $session"
        info "Waiting here for it to end, to bring back what it writes."
        info "''${C_DIM}Enter watches it again (to answer what it asks); Ctrl+C stops the waiting, not the build.''${C_RESET}"
        said=1
      fi
      if read -r -t 10 < /dev/tty; then
        machine_tty pmc remote-attach "$session" || true
        said=0
      fi
    done
  }

  # remote_build [variant]  -> pmc build [variant] on another machine (-m):
  # the branch taken there by git and built there, in a tmux session; the
  # version it wrote and what it kept brought back
  remote_build() {
    local variant="''${1:-}" root name group sub branch url commit report out err version what a b c key rel f rc=0 home="" busy="" session=""
    local -a has=() missing=() args=() env_args=() run=() saved=() built=()
    root="$(projects_root)"
    [[ -n $root ]] || die "pmc builds a project of $PMC_PROJECTS_ROOT on another machine, by its branch: this is not in one."
    # What to build is settled here, before anything happens there: the
    # files are the same, and a wrong variant fails at once. (A kind of the
    # project's own scripts settles without the branch folder.)
    project_kind build
    if [[ -z $BRANCH_DIR ]]; then enter_branch; fi
    [[ -n $BRANCH_DIR ]] || die "$(basename "$root") has no branch folder (branches/<branch>) to build."
    variant="$(build_variant "$variant")" || exit 1
    name="$(basename "$root")"
    sub="''${PWD#"$BRANCH_DIR"}"
    sub="''${sub#/}"
    group="$(basename "$(dirname "$BRANCH_DIR")")"
    url="$(git -C "$BRANCH_DIR" remote get-url origin 2>/dev/null)" \
      || die "$BRANCH_DIR has no origin, which the other machine takes the branch from (git remote add origin <url>)."
    branch="$(git -C "$BRANCH_DIR" symbolic-ref --short -q HEAD)" \
      || die "$BRANCH_DIR is on no branch (a detached HEAD): check one out first."

    pick_machine
    step "Build on $MACHINE_NAME"
    info "Machine: $C_BOLD$MACHINE_NAME$C_RESET''${MACHINE_DESC:+  $C_DIM$MACHINE_DESC$C_RESET}"
    info "Branch:  $C_BOLD$branch$C_RESET  $C_DIM$BRANCH_DIR$C_RESET"
    err="$WORK/machine-error"
    out="$(on_machine pmc version 2>"$err")" || machine_failed "$?" "$err"
    version="''${out##* }"
    if [[ $(printf '%s\n' "$PMC_REMOTE_MIN" "$version" | sort -V | sed -n 1p) != "$PMC_REMOTE_MIN" ]]; then
      die "pmc on $MACHINE_NAME is ''${version:-unknown}, older than $PMC_REMOTE_MIN: rebuild $MACHINE_NAME first."
    fi
    # Under the home folder there: where the steps there say what they did.
    report=".cache/pmc/sent/$name/$group/$branch"

    # What it has of the project, unless a build of it is still going there:
    # it would be in the same <group>/main.
    out="$(on_machine pmc remote-check "$name" "$group" "$report" 2>"$err")" || machine_failed "$?" "$err"
    while IFS=$'\t' read -r a b c; do
      case "$a" in
        busy) busy="$b"; what="$c" ;;
        home) home="$b" ;;
        has) has+=("$b") ;;
      esac
    done <<< "$out"
    if [[ $busy == - ]]; then
      die "A build of $name ($what) is still going on $MACHINE_NAME, with no tmux session to watch: build again once it is done."
    elif [[ -n $busy ]]; then
      caution "A build of $name ($what) is still going on $MACHINE_NAME, in its tmux session $busy."
      if prompt_has_tty && confirm "Watch it?" y; then machine_tty pmc remote-attach "$busy" || true; fi
      die "Nothing was started: build again once it is done ($MACHINE_WATCH $busy watches it)."
    fi
    [[ -n $home ]] || die "$MACHINE_NAME did not say where it has $name."
    branch_on_origin "$branch"
    commit="$(git -C "$BRANCH_DIR" rev-parse HEAD)"

    # Its secrets/ and scripts/ when Syncthing has not brought them: copied
    # into the report folder there, and into the project once the branch is
    # ready there (a project that is not there yet is made first).
    for a in secrets scripts; do
      if [[ -n $(find "$root/$a" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]] && ! in_list "$a" "''${has[@]}"; then
        missing+=("$a")
      fi
    done
    if (( ''${#missing[@]} )); then
      what="$(printf '%s/ and ' "''${missing[@]}")"
      what="''${what% and }"
      caution "$MACHINE_NAME has no $what for $name (Syncthing has not brought it): the build there would miss what is in it."
      if confirm "Copy $what there?" y; then
        tar -C "$root" -cf - "''${missing[@]}" | on_machine tar -C "$report/carry" -xf - \
          || die "Copying $what to $MACHINE_NAME failed."
        ok "Copied: $what (into $name there, once the branch is ready)"
      fi
    fi

    # The same build there: the kind and variant settled here, and the
    # options given (a key in secrets/ by its name there). The app and
    # flavor it keeps are its own: asked there once, if at all.
    args=("$KIND" build "$variant")
    if [[ -n $KEY ]]; then
      key="$(machine_key)" || exit 1
      args+=(--key "$key")
    fi
    if [[ -n $MODULE ]]; then args+=(--module "$MODULE"); fi
    if [[ -n $FLAVOR_OPT ]]; then args+=(--flavor "$FLAVOR_OPT"); fi
    if [[ -n $MEMORY_OPT ]]; then args+=(--memory "$MEMORY_OPT"); fi
    # Answers given beforehand, but the branch folder's: there it is main.
    while IFS= read -r a; do
      if [[ $a != PMC_ANSWER_BRANCH ]]; then env_args+=("$a=''${!a}"); fi
    done < <(compgen -e PMC_ANSWER_ || true)

    # The branch made ready there, then built: in a tmux session there when
    # this has a terminal, so it goes on without it; else over SSH alone.
    run=("$name" "$group" "$branch" "$url" "$commit" "$sub" "$report" "''${args[@]}")
    touch "$WORK/build-sent"
    if prompt_has_tty; then
      session="pmc-''${name//[.:]/-}-$(date +%Y-%m-%d-%H-%M-%S)"
      step "Building on $MACHINE_NAME, in its tmux session $session"
      info "''${C_DIM}Its questions are asked here. Ctrl+C stops it; closing this or detaching leaves it going.''${C_RESET}"
      machine_tty env "''${env_args[@]}" pmc remote-attach "$session" "''${run[@]}" || true
      machine_wait "$session" "$name" "$group" "$report"
      rc="$MACHINE_RC"
    else
      step "Building on $MACHINE_NAME  ''${C_DIM}(no terminal here: nothing can be asked)''${C_RESET}"
      machine_tty env "''${env_args[@]}" pmc remote-run - "''${run[@]}" || rc=$?
    fi

    # What it kept, wrote and saved; also when it stopped half way (a
    # version raised, then the build failed: as a build here leaves it).
    out="$(on_machine cat "$report/report" 2>/dev/null)" || out=""
    while IFS=$'\t' read -r a b c; do
      case "$a" in
        state) state_set "$b" "$c" ;;
        code) keep_code "$b" "$c" ;;
        saved) saved+=("$b") ;;
        built) built+=("$b") ;;
      esac
    done <<< "$out"
    for rel in "''${saved[@]}"; do
      if [[ $BRANCH_DIR/$rel -nt $WORK/build-sent ]]; then
        caution "$rel was changed here during the build: yours is kept ($MACHINE_NAME's is ~/$report/files/$rel there)."
      elif on_machine cat "$report/files/$rel" > "$WORK/version-file" 2>/dev/null; then
        cat "$WORK/version-file" > "$BRANCH_DIR/$rel"
        ok "$rel: the version the build on $MACHINE_NAME wrote"
      else
        caution "Could not bring $rel here: it is ~/$report/files/$rel on $MACHINE_NAME."
      fi
    done

    if (( rc != 0 )); then
      for f in "''${built[@]}"; do info "Saved there before it stopped: $f"; done
      if (( rc == 130 )); then exit 130; fi
      if (( MACHINE_KEPT )); then
        die "The build on $MACHINE_NAME stopped. Its tmux session there stays, showing why: $MACHINE_WATCH $session"
      fi
      die "The build on $MACHINE_NAME stopped (see above)."
    fi
    step "Done"
    info "Built on: $MACHINE_NAME, in $name/$group/main at $branch"
    for f in "''${built[@]}"; do info "File:     $MACHINE_NAME:$f"; done
    if (( ''${#built[@]} )); then
      info "''${C_DIM}In its builds/, which Syncthing brings here where it shares the project.''${C_RESET}"
    else
      info "Nothing was saved in its builds/: what it built stays in that folder."
    fi
  }

  # pm_name <git url>  -> the name pm clone gives its project (my-app: MyApp)
  pm_name() {
    local raw part out=""
    local -a parts=()
    raw="$(basename "$1")"
    raw="''${raw%.git}"
    IFS='-_' read -ra parts <<< "$raw"
    for part in "''${parts[@]}"; do out+="''${part^}"; done
    printf '%s\n' "$out"
  }

  # remote_folders <project> <group> <report>  -> (pmc on the machine a build
  # is sent to) REMOTE_HOME, the project folder here; REMOTE_MAIN, its
  # <group>/main; REMOTE_DIR, the report folder (under the home folder);
  # REMOTE_LOCK, what pmc remote-run holds while it builds that <group>/main
  REMOTE_HOME=""
  REMOTE_MAIN=""
  REMOTE_DIR=""
  REMOTE_LOCK=""
  remote_folders() {
    [[ -n $1 && $1 != . && $1 != .. && $1 != */* ]] || die "Not a project name: $1"
    [[ $2 == branches* && $2 != */* ]] || die "Not a branches group: $2"
    [[ -n $3 && $3 != /* && $3 != *..* ]] || die "Not a folder for the report: $3"
    REMOTE_HOME="$PMC_PROJECTS_ROOT/$1"
    REMOTE_MAIN="$REMOTE_HOME/$2/main"
    REMOTE_DIR="$HOME/$3"
    REMOTE_LOCK="$HOME/.cache/pmc/sent/$1/$2.lock"
  }

  # remote_busy  -> (pmc there) success while a build of that <group>/main
  # goes on here. A lock, not a file that says so: one that ends any way at
  # all, a restart too, lets go of it.
  remote_busy() { [[ -e $REMOTE_LOCK ]] && ! flock -n "$REMOTE_LOCK" true; }

  # pmc remote-check <project> <group> <report>  -> (run by pmc on another
  # machine, -m, first) busy, with the tmux session (- for none) and branch
  # of a build of that <group>/main still going here; else the report folder
  # emptied for the build to come, where the project is (home) and whether
  # it has secrets/ and scripts/ (has)
  cmd_remote_check() {
    local a
    (( $# == 3 )) || die "pmc remote-check <project> <group> <report>"
    remote_folders "$1" "$2" "$3"
    if remote_busy; then
      # What it says, or (in the moment before it says it) nothing to watch.
      a="$(cat "$REMOTE_LOCK" 2>/dev/null)" || a=""
      [[ -n $a ]] || a=$'-\t?'
      printf 'busy\t%s\n' "$a"
      return 0
    fi
    rm -rf "$REMOTE_DIR"
    mkdir -p "$REMOTE_DIR/files" "$REMOTE_DIR/carry"
    printf 'home\t%s\n' "$REMOTE_HOME"
    for a in secrets scripts; do
      if [[ -n $(find "$REMOTE_HOME/$a" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]]; then printf 'has\t%s\n' "$a"; fi
    done
  }

  # pmc remote-attach <session> [<remote-run argument>...]  -> (run by pmc
  # on another machine, -m) this terminal attached to tmux session
  # <session>; with arguments, the session is made first, running pmc
  # remote-run with them. Its end detaches the terminal, where the tmux
  # config would switch it to another session (detach-on-destroy off).
  cmd_remote_attach() {
    local session="''${1:-}" a
    local -a env_args=()
    [[ -n $session && $session != - ]] || die "pmc remote-attach <session> [<remote-run argument>...]"
    shift
    if (( $# )); then
      # With this login's environment, not the one the tmux server started
      # with (long ago, maybe from the desktop): the build sees what it would
      # over SSH, and the answers given (PMC_ANSWER_*). The terminal's own
      # variables stay tmux's.
      while IFS= read -r -d "" a; do
        case "''${a%%=*}" in
          TERM | TERM_PROGRAM* | TMUX* | SHLVL | PWD | OLDPWD | _) ;;
          *) env_args+=("$a") ;;
        esac
      done < <(env -0)
      tmux new-session -d -s "$session" -c "$HOME" env "''${env_args[@]}" "$0" remote-run "$session" "$@" \
        || die "Could not start tmux session $session here."
    fi
    tmux has-session -t "$session" 2>/dev/null || die "No tmux session $session here: it has ended."
    tmux set-option -t "$session" detach-on-destroy on >/dev/null
    exec tmux attach-session -t "$session"
  }

  # pmc remote-run <session> <project> <group> <branch> <url> <commit>
  # <folder> <report> [<pmc argument>...]  -> (run by pmc on another
  # machine, -m: in tmux session <session>, or - for none) remote-prepare;
  # the secrets/ and scripts/ that came along (<report>/carry) put into the
  # project where it has none; remote-build. <report>/status gets the exit
  # code. It holds REMOTE_LOCK while it runs, and says in it which session
  # and branch it builds. In its tmux session, a build that failed leaves
  # the session there, showing why (Enter detaches the terminal); one that
  # is done, or stopped with Ctrl+C, closes it.
  cmd_remote_run() {
    local session="''${1:-}" name="''${2:-}" group="''${3:-}" branch="''${4:-}" url="''${5:-}" commit="''${6:-}" sub="''${7:-}" report="''${8:-}" rc=0 a
    (( $# >= 8 )) || die "pmc remote-run <session|-> <project> <group> <branch> <url> <commit> <folder> <report> [<pmc argument>...]"
    remote_folders "$name" "$group" "$report"
    shift 8
    mkdir -p "$(dirname "$REMOTE_LOCK")" "$REMOTE_DIR/files"
    exec 9>> "$REMOTE_LOCK"
    flock -n 9 || die "A build of $name ($group/main) is already going here."
    printf '%s\t%s\n' "$session" "$branch" > "$REMOTE_LOCK"
    rm -f "$REMOTE_DIR/status"
    # Ctrl+C stops the step it is in, and this goes on to say how it ended.
    # The steps get no lock: a Gradle daemon they start would keep it.
    trap : INT
    "$0" remote-prepare "$name" "$group" "$branch" "$url" "$commit" "$report" 9>&- || rc=$?
    if (( rc == 0 )); then
      for a in secrets scripts; do
        if [[ -d $REMOTE_DIR/carry/$a && -z $(find "$REMOTE_HOME/$a" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]]; then
          if mkdir -p "$REMOTE_HOME/$a" && cp -a "$REMOTE_DIR/carry/$a/." "$REMOTE_HOME/$a/"; then
            ok "$a/: the one sent along, put into $REMOTE_HOME"
          else
            caution "Could not put the $a/ sent along into $REMOTE_HOME."
            rc=1
          fi
        fi
      done
    fi
    rm -rf "$REMOTE_DIR/carry"
    if (( rc == 0 )); then
      "$0" remote-build "$name" "$group" "$branch" "$sub" "$report" "$@" 9>&- || rc=$?
    fi
    printf '%s\n' "$rc" > "$REMOTE_DIR/status"
    exec 9>&-
    trap - INT
    if [[ $session != - && -n ''${TMUX_PANE:-} ]] && (( rc != 0 && rc != 130 )); then
      tmux set-option -p -t "$TMUX_PANE" remain-on-exit on >/dev/null 2>&1 || true
      caution "This tmux session stays, showing why it stopped (tmux kill-session -t $session closes it)."
      prompt_line "Enter to go back" >/dev/null || true
      tmux detach-client -s "$session" 2>/dev/null || true
    fi
    return "$rc"
  }

  # pmc remote-state <project> <group> <report> <session>  -> (run by pmc on
  # another machine, -m, while the one that sent the build waits for it)
  # done and the exit code; running (the session there before remote-run
  # holds the lock, too); or stopped, when it ended without saying how
  cmd_remote_state() {
    (( $# == 4 )) || die "pmc remote-state <project> <group> <report> <session>"
    remote_folders "$1" "$2" "$3"
    if [[ -s $REMOTE_DIR/status ]]; then
      printf 'done\t%s\n' "$(cat "$REMOTE_DIR/status")"
    elif remote_busy || tmux has-session -t "$4" 2>/dev/null; then
      echo running
    else
      echo stopped
    fi
  }

  # pmc remote-prepare <project> <group> <branch> <url> <commit> <report>
  # -> (run by pmc remote-run) the project's <group>/main here, made first
  # when there is none, switched to <branch> and brought up to origin's
  cmd_remote_prepare() {
    local branch="''${3:-}" url="''${4:-}" commit="''${5:-}" current head a
    local -a changed=()
    (( $# == 6 )) || die "pmc remote-prepare <project> <group> <branch> <url> <commit> <report>"
    remote_folders "$1" "$2" "$6"
    [[ -n $branch && -n $url ]] || die "Which branch, from where?"

    # The project, made by pm clone when it names it the same as there; a
    # project folder Syncthing made (secrets/, builds/, no branches), or one
    # pm would name otherwise, gets its main cloned into it.
    if [[ ! -e $REMOTE_MAIN/.git && ! -e $REMOTE_HOME ]]; then
      if [[ $(pm_name "$url") == "$1" ]]; then
        step "No $1 here: pm clone $url"
        pm clone "$url" || caution "pm clone stopped (exit code $?)."
      else
        info "No $1 here, and pm clone would name it $(pm_name "$url")."
      fi
    fi
    if [[ ! -e $REMOTE_MAIN/.git ]]; then
      [[ ! -e $REMOTE_MAIN ]] || die "$REMOTE_MAIN is there, but it is not a git checkout."
      step "git clone $url"
      info "Into: $REMOTE_MAIN"
      mkdir -p "$(dirname "$REMOTE_MAIN")"
      git clone "$url" "$REMOTE_MAIN" || die "git clone failed (see above)."
    fi

    cd "$REMOTE_MAIN"
    step "$branch in $REMOTE_MAIN"
    mapfile -t changed < <(git status --porcelain --untracked-files=no)
    if (( ''${#changed[@]} )); then
      caution "This folder has changes that are not committed:"
      for a in "''${changed[@]}"; do info "$a"; done
      if confirm "Put them aside (git stash) and go on?" n; then
        git stash push -q -m "pmc build -m: put aside before building $branch" || die "git stash failed (see above)."
        ok "Put aside: git stash list shows them, git stash pop brings them back"
      else
        die "Left as it is."
      fi
    fi
    a="$(git remote get-url origin 2>/dev/null || true)"
    if [[ $a != "$url" ]]; then
      caution "Its origin is ''${a:-not set}, the sending branch folder's $url: the same repository?"
    fi
    git fetch -q origin || die "git fetch failed (see above)."
    current="$(git symbolic-ref --short -q HEAD || true)"
    if [[ $current != "$branch" ]]; then
      git switch -q "$branch" || die "Could not switch to $branch (see git's message above)."
      ok "Switched from ''${current:-a detached HEAD} to $branch"
    fi
    git merge -q --ff-only "origin/$branch" \
      || die "$branch here and origin's have parted (each has commits the other has not): sort it out in $REMOTE_MAIN."
    if [[ -f .gitmodules ]]; then
      git submodule update -q --init --recursive || caution "The submodules did not update (see above)."
    fi
    head="$(git rev-parse HEAD)"
    ok "At $(git log -1 --format='%h %s')"
    if [[ -n $commit && $head != "$commit" ]]; then
      caution "Not the commit of the branch folder that sent it (''${commit:0:10}): origin's $branch is built."
    fi
  }

  # pmc remote-build <project> <group> <branch> <folder> <report> [<pmc
  # argument>...]  -> (run by pmc remote-run, after remote-prepare) pmc run
  # in <folder> of the project's <group>/main, named <branch>.
  # <report>/report gets what it kept, the version files it wrote
  # (saved in <report>/files, then put back to what git has here, so the next
  # build updates cleanly) and what it saved in builds/.
  cmd_remote_build() {
    local branch="''${3:-}" sub="''${4:-}" report marker a rel rc=0
    local -a written=()
    (( $# >= 5 )) || die "pmc remote-build <project> <group> <branch> <folder> <report> [<pmc argument>...]"
    remote_folders "$1" "$2" "$5"
    shift 5
    [[ -d $REMOTE_MAIN/.git ]] || die "No $REMOTE_MAIN to build: pmc remote-prepare makes it."
    report="$REMOTE_DIR/report"
    mkdir -p "$REMOTE_DIR/files"
    : > "$report"
    cd "$REMOTE_MAIN"
    marker="$(mktemp)"
    if [[ -n $sub && -d $sub ]]; then cd "$sub"; fi
    PMC_BRANCH_NAME="$branch" PMC_REMOTE_REPORT="$report" "$0" "$@" || rc=$?

    mapfile -t written < <(sed -n 's/^release\t//p' "$report" | awk '!seen[$0]++')
    for a in "''${written[@]}"; do
      if [[ $a != "$REMOTE_MAIN"/* || ! -f $a ]]; then continue; fi
      rel="''${a#"$REMOTE_MAIN"/}"
      mkdir -p "$REMOTE_DIR/files/$(dirname "$rel")"
      cp -f "$a" "$REMOTE_DIR/files/$rel"
      printf 'saved\t%s\n' "$rel" >> "$report"
      git -C "$REMOTE_MAIN" checkout -q -- "$rel" 2>/dev/null || caution "$rel is not one of git's files here: what the build wrote stays."
    done
    if [[ -d $REMOTE_HOME/builds ]]; then
      find "$REMOTE_HOME/builds" -maxdepth 1 -type f -newer "$marker" ! -name '.*' -printf 'built\t%p\n' >> "$report" || true
    fi
    rm -f "$marker"
    return "$rc"
  }

  # ---------------------------------------------------------------- dispatch

  # What one run is given: the options, the kind named, and the arguments
  # for the program a run starts. A project script's are what pmc handed it
  # (pmc_script reads them).
  OUTPUT=""
  KEY=""
  MODULE=""
  FLAVOR_OPT=""
  MEMORY_OPT=""

  # Loaded by a project script (PMC_AS_LIB=1 source "$(command -v pmc)"):
  # everything above is there to use, and nothing runs.
  if [[ ''${PMC_AS_LIB:-} == 1 ]]; then return 0; fi

  # pmc limited <command>: everything after it is the command's own, -h too.
  if [[ ''${1:-} == limited ]]; then
    shift
    cmd_limited "$@"
  fi

  # -h anywhere asks for the screen of the deepest command before it:
  # `pmc build release -h`, `pmc publish fdroid status -h`. A kind named
  # first is not part of it (`pmc cmake build -h` is `pmc build -h`).
  if help_wanted "$@"; then
    if [[ -n $(kind_name "''${1:-}") || ''${2:-} == build-publish ]]; then shift; fi
    help_output "$@"
    exit 0
  fi

  case "''${1:-}" in
    "")
      help_output
      exit 0
      ;;
    help)
      shift
      help_output "$@"
      exit 0
      ;;
    version)
      printf 'pmc %s\n' "$PMC_VERSION"
      exit 0
      ;;
    # A build pmc on another machine sends here (pmc build -m); not in the
    # help.
    remote-check)   shift; cmd_remote_check "$@"; exit 0 ;;
    remote-attach)  shift; cmd_remote_attach "$@"; exit 0 ;;
    remote-run)     shift; cmd_remote_run "$@"; exit 0 ;;
    remote-state)   shift; cmd_remote_state "$@"; exit 0 ;;
    remote-prepare) shift; cmd_remote_prepare "$@"; exit 0 ;;
    remote-build)   shift; cmd_remote_build "$@"; exit 0 ;;
  esac

  # Everything after `publish fdroid` (or `fdroid`, its older name) belongs
  # to the F-Droid wizard, which has options of its own; none of them are
  # read here.
  if [[ $(kind_name "$1") == apk ]]; then words=("''${@:2}"); else words=("$@"); fi
  case "''${words[0]:-}" in
    fdroid) cmd_fdroid "''${words[@]:1}" ;;
    publish) if [[ ''${words[1]:-} == fdroid ]]; then cmd_fdroid "''${words[@]:2}"; fi ;;
  esac

  ARGS=()
  while (( $# > 0 )); do
    case "$1" in
      -o | --output) [[ -n ''${2:-} ]] || die "--output needs a folder"; OUTPUT="$(full_path "$2")"; shift 2 ;;
      -k | --key)    [[ -n ''${2:-} ]] || die "--key needs a value"; KEY="$2"; shift 2 ;;
      # The machine to build on, named or not: `pmc build -m release` asks.
      -m | --machine)
        [[ ''${2:-} != :* ]] || die "-m picks the machine to build on; the app is picked with --module $2"
        MACHINE="?"
        if [[ -n ''${2:-} ]] && is_machine "$2"; then MACHINE="$2"; shift; fi
        shift ;;
      --module)      [[ -n ''${2:-} ]] || die "--module needs an app (:app)"; MODULE="$2"; shift 2 ;;
      --flavor)      [[ -n ''${2:-} ]] || die "--flavor needs a flavor (or all)"; FLAVOR_OPT="$2"; shift 2 ;;
      --memory)      [[ -n ''${2:-} ]] || die "--memory needs a size (like 12G or 75%) or none"; MEMORY_OPT="$2"; shift 2 ;;
      --output=*)    OUTPUT="$(full_path "''${1#*=}")"; shift ;;
      --key=*)       KEY="''${1#*=}"; shift ;;
      --machine=*)   MACHINE="''${1#*=}"; MACHINE="''${MACHINE:-?}"; shift ;;
      --module=*)    MODULE="''${1#*=}"; shift ;;
      --flavor=*)    FLAVOR_OPT="''${1#*=}"; shift ;;
      --memory=*)    MEMORY_OPT="''${1#*=}"; shift ;;
      # What follows goes to the program a run starts: pmc cargo run -- --help
      --)            shift; PASS_ARGS=("$@"); break ;;
      *)             ARGS+=("$1"); shift ;;
    esac
  done
  set -- "''${ARGS[@]+"''${ARGS[@]}"}"

  # Only options were given (`pmc -o out`): nothing to do but say what can be.
  if [ "$#" -eq 0 ]; then
    help_output
    exit 0
  fi

  # pmc [<kind>] <action> [<variant>]: a kind named first is one pmc knows
  # (apk, cmake, rust, …) or one of the project's scripts' (xpi, web, …);
  # named alone, what to do with it is asked.
  mapfile -t OWN_KINDS < <(script_kinds)
  if [[ -n $(kind_name "$1") ]] || in_list "$1" "''${OWN_KINDS[@]}"; then
    KIND="$(kind_name "$1")"
    KIND="''${KIND:-$1}"
    shift
    if [ "$#" -eq 0 ]; then
      action="$(choose "What to do with this $(kind_label "$KIND") project?" \
                  "build    build it" "run      build it and start it" "publish  publish a release")"
      set -- "''${action%% *}"
    fi
  fi

  command="$1"
  shift
  # debug, release and test are what pmc build makes: `pmc release` is
  # `pmc build release`.
  case "$command" in
    debug | release | test)
      set -- "$command" "$@"
      command=build
      ;;
  esac

  # The commands that need no scratch space, reached here when options came
  # before them (`pmc -k key fdroid`); those options are pmc's and do not
  # apply to them.
  case "$command" in
    run | build | build-publish | sign | publish | forget | scripts) : ;;
    fdroid) cmd_fdroid "$@" ;;
    limited) die "pmc limited takes its options after it: pmc limited --memory 12G <command>" ;;
    version) printf 'pmc %s\n' "$PMC_VERSION"; exit 0 ;;
    help) help_output "$@"; exit 0 ;;
    *)
      fail "unknown command: $command"
      echo >&2
      help_output >&2
      exit 1
      ;;
  esac
  if [[ $command == sign && -n $KIND && $KIND != apk ]]; then
    die "pmc sign signs Android apps (APKs and AABs); this is $(kind_label "$KIND")."
  fi
  if [[ -n $MACHINE ]]; then
    [[ $command == build ]] || die "-m builds on another machine, and only builds: pmc build [debug|release|test] -m"
    if [[ $MACHINE == "''${HOSTNAME:-}" ]]; then
      info "$MACHINE is this machine: built here."
      MACHINE=""
    fi
  fi

  # Scratch space for one run: downloaded releases, aligned APKs, notes. The
  # marker's time is what tells this build's outputs from older ones.
  WORK="$(mktemp -d)"
  MARKER="$WORK/build-start"
  touch "$MARKER"
  trap 'rm -rf "$WORK"; memory_release' EXIT

  # Build and run check the selected kind in project_kind. For scripts,
  # run_script checks the full name after interactive or prefix selection.
  if [[ $command == publish || -n $MACHINE ]]; then
    memory_scope
  elif [[ $command != forget && $command != scripts ]]; then
    memory_scope "$command"
  fi

  case "$command" in
    run) cmd_run "$@" ;;
    build) if [[ -n $MACHINE ]]; then remote_build "''${1:-}"; else cmd_build "''${1:-}"; fi ;;
    build-publish) cmd_build_publish "$@" ;;
    sign) cmd_sign "$@" ;;
    publish) cmd_publish "$@" ;;
    forget) cmd_forget ;;
    scripts) cmd_scripts "$@" ;;
  esac
''
