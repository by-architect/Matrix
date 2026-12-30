# Included in pmc-script.nix. One build feeds only the requested destinations.
RELEASE_SPEC=""
RELEASE_COMMIT=""
RELEASE_APP=""
RELEASE_CODE=""
TEST_CERT_SHA256=""
LEGACY_PUBLISHERS=0
PLAY_KEY=""
PLAY_VAULT=""
PLAY_TRACK="${PMC_PLAY_TRACK:-production}"
PLAY_BUNDLE=""
REMOTE_VERSION=""
REMOTE_CODE=""
FDROID_PROJECT=36528 # gitlab.com/fdroid/fdroiddata
FDROID_APK=""
FDROID_CODE=""
FDROID_GITHUB=""
FDROID_SPLIT=0
FDROID_REFERENCES=()
GITHUB_SPLIT_FLOOR=0
GITHUB_SPLITS=()

selected() { in_list "$1" "${SELECTED[@]}"; }

branch_version() {
  local branch
  # The checkout folder can still be named main after switching branches.
  branch="$(git branch --show-current 2>/dev/null || true)"
  branch="${branch:-${PMC_BRANCH_NAME:-$BRANCH_NAME}}"
  if [[ $branch =~ ^(release[/-])?v?([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
    printf '%s\n' "${BASH_REMATCH[2]}"
  elif [[ $branch =~ ^(release[/-])?v?([0-9]+\.[0-9]+)$ ]]; then
    printf '%s.0\n' "${BASH_REMATCH[2]}"
  fi
}

choose_targets() {
  local arg target
  local -a requested=() parts=()
  if (( ! $# )); then
    if (( STATUS_ONLY )); then set -- all
    elif (( ASK )); then
      target="$(choose "Publish where?" github fdroid myrepo playstore all)" || exit 1
      set -- "$target"
    else missing "destination (github, fdroid, myrepo, playstore or all)"; fi
  fi
  for arg in "$@"; do
    [[ $arg != ,* && $arg != *, && $arg != *,,* ]] || die "Empty publication destination."
    IFS=, read -r -a parts <<< "$arg"
    for target in "${parts[@]}"; do
      case "$target" in
        all) requested+=(github myrepo playstore fdroid) ;;
        github|fdroid|myrepo|playstore) requested+=("$target") ;;
        repo) requested+=(myrepo) ;;
        *) die "Unknown destination '$target'. Use github, fdroid, myrepo, playstore or all." ;;
      esac
    done
  done
  for target in github myrepo playstore fdroid; do
    in_list "$target" "${requested[@]}" || continue
    if (( REPUBLISH )) && [[ $target == playstore ]]; then
      info "Skipping Google Play. A Play update needs a new release."
      continue
    fi
    SELECTED+=("$target")
  done
}

read_release() {
  local version="$1" dest
  RELEASE_SPEC="$(default_output_dir)/release-$version.json"
  [[ -s $RELEASE_SPEC ]] || die "Missing $RELEASE_SPEC. Prepare the release notes for $version before building."
  # Snapshot the file once so a concurrent edit cannot change a store's notes.
  cp "$RELEASE_SPEC" "$WORK/release.json"
  # shellcheck disable=SC2016
  jq -e -s --arg v "$version" '
    def notes: type == "object" and length > 0 and
      all(to_entries[]; (.key | test("\\A[a-z]{2,3}(-[a-zA-Z0-9]{2,8})*\\z")) and
        (.value | type == "string" and test("\\S") and length <= 500 and (contains("\u0000") | not)));
    length == 1 and (.[0] | type == "object" and .version == $v and
      ((keys - ["version", "versionCode", "applicationId", "fdroid", "playstore"]) | length == 0) and
      (.applicationId == null or (.applicationId | test("\\A[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z][A-Za-z0-9_]*)+\\z"))) and
      (.versionCode == null or (.versionCode | type == "number" and floor == . and . > 0 and . <= 2100000000)) and
      (.fdroid == null or (.fdroid | notes)) and (.playstore == null or (.playstore | notes)))' \
    "$WORK/release.json" >/dev/null || die "Invalid $RELEASE_SPEC. Use version $version and 1–500 characters per language (pmc publish -h)."
  for dest in fdroid playstore; do
    if selected "$dest" || { [[ $dest == fdroid ]] && selected myrepo; }; then
      jq -e --arg dest "$dest" '.[$dest] != null' "$WORK/release.json" >/dev/null ||
        die "Missing $dest notes in $RELEASE_SPEC."
    fi
  done
  if selected fdroid || selected myrepo; then
    mkdir "$WORK/notes"
    local locale
    while IFS= read -r locale; do
      jq -rj --arg lang "$locale" '.fdroid[$lang]' "$WORK/release.json" > "$WORK/notes/$locale.txt"
    done < <(jq -r '.fdroid | keys[]' "$WORK/release.json")
  fi
  RELEASE_APP="$(jq -r '.applicationId // empty' "$WORK/release.json")"
  RELEASE_CODE="$(jq -r '.versionCode // empty' "$WORK/release.json")"
}

# Use the current project, never the newest file of an unrelated checkout.
valid_app_id() { [[ $1 =~ ^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z][a-zA-Z0-9_]*)+$ ]]; }

known_application() {
  local f id="${PMC_ANSWER_APP_ID:-$RELEASE_APP}" module="${MODULE:-$(state_get module)}"
  if [[ -n $RELEASE_APP && $id != "$RELEASE_APP" ]]; then
    die "PMC_ANSWER_APP_ID and applicationId in the release file disagree."
  fi
  if [[ -n $id ]] && ! valid_app_id "$id"; then
    die "Invalid application ID. Check PMC_ANSWER_APP_ID."
  fi
  if [[ -z $id ]]; then
    for f in "$(find_script build apk release)" "$(find_script build apk test)"; do
      [[ -f $f ]] || continue
      id="$(sed -nE 's/^# PMC_APP_ID=([A-Za-z0-9_.]+)$/\1/p' "$f" | sed -n 1p)"
      [[ -z $id ]] || break
    done
  fi
  if [[ -z $id ]]; then
    module="${module#:}"
    for f in "${APP_MODULE_DIR:-${module//://}}"/build.gradle{,.kts} app/build.gradle{,.kts} android/app/build.gradle{,.kts} apps/flutter/android/app/build.gradle{,.kts} build.gradle{,.kts}; do
      [[ -n $module || $f != /* ]] || continue
      [[ -f $f ]] || continue
      id="$(sed -nE "s/^[[:space:]]*applicationId[[:space:]]*=?[[:space:]]*[\"']([a-zA-Z0-9_.]+)[\"'].*/\\1/p" "$f" | sed -n 1p)"
      [[ -z $id ]] || break
    done
  fi
  if [[ -z $id ]]; then id="$(state_get appId)"; fi
  if [[ -z $id ]]; then
    f="$(newest_release_apk "$(default_output_dir)")"
    if [[ -n $f ]]; then
      read_apk_info "$f"
      id="${APP_ID%%.test.v*}"
      id="${id%.test}"
    fi
  fi
  if valid_app_id "$id"; then printf '%s\n' "$id"; fi
}

# A shared repository's publisher may document both public addresses in
# its project's README. Only use links on the publisher's declared host.
documented_repo_url() {
  local kind="$1" script root host readme url part=release
  if [[ $kind == test ]]; then part="test"; fi
  local APP_ID="$APP_ID"
  if [[ $part == test && $APP_ID != *.test && $APP_ID != *.test.v* ]]; then APP_ID+=".test"; fi
  script="$(repo_script "$part")"
  [[ -n $script ]] || return 0
  host="$(sed -nE 's/^PUBLIC_URL=(https:\/\/[A-Za-z0-9.-]+)$/\1/p' "$script" | sed -n 1p)"
  [[ -n $host ]] || return 0
  root="$(dirname "$(dirname "$script")")"
  for readme in "$root/branches/main/README.md" "$PWD/README.md"; do
    [[ -r $readme ]] || continue
    while IFS= read -r url; do
      if [[ $kind == test && $url == "$host"/test-*/repo || $kind == myrepo && $url == "$host/fdroid/repo" ]]; then
        printf '%s\n' "$url"
        return 0
      fi
    done < <(grep -oE 'https://[A-Za-z0-9.-]+/[A-Za-z0-9_-]+/repo\?fingerprint=' "$readme" | cut -d'?' -f1 || true)
  done
  return 0
}

# An index can name its public mirror. Prefer that copy when available.
repo_index() {
  local kind="$1" root="$PMC_FDROID_REPO" url="${PMC_FDROID_REPO_URL:-}" file
  if [[ $kind == test ]]; then root="$PMC_FDROID_TEST_REPO"; url="${PMC_FDROID_TEST_REPO_URL:-}"; fi
  file="$root/repo/index-v1.json"
  if [[ -z $url && -s $file ]]; then url="$(jq -r '.repo.address // empty' "$file" 2>/dev/null || true)"; fi
  if [[ -z $url && -s $root/config.yml ]]; then
    url="$(sed -nE "s/^repo_url:[[:space:]]*['\"]?(https:\/\/[^'\" ]+).*/\\1/p" "$root/config.yml" | sed -n 1p)"
  fi
  if [[ -z $url ]]; then url="$(documented_repo_url "$kind")"; fi
  url="${url%%\?*}"
  url="${url%/index-v1.json}"
  if [[ $url == https://* ]] && curl -fsS --max-time 20 "${url%/}/index-v1.json" -o "$WORK/$kind.remote" 2>/dev/null &&
      jq -e '.packages | type == "object"' "$WORK/$kind.remote" >/dev/null 2>&1; then
    cp "$WORK/$kind.remote" "$WORK/$kind.json"
    return 0
  fi
  if [[ -s $file ]] && jq -e '.packages | type == "object"' "$file" >/dev/null 2>&1; then
    caution "$kind: using the local index. The public index was unavailable."
    cp "$file" "$WORK/$kind.json"
    return 0
  fi
  return 1
}

repo_status() {
  local kind="$1" result line
  if ! repo_index "$kind"; then info "Index unavailable or not configured."; return; fi
  # shellcheck disable=SC2016
  result="$(jq -r --arg id "$APP_ID" --arg kind "$kind" --arg v "$REQUESTED_VERSION" '
    .packages | to_entries[] |
    select(if $kind == "test" then (.key == $id+".test" or (.key | startswith($id+".test.v"))) else .key == $id end)
    | .key as $app | .value | map(select($v == "" or .versionName == $v or
        ($kind == "test" and (.versionName | startswith($v+"-test.")))))
    | max_by(.versionCode | tonumber) | select(.)
    | "\($app)  \(.versionName) (\(.versionCode))\n  signing certificate: \(.signer // "unavailable")"' "$WORK/$kind.json")"
  while IFS= read -r line; do info "$line"; done <<< "${result:-No published build for $APP_ID.}"
}

# The project ID works even when the shell's GitLab client rejects encoded slashes.
gitlab_api() { glab api --hostname gitlab.com "$@"; }

fdroid_requests() {
  local username slug personal others iid verified=""
  username="$(gitlab_api user | jq -er '.username')" || return 1
  slug="${APP_ID##*.}"
  personal="$(gitlab_api "projects/$FDROID_PROJECT/merge_requests?scope=all&state=all&author_username=$username&per_page=100&order_by=updated_at")" ||
    return 1
  # F-Droid's update bot also opens requests using the package ID as its
  # branch. Include those in status, never in our list of editable requests.
  others="$(gitlab_api "projects/$FDROID_PROJECT/merge_requests?scope=all&state=all&source_branch=$APP_ID&per_page=100&order_by=updated_at")" ||
    others="[]"
  # The checkupdates bot sometimes puts only the numeric Android code
  # in its title. Match the requested version against the proposed recipe.
  if [[ -n $REQUESTED_VERSION ]]; then
    while IFS= read -r iid; do
      if gitlab_api "projects/$FDROID_PROJECT/merge_requests/$iid/diffs?per_page=100" 2>/dev/null |
        jq -e --arg file "metadata/$APP_ID.yml" --arg v "$REQUESTED_VERSION" '
          any(.[]; .new_path == $file and (.diff | split("\n") |
            any(startswith("+CurrentVersion:") and
              (split(":")[1] | gsub("[[:space:]\"\u0027]"; "") == $v))))' >/dev/null; then
        verified="$iid"
        break
      fi
    done < <(jq -r --arg app "$APP_ID" '.[] | select(.state == "opened" and .source_branch == $app) | .iid' <<< "$others")
  fi
  # shellcheck disable=SC2016
  printf '%s\n' "$personal" "$others" |
    jq -cs --arg app "$APP_ID" --arg slug "$slug" --arg version "$REQUESTED_VERSION" --arg verified "$verified" '
      ($version | split(".") | join("\\.")) as $v |
      [add[] | select(.source_branch == $app or (.source_branch | startswith($app+"-")) or
        (.source_branch | startswith($slug+"-"))) |
        select($version == "" or (.iid | tostring) == $verified or (.source_branch | endswith("-"+$version)) or
          ((.title // "") | test("(^|[^0-9.])"+$v+"([^0-9.]|$)")))] |
        sort_by(.state == "opened", .updated_at, .iid) | .[-1] // empty'
}

fdroid_status() {
  local request="${1:-}" iid mr latest pipe pid head
  latest="$(curl -fsS --max-time 20 "https://f-droid.org/api/v1/packages/$APP_ID" 2>/dev/null |
    jq -r --arg v "$REQUESTED_VERSION" '.packages | map(select($v == "" or .versionName == $v)) |
      max_by(.versionCode | tonumber) | select(.) | "\(.versionName) (\(.versionCode))"' 2>/dev/null || true)"
  info "F-Droid: ${latest:-no published build found or endpoint unavailable}"
  if [[ -z $request ]] && ! request="$(fdroid_requests 2>/dev/null)"; then
    caution "Cannot check GitLab. Check glab access to gitlab.com."
    return
  fi
  if [[ -z $request ]]; then info "No matching merge request found."; return; fi
  iid="$(jq -er '.iid' <<< "$request")"
  if ! mr="$(gitlab_api "projects/$FDROID_PROJECT/merge_requests/$iid")"; then caution "Cannot read merge request !$iid."; return; fi
  # After a submission the list can still put the update bot first, or
  # GitLab may still report the previous commit on the corrected request.
  if (( $# )) && [[ $(jq -r .sha <<< "$mr") != "$(jq -r .sha <<< "$request")" ]]; then
    info "GitLab has not shown the new commit on !$iid yet. Check pmc publish fdroid --status."
    return
  fi
  # A new push can be visible on the request before GitLab updates
  # head_pipeline. Avoid attributing a previous build's result to this one.
  if ! jq -e '.head_pipeline and (.head_pipeline.sha == null or .head_pipeline.sha == .sha)' <<< "$mr" >/dev/null; then
    head="$(gitlab_api "projects/$FDROID_PROJECT/merge_requests/$iid/pipelines?per_page=20" 2>/dev/null |
      jq -c --arg sha "$(jq -r .sha <<< "$mr")" '[.[] | select(.sha == $sha)] | .[0]' || true)"
    mr="$(jq -c --argjson head "${head:-null}" '.head_pipeline = $head' <<< "$mr")"
  fi
  jq -r '"    !\(.iid) \(.state) \(if .draft then "(draft) " else "" end)\(.title)  \(.web_url)",
    (if .state == "opened" and .detailed_merge_status then "    Merge: \(.detailed_merge_status)" else empty end),
    "    Pipeline: \(.head_pipeline.status // "not started") \(.head_pipeline.web_url // "")"' <<< "$mr" >&2
  if [[ $(jq -r '.head_pipeline.status' <<< "$mr") == failed ]]; then
    pipe="$(jq -r '.head_pipeline.id' <<< "$mr")"
    pid="$(jq -r '.head_pipeline.project_id // .source_project_id' <<< "$mr")"
    gitlab_api "projects/$pid/pipelines/$pipe/jobs?per_page=100" |
      jq -r '.[] | select(.status == "failed") | "    Failed: \(.name) \(.web_url)"' >&2 || caution "Cannot read failed jobs."
  fi
}

github_status() {
  local tag=() result record id
  if [[ -n $REQUESTED_VERSION ]]; then tag=("v$REQUESTED_VERSION"); fi
  step "GitHub"
  find_github_repo
  if [[ -z $GH_REPO ]]; then info "No GitHub origin."; return; fi
  if ! result="$(gh release view "${tag[@]}" -R "$GH_REPO" --json tagName,isDraft,isPrerelease,url,assets 2>/dev/null)" ||
      ! record="$(jq -ec 'select(.tagName and .assets) | .tag_name = .tagName' <<< "$result" 2>/dev/null)"; then
    caution "Release unavailable. Check the tag and GitHub access."
    return
  fi
  jq -r '"    \(.tagName)  \(if .isDraft then "draft" elif .isPrerelease then "prerelease" else "published" end)  \(.url)",
    "    Files: \([.assets[].name] | join(", "))"' <<< "$record" >&2
  if ! jq -e 'any(.assets[]; .name | endswith(".apk"))' <<< "$record" >/dev/null; then return; fi
  if ! (build_tool aapt2 && build_tool apksigner) >/dev/null 2>&1; then
    caution "Install aapt2 and apksigner to see the GitHub APK version and certificate."
    return
  fi
  # A failed download must leave the other stores' status available. A
  # verified APK can identify the app even when its ID is generated at build time.
  if id="$(limited github_apk_info "$record")"; then
    if [[ -z $APP_ID ]]; then APP_ID="$id"; fi
  else
    caution "GitHub APK details unavailable."
  fi
}

# Pick one source for the entire release. A host's vault copy lives in RAM
# and disappears on reboot. Refresh it without prompting on a configured host.
play_credentials() {
  local vault="${MATRIX_VAULT_FILE:-/run/matrix-vault/vault.json}" entry
  PLAY_KEY="$(state_key)/secrets/playstore.json"
  PLAY_VAULT=""
  if [[ ! -e $vault && -r ${MATRIX_VAULT_ACCESS:-/var/lib/matrix-vault/access.json} ]] &&
      command -v nx-vault >/dev/null; then
    env -u NX_VAULT_PASSWORD nx-vault pull </dev/null >/dev/null 2>&1 ||
      caution "Could not refresh the Matrix vault. Check matrix vault status."
  fi
  if [[ -e $vault ]]; then
    # Never pass the key through a shell variable, the environment or argv.
    entry="$(jq -ers '
      if length != 1 or (.[0].items | type != "object") then error("invalid vault") else .[0].items end |
      if has("key-playstore") | not then "missing"
      elif .["key-playstore"]._duplicates then "duplicate"
      else "vault" end
    ' "$vault" 2>/dev/null)" || {
      caution "Cannot read the Matrix vault. Run matrix vault pull on the host."
      return 1
    }
    if [[ $entry == duplicate ]]; then
      caution "Multiple key-playstore items. Keep one shared Google Play service account and run matrix vault pull."
      return 1
    elif [[ $entry == vault ]]; then
      PLAY_VAULT="$vault"
      PLAY_KEY="-"
      return 0
    fi
  fi
  if [[ -s $PLAY_KEY ]]; then return 0; fi
  caution "Missing Google Play service account. Run matrix vault pull on the host, or import the Google JSON with matrix vault key add playstore < \"$PLAY_KEY\""
  return 1
}

play_request() {
  local action="$1"
  shift
  local -a cmd=("$PMC_PLAY" "$action" "$PLAY_KEY" "$APP_ID" "$PLAY_TRACK" "$@")
  if [[ -z $PLAY_VAULT ]]; then
    "${cmd[@]}"
  else
    # Only the selected field reaches the Play client, including on upload.
    jq -erj '.items["key-playstore"] | select(._duplicates == null) | .key | strings | select(length > 0)' \
      "$PLAY_VAULT" 2>/dev/null | "${cmd[@]}"
  fi
}

publish_status() {
  local version spec
  enter_branch top
  # Status is useful before the notes are ready. Use a matching file as
  # an optional hint for apps whose package is generated at build time.
  version="${REQUESTED_VERSION:-$(branch_version)}"
  if [[ -n $version && -z ${PMC_ANSWER_APP_ID:-} ]]; then
    spec="$(default_output_dir)/release-$version.json"
    if [[ -s $spec ]]; then
      RELEASE_APP="$(jq -r --arg v "$version" 'select(.version == $v) | .applicationId | strings' "$spec" 2>/dev/null || true)"
      if ! valid_app_id "$RELEASE_APP"; then RELEASE_APP=""; fi
    fi
  fi
  APP_ID="$(known_application)"
  if selected github; then github_status; fi
  if [[ -z $APP_ID ]] && { selected myrepo || selected fdroid || selected playstore; }; then
    if (( ASK )); then APP_ID="$(ask "Application ID")"; fi
    [[ -n $APP_ID ]] || missing "Android application ID for store status (PMC_ANSWER_APP_ID)"
  fi
  if [[ -n $APP_ID ]] && ! valid_app_id "$APP_ID"; then
    die "Invalid application ID."
  fi
  if selected myrepo; then step "My repository"; repo_status myrepo; fi
  if (( ${#SELECTED[@]} == 4 )); then step "Test repository"; repo_status test; fi
  if selected fdroid; then step "F-Droid"; fdroid_status; fi
  if selected playstore; then
    step "Google Play"
    if play_credentials; then
      play_request status "$REQUESTED_VERSION" || caution "Play status unavailable."
    fi
  fi
}

# Keep the greatest code across stores. A correction must also outrank other
# versions in the same channel or Android would decline the update.
remote_build_info() {
  local source="$1" version="$2" code="$3" sha
  sha="$(normalize_sha "${4:-}")"
  if [[ -n $sha ]]; then
    [[ $sha =~ ^[0-9a-f]{64}$ ]] || die "Invalid signing certificate for $source."
    if [[ -n $PUB_SHA && $PUB_SHA != "$sha" ]]; then
      die "The signing certificates for $source and $PUB_TAG differ. Check the application and key."
    fi
    PUB_STATE=found PUB_SHA="$sha" PUB_TAG="$source"
  fi
  [[ -n $code ]] || return 0
  if [[ ! $code =~ ^[1-9][0-9]{0,9}$ ]] || (( code > 2100000000 )); then
    die "Invalid Android version code reported by $source."
  fi
  info "$source: ${version:-unknown version} ($code)"
  if (( code > ${REMOTE_CODE:-0} )); then REMOTE_CODE="$code"; REMOTE_VERSION="$version"; fi
}

github_apk_file() {
  local record="$1" release="$2" asset="$3" file digest local_apk dir
  [[ -n $release && $release != -* ]] || die "Invalid GitHub release tag."
  [[ -n $asset && $asset != */* && $asset != *[\*\?\[]* && $asset != *$'\n'* ]] ||
    die "No identifiable APK on $release. Check the GitHub release."
  mkdir -p "$WORK/published"
  file="$WORK/published/$asset"
  digest="$(jq -r --arg asset "$asset" '.assets[] | select(.name == $asset) | .digest // empty' <<< "$record")"
  dir="$(default_output_dir)"
  for local_apk in "$dir/$asset" "$dir/fdroid/$asset"; do
    if [[ $digest =~ ^sha256:[a-f0-9]{64}$ && -f $local_apk && ! -L $local_apk &&
          $digest == "sha256:$(sha256sum "$local_apk" | cut -d' ' -f1)" ]]; then
      printf '%s\n' "$local_apk"
      return
    fi
  done
  gh release download "$release" -R "$GH_REPO" -p "$asset" -D "$WORK/published" --clobber >/dev/null ||
    die "Cannot read $asset on $release. Check GitHub access."
  if [[ -n $digest && $digest != "sha256:$(sha256sum "$file" | cut -d' ' -f1)" ]]; then
    die "The download of $asset does not match GitHub's checksum."
  fi
  printf '%s\n' "$file"
}

# GitHub has no signing certificate field. Inspect the actual signed APK.
github_apk_info() {
  local record="$1" tag asset file cert code expected="${RELEASE_APP:-$APP_ID}"
  tag="$(jq -r '.tag_name' <<< "$record")"
  asset="$(jq -r '[.assets[].name | select(endswith(".apk"))] | sort_by(contains("arm64") | not) | .[0] // empty' <<< "$record")"
  file="$(github_apk_file "$record" "$tag" "$asset")" || die "Cannot verify the GitHub APK on $tag."
  cert="$(cert_sha "$file")"
  [[ -n $cert && $(signature_status "$file") == release ]] || die "Cannot verify the signing certificate of $asset."
  read_apk_info "$file"
  valid_app_id "$APP_ID" && [[ -z $expected || $APP_ID == "$expected" ]] ||
    die "The application ID on $tag differs from the selected project. Check applicationId."
  RELEASE_APP="$APP_ID"
  if [[ $tag == "$RELEASE_TAG" ]]; then
    [[ $VERSION_NAME == "$REQUESTED_VERSION" ]] || die "$tag has a different version inside its APK."
    [[ -n $VERSION_CODE ]] || die "Could not read the previous version code of $tag."
    REPLACED_ASSET="$asset"
  fi
  if [[ ${2:-} == reference ]]; then
    # This is the signed binary F-Droid must reproduce, not a previous
    # release whose code the next build needs to exceed.
    FDROID_APK="$file"
    FDROID_CODE="$VERSION_CODE"
    remote_build_info "GitHub $tag" "$VERSION_NAME" "" "$cert"
  else
    code="$VERSION_CODE"
    # Compare the base version from pubspec with the previous base, not
    # the higher, per-processor Android code of the GitHub reference.
    if [[ $asset == *-arm64-v8a.apk && $code =~ ^[1-9][0-9]{0,8}2$ && $APK_ABIS == "'arm64-v8a'" ]] &&
        jq -e --arg stem "${asset%-arm64-v8a.apk}" '
          [.assets[].name] | index($stem+"-armeabi-v7a.apk") and index($stem+"-x86_64.apk")' <<< "$record" >/dev/null; then
      if (( code > GITHUB_SPLIT_FLOOR )); then GITHUB_SPLIT_FLOOR=$((code + 1)); fi
      GITHUB_SPLITS+=("$APP_ID/$VERSION_NAME/$code")
      code=$((code / 10))
      info "GitHub $tag ARM64 code $VERSION_CODE, base code $code"
    fi
    remote_build_info "GitHub $tag" "$VERSION_NAME" "$code" "$cert"
  fi
  if (( STATUS_ONLY )); then
    info "$APP_ID  signing certificate: $cert"
    printf '%s\n' "$APP_ID"
  fi
}

github_tag_commit() {
  # Release branches often have the tag's name. Resolve the full tag ref
  # even for annotated tags, whose Git object is not the commit itself.
  gh api "repos/$GH_REPO/commits/refs/tags/$1" --jq .sha
}

github_notes() {
  local previous base
  # A tag can move when another machine republishes. Use the published
  # commit, even if local tags are missing or out of date.
  previous="$(jq -r '.[] | select((.draft or .prerelease) | not) | .tag_name' "$WORK/github.json" |
    previous_tag "$RELEASE_TAG")"
  if [[ -z $previous ]]; then
    commit_notes "$(last_release_tag "$RELEASE_TAG")" "$RELEASE_COMMIT"
    return
  fi
  base="$(github_tag_commit "$previous")" ||
    die "Could not resolve the previous GitHub release $previous."
  [[ $base =~ ^[a-f0-9]{40}$ ]] || die "Unexpected commit for $previous."
  if git cat-file -e "$base^{commit}" 2>/dev/null; then
    commit_notes "$base" "$RELEASE_COMMIT"
  else
    gh api --paginate "repos/$GH_REPO/compare/$base...$RELEASE_COMMIT?per_page=100" |
      jq -r '.commits[] | select((.parents | length) < 2) | .commit.message | split("\n")[0]' | format_titles ||
      die "Could not compare the release commits on GitHub."
  fi
}

github_prepare() {
  local latest remote ref
  need gh
  find_github_repo
  [[ $GH_REPO =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || missing "a GitHub origin for this branch"
  remote="$(gh api "repos/$GH_REPO/commits/$RELEASE_COMMIT" --jq .sha)" ||
    die "Cannot read HEAD on GitHub. Push the commit and check gh access to $GH_REPO."
  [[ $remote == "$RELEASE_COMMIT" ]] || die "Push $RELEASE_COMMIT to $GH_REPO before publishing."
  gh api --paginate "repos/$GH_REPO/releases?per_page=100" | jq -es 'add | arrays' > "$WORK/github.json" ||
    die "Cannot list releases on $GH_REPO. Check gh access."
  jq --arg tag "$RELEASE_TAG" '.[] | select(.tag_name == $tag)' "$WORK/github.json" > "$WORK/existing.json"
  if (( REPUBLISH )); then
    [[ -s $WORK/existing.json ]] || die "No GitHub release $RELEASE_TAG to correct. Use pmc publish github."
    jq -e '(.draft or .immutable) | not' "$WORK/existing.json" >/dev/null ||
      die "$RELEASE_TAG is a draft or immutable. GitHub cannot replace it here."
    gh api "repos/$GH_REPO/git/ref/tags/$RELEASE_TAG" --jq .object.sha > "$WORK/tag-before" ||
      die "Cannot read the GitHub tag $RELEASE_TAG."
    github_apk_info "$(cat "$WORK/existing.json")"
  elif [[ -s $WORK/existing.json ]]; then
    die "GitHub already has $RELEASE_TAG. Use pmc republish github to correct it."
  else
    # A tag may predate the release. Never silently release a different commit.
    ref="$(gh api "repos/$GH_REPO/git/matching-refs/tags/$RELEASE_TAG" |
      jq -r --arg tag "refs/tags/$RELEASE_TAG" '.[] | select(.ref == $tag) | .object.sha')" ||
      die "Cannot check the GitHub tag $RELEASE_TAG."
    if [[ -n $ref && $ref != "$RELEASE_COMMIT" ]]; then
      [[ $(github_tag_commit "$RELEASE_TAG") == "$RELEASE_COMMIT" ]] ||
        die "Tag $RELEASE_TAG exists on a different commit."
    fi
    github_notes > "$WORK/github.md"
    [[ -s $WORK/github.md ]] || die "No release commit titles found for $RELEASE_TAG."
  fi
  latest="$(jq -c '[.[] | select((.draft or .prerelease) | not) | select(any(.assets[]; .name | endswith(".apk")))] | .[0] // empty' "$WORK/github.json")"
  if [[ -n $latest && $(jq -r '.tag_name' <<< "$latest") != "$RELEASE_TAG" ]]; then github_apk_info "$latest"; fi
}

github_send() {
  step "GitHub $RELEASE_TAG"
  if (( REPUBLISH )); then
    "$PMC_GITHUB" "$WORK" "$GH_REPO" "$RELEASE_COMMIT" "$REPLACED_ASSET" "$@" ||
      die "Could not finish correcting $RELEASE_TAG. Check the release files and tag on GitHub."
  else
    gh release create "$RELEASE_TAG" "$@" --target "$RELEASE_COMMIT" --title "$APP_LABEL $REQUESTED_VERSION" \
      --notes-file "$WORK/github.md" -R "$GH_REPO" || die "Could not create GitHub release $RELEASE_TAG."
  fi
  ok "Published $RELEASE_TAG on $GH_REPO."
}

# The repository indexes the ARM64 APK by its actual Android code. Only
# remove the processor digit for a release we know came from a split set.
myrepo_latest() {
  local entry version code key
  entry="$(jq -c --arg id "$APP_ID" '.packages[$id] // [] | max_by(.versionCode | tonumber) // empty |
    {versionName, versionCode, signer}' "$WORK/myrepo.json")"
  [[ -n $entry ]] || return 0
  version="$(jq -r .versionName <<< "$entry")"
  code="$(jq -r .versionCode <<< "$entry")"
  key="$APP_ID/$version/$code"
  if [[ $code =~ ^[1-9][0-9]{0,8}2$ ]] &&
      { in_list "$key" "${GITHUB_SPLITS[@]}" || [[ $key == "$(state_get myrepoSplit)" ]]; }; then
    jq -c '.baseCode = (.versionCode | tonumber / 10 | floor)' <<< "$entry"
  else
    printf '%s\n' "$entry"
  fi
}

myrepo_prepare() {
  local latest previous sha
  APP_ID="$RELEASE_APP"
  find_own_repo
  [[ -n $OWN_SCRIPT ]] || missing "a configured PMC_FDROID_REPO and its publish-apk-release.sh"
  OWN_CONF="$(own_app_conf)"
  [[ -n $OWN_CONF ]] || missing "$OWN_REPO/apps/<app>.conf with APP_ID=$APP_ID"
  if grep -qxF '# PMC_CHECK_REPO=1' "$OWN_SCRIPT"; then
    run_script -q "$OWN_SCRIPT" PMC_ANSWER_APP="$(basename "$OWN_CONF" .conf)" \
      PMC_ANSWER_CHECK=y PMC_ANSWER_SOURCE="$RELEASE_SOURCE" PMC_ANSWER_COMMIT="$RELEASE_COMMIT" ||
      die "Check the myrepo settings above before building."
  fi
  sha="$(own_value "$OWN_CONF" RELEASE_CERT)"
  remote_build_info "myrepo settings" "" "" "$sha"
  if repo_index myrepo; then
    latest="$(myrepo_latest)"
    previous="$(jq -r --arg id "$APP_ID" --arg v "$REQUESTED_VERSION" \
      '.packages[$id][]? | select(.versionName == $v) | .versionCode' "$WORK/myrepo.json")"
    if [[ -n $latest ]]; then
      MYREPO_FLOOR="$(jq -r .versionCode <<< "$latest")"
      remote_build_info myrepo "$(jq -r .versionName <<< "$latest")" "$(jq -r '.baseCode // .versionCode' <<< "$latest")" \
        "$(jq -r '.signer // empty' <<< "$latest")"
    fi
    if (( ! REPUBLISH )) && [[ -n $previous ]]; then die "myrepo already has $REQUESTED_VERSION. Use pmc republish myrepo."; fi
  fi
  if (( REPUBLISH )) && [[ -z ${previous:-} ]]; then
    die "Could not find $REQUESTED_VERSION in the myrepo index. No release to correct."
  fi
}

myrepo_send() {
  local slug
  slug="$(basename "$OWN_CONF" .conf)"
  step "Uploading $VERSION_NAME directly to myrepo"
  run_script "$OWN_SCRIPT" PMC_ANSWER_APP="$slug" PMC_ANSWER_VERSION="$VERSION_NAME" PMC_ANSWER_CODE="${MYREPO_CODE:-$VERSION_CODE}" \
    PMC_ANSWER_FILES="$1" PMC_ANSWER_NOTES="$WORK/notes" PMC_ANSWER_SOURCE="$RELEASE_SOURCE" \
    PMC_ANSWER_COMMIT="$RELEASE_COMMIT" PMC_ANSWER_CHECK=n PMC_ANSWER_UPLOAD=y PMC_ANSWER_RESTORE=n PMC_ANSWER_REMOVE_OLD=y \
    PMC_REPUBLISH="$REPUBLISH" || die "Publishing to myrepo failed."
  if [[ -n $MYREPO_CODE ]]; then state_set myrepoSplit "$APP_ID/$VERSION_NAME/$MYREPO_CODE"; fi
}


android_lock() {
  # Version allocation and publication must agree even with two terminals.
  local dir
  dir="$(default_output_dir)"
  mkdir -p "$dir"
  exec {release_lock}>"$dir/.pmc-publish.lock"
  flock -n "$release_lock" || die "This project's test or release is already running."
}

# Additional version history, in the same order as version-codes.tsv.
# Older split APKs in the shared index can have higher codes than GitHub's
# single download. Reading the index needs no publisher or login. Never use
# an unselected store's certificate to choose or reject a signing key.
release_history() {
  local ledger
  printf '%s\t%s\n' "$(state_get versionCode)" "$(state_get versionName)"
  ledger="$(default_output_dir)/version-codes.tsv"
  if [[ -s $ledger ]]; then cut -f1,2 "$ledger"; fi
  if [[ -n $APP_ID && -z $FDROID_CODE && ( -z $RELEASE_CODE || $REPUBLISH == 1 ) ]] &&
      ! selected myrepo && repo_index myrepo 2>/dev/null; then
    myrepo_latest | jq -r '[.baseCode // .versionCode, .versionName] | @tsv' 2>/dev/null || true
  fi
}

prepare_code() {
  local code="$RELEASE_CODE" floor="${REMOTE_CODE:-0}" previous="$REMOTE_VERSION" known last last_code
  known="$(kept_code "$REQUESTED_VERSION")"
  if [[ ! $known =~ ^[1-9][0-9]{0,9}$ ]]; then known=0; fi
  while IFS=$'\t' read -r last_code last; do
    if [[ ! $last_code =~ ^[1-9][0-9]{0,9}$ ]] || (( last_code > 2100000000 )); then continue; fi
    if [[ $last == "$REQUESTED_VERSION" ]]; then
      # A later publish to another store can reuse this version's build
      # number. A correction must exceed every previous build of it.
      if (( last_code > known )); then known="$last_code"; fi
    elif (( last_code > floor )); then
      floor="$last_code"
      previous="$last"
    fi
  done < <(release_history)
  if [[ -n $FDROID_CODE ]]; then
    if [[ ! $FDROID_CODE =~ ^[1-9][0-9]{0,9}$ ]] || (( FDROID_CODE <= floor || FDROID_CODE > 2100000000 )); then
      if (( FDROID_SPLIT )); then
        die "Commit and push version: $REQUESTED_VERSION+$((floor + 1)) or higher in pubspec.yaml for F-Droid."
      fi
      die "The GitHub APK code must exceed $floor for F-Droid. Include github to correct the binary too."
    fi
    if [[ -n $code && $code != "$FDROID_CODE" && $REPUBLISH == 0 ]]; then
      die "versionCode in $RELEASE_SPEC must match the F-Droid source or reference ($FDROID_CODE)."
    fi
    code="$FDROID_CODE"
  elif (( REPUBLISH )); then
    if (( known > floor )); then floor="$known"; fi
    (( floor > 0 )) || die "No previous Android version code was found for $REQUESTED_VERSION."
    # A release file may still contain the code of the original release.
    if (( ${code:-0} <= floor )); then code=$((floor + 1)); fi
  elif [[ -z $code ]]; then
    if (( known > floor )); then code="$known"
    elif [[ $CUR_CODE =~ ^[1-9][0-9]{0,9}$ ]] && (( CUR_CODE > floor )); then
      if [[ $CUR_NAME == "$REQUESTED_VERSION" ]]; then code="$CUR_CODE"
      else code="$(next_code "$CUR_NAME" "$CUR_CODE" "$REQUESTED_VERSION")"; fi
    elif (( floor )); then code="$(next_code "$previous" "$floor" "$REQUESTED_VERSION")"
    fi
    if [[ -z $code ]] && (( ASK )); then code="$(ask "Android version code")"; fi
  fi
  if [[ ! $code =~ ^[1-9][0-9]{0,9}$ ]] || (( code <= floor || code > 2100000000 )); then
    missing "versionCode in $RELEASE_SPEC (a number above $floor, up to 2100000000)"
  fi
  SET_NAME="$REQUESTED_VERSION"
  SET_CODE="$code"
  VERSION_SETTLED=1
  use_version "$SET_NAME" "$SET_CODE"
  ok "Release $SET_NAME (code $SET_CODE)"
}

fdroid_prepare() {
  local summary reference commit abi asset file
  local -a signers=()
  need glab
  FDROID_SCRIPT="$(find_script publish apk fdroid)"
  local -a flags=()
  if [[ -n $FDROID_SCRIPT ]]; then flags+=(--custom); fi
  if (( REPUBLISH )); then flags+=(--republish); fi
  "$PMC_FDROID" prepare "$WORK" "$APP_ID" "$REQUESTED_VERSION" "$RELEASE_COMMIT" \
    "$(default_output_dir)" "${flags[@]}" || die "Could not prepare the F-Droid submission."
  summary="$WORK/fdroid.json"
  if jq -e '.splits' "$summary" >/dev/null; then
    FDROID_SPLIT=1
    FDROID_CODE="$(jq -er .sourceCode "$summary")"
    info "F-Droid APKs: $(jq -r '.splits | to_entries | map("\(.key) (\(.value.code))") | join(", ")' "$summary")"
  fi
  remote_build_info F-Droid "$(jq -r '.previousVersion // empty' "$summary")" \
    "$(jq -r '.previousBase // .previousCode // empty' "$summary")"
  mapfile -t signers < <(jq -r '.allowedSigners[]?' "$summary")
  if (( ${#signers[@]} == 1 )); then remote_build_info "F-Droid binary" "" "" "${signers[0]}"; fi
  FDROID_GITHUB="$(jq -r '.githubBinary // empty' "$summary")"
  if [[ -n $FDROID_GITHUB ]]; then
    need gh
    find_github_repo
    [[ ${GH_REPO,,} == "${FDROID_GITHUB,,}" ]] || die "F-Droid expects a signed APK from $FDROID_GITHUB. Check origin."
    if ! selected github; then
      reference="$(gh api "repos/$GH_REPO/releases/tags/$RELEASE_TAG")" ||
        die "F-Droid needs the public GitHub APK for $RELEASE_TAG. Include github or publish it first."
      jq -e --arg tag "$RELEASE_TAG" '.tag_name == $tag and (.draft | not)' <<< "$reference" >/dev/null ||
        die "The GitHub reference for F-Droid must be a published $RELEASE_TAG release."
      commit="$(github_tag_commit "$RELEASE_TAG")" || die "Cannot verify $RELEASE_TAG."
      [[ $commit == "$RELEASE_COMMIT" ]] || die "F-Droid needs the same commit as the signed GitHub APK."
      if (( FDROID_SPLIT )); then
        while read -r abi; do
          asset="$(jq -er --arg abi "$abi" '[.assets[].name | select(endswith("-"+$abi+".apk"))] |
            select(length == 1) | .[0]' <<< "$reference")" ||
            die "F-Droid needs one $abi APK on $RELEASE_TAG. Include github when correcting the release."
          file="$(github_apk_file "$reference" "$RELEASE_TAG" "$asset")" || die "Cannot read $asset."
          FDROID_REFERENCES+=("$file")
        done < <(jq -r '.splits | keys[]' "$summary")
      else
        github_apk_info "$reference" reference
      fi
    fi
  fi
}

fdroid_send() {
  local apk="$1" request
  step "F-Droid"
  if [[ -n $FDROID_SCRIPT ]]; then
    fdroid_project y "$apk"
  fi
  request="$("$PMC_FDROID" submit "$WORK" "$VERSION_CODE")" ||
    die "F-Droid submission failed. Check pmc publish fdroid --status."
  fdroid_status "$request"
}

# The release commit is already public. Point out missing Fastlane files
# without writing a dirty checkout or sending the notes to fdroiddata.
fdroid_source_notes() {
  local note locale code path
  [[ -z $FDROID_SCRIPT && -d $RELEASE_SOURCE/fastlane/metadata/android ]] || return 0
  local -a codes=("$SET_CODE")
  if (( FDROID_SPLIT )); then
    mapfile -t codes < <(jq -r '.splits[].code' "$WORK/fdroid.json")
  fi
  for note in "$WORK"/notes/*.txt; do
    locale="${note##*/}"
    for code in "${codes[@]}"; do
      path="fastlane/metadata/android/${locale%.txt}/changelogs/$code.txt"
      if ! git -C "$RELEASE_SOURCE" cat-file -e "$RELEASE_COMMIT:$path" 2>/dev/null; then
        caution "F-Droid release notes missing from the app commit: $path"
      fi
    done
  done
}

fdroid_project() {
  run_script "$FDROID_SCRIPT" PMC_ANSWER_VERSION="$SET_NAME" PMC_ANSWER_VERSIONCODE="$SET_CODE" \
    PMC_ANSWER_COMMIT="$RELEASE_COMMIT" PMC_ANSWER_FILES="${2:-}" PMC_ANSWER_NOTES="$WORK/notes" \
    PMC_ANSWER_UPLOAD="$1" PMC_FDROID_WORK="$WORK" PMC_REPUBLISH="$REPUBLISH" ||
    die "The project's F-Droid step failed."
}

# Map the source tree, including relative monorepo dependencies, only for
# Flutter and its children. Never create or remove the host's /home/runner.
flutter_in_runner() {
  local repo_name="$PMC_FLUTTER_RUNNER" subdir="$PMC_FLUTTER_SUBDIR" source="$PWD" target checkout
  local -a mounts=(--dev-bind / / --tmpfs /home)
  [[ $repo_name =~ ^[a-zA-Z0-9_.-]+$ && $repo_name != . && $repo_name != .. ]] ||
    die "Invalid Flutter runner repository."
  checkout="/home/runner/work/$repo_name/$repo_name"
  target="$checkout"
  if [[ $subdir != . ]]; then
    [[ $subdir =~ ^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$ && /$subdir/ != */../* &&
       $PWD == */"$subdir" ]] || die "Run Flutter from the F-Droid app directory ($subdir)."
    source="${PWD%/"$subdir"}"
    target+="/$subdir"
  fi
  if [[ $HOME == /home/* ]]; then
    [[ $HOME != /home/runner && $HOME != /home/runner/* ]] || die "Use a separate home for the Flutter build."
    mounts+=(--bind "$HOME" "$HOME")
  fi
  if [[ ${PUB_CACHE:-} == "$PWD/"* ]]; then
    mounts+=(--setenv PUB_CACHE "$target/${PUB_CACHE#"$PWD/"}")
  fi
  # A Gradle daemon from outside this mount cannot see the runner checkout.
  need bwrap
  exec bwrap "${mounts[@]}" --bind "$source" "$checkout" \
    --chdir "$target" --setenv PWD "$target" \
    --setenv GRADLE_OPTS "${GRADLE_OPTS:-} -Dorg.gradle.daemon=false" -- flutter "$@"
}

# The Dart snapshot includes the absolute project path. Extract only the
# pinned sources, then let run_flutter expose the path used by the recipe.
# Never execute shell commands from a downloaded recipe on the host.
build_fdroid_splits() (
  local plan="$WORK/fdroid.json" root subdir abi platform apk name explicit
  local -a version_args=()
  local SCRIPT_HOME PROJECT_TYPE=flutter
  SCRIPT_HOME="$(projects_root)"
  root="$(jq -er .flutterRoot "$plan")"
  subdir="$(jq -er .subdir "$plan")"
  if [[ $root == "/home/runner/work/$PMC_FLUTTER_RUNNER/$PMC_FLUTTER_RUNNER" ]]; then
    root="$WORK/fdroid-source"
  elif [[ $root != "/tmp/pmc-fdroid-$RELEASE_APP" && $root != "/tmp/$RELEASE_APP" ]]; then
    die "Unexpected F-Droid build path."
  fi
  cd "$RELEASE_SOURCE/$subdir"
  select_key
  unset ANDROID_KEYSTORE_PATH ANDROID_KEYSTORE_PASSWORD ANDROID_KEY_ALIAS ANDROID_KEY_PASSWORD
  mkdir -m 700 "$root" || die "F-Droid build folder $root already exists. Check for a running build."
  trap 'rm -rf -- "$root"' EXIT
  git -C "$RELEASE_SOURCE" archive "$RELEASE_COMMIT" | tar -x -C "$root" ||
    die "Cannot extract the F-Droid source commit."
  cd "$root/$subdir"
  check_flutter_version
  export PUB_CACHE="$PWD/.pub-cache"
  run_flutter pub get --enforce-lockfile || die "Flutter could not install the locked dependencies."
  if jq -e .disableJniBuildId "$plan" >/dev/null; then
    sed -i -e '/^cmake_minimum_required/a add_link_options("LINKER:--build-id=none")' \
      "$PUB_CACHE"/hosted/pub.dev/jni-*/src/CMakeLists.txt || die "Cannot match F-Droid's native library settings."
  fi
  mkdir -p "$OUTPUT"
  while IFS=$'\t' read -r abi platform explicit; do
    step "F-Droid $abi"
    version_args=()
    if [[ $explicit == true ]]; then
      version_args=(--no-pub --build-name="$SET_NAME" --build-number="$SET_CODE")
    fi
    run_flutter build apk --release --split-per-abi --target-platform="$platform" "${version_args[@]}" ||
      die "Flutter could not build the $abi APK."
    apk="build/app/outputs/flutter-apk/app-$abi-release.apk"
    [[ -f $apk ]] || die "Flutter did not produce $apk."
    read_apk_info "$apk"
    name="$(output_name release "$abi" release)"
    sign_apk "$apk" "$OUTPUT/$name.apk"
  done < <(jq -r '.splits | to_entries[] | [.key, .value.platform, .value.explicitVersion] | @tsv' "$plan")
)

fdroid_split_files() {
  # A normal ARM64 build can have the same filename and a different code.
  local BUILD_AAB=0 destination
  if (( ${#FDROID_REFERENCES[@]} )); then
    BUILT_FILES=("${FDROID_REFERENCES[@]}")
    verify_build fdroid
    clean_release_source
  else
    destination="$(output_dir)"
    local OUTPUT="$destination/fdroid"
    build_for_stores fdroid
    FDROID_REFERENCES=("${BUILT_FILES[@]}")
  fi
}

require_arm64() {
  [[ -z $APK_ABIS || $APK_ABIS == "'arm64-v8a'" ]] ||
    die "Expected only arm64-v8a native libraries. Found $APK_ABIS."
}

# A project release script can make the same three files as F-Droid.
# Require a complete set with one common name, independent of file order.
split_apk_set() {
  local path stem=""
  local -a apks=()
  for path in "$@"; do
    [[ $path == *.apk ]] || continue
    apks+=("$path")
    if [[ $path == *-arm64-v8a.apk ]]; then stem="${path%-arm64-v8a.apk}"; fi
  done
  [[ ${#apks[@]} == 3 && -n $stem ]] &&
    in_list "$stem-armeabi-v7a.apk" "${apks[@]}" && in_list "$stem-x86_64.apk" "${apks[@]}"
}

clean_release_source() {
  local changes
  changes="$(git status --porcelain --untracked-files=no)" || die "Cannot check the release checkout."
  [[ -z $changes ]] || die "Commit the tracked changes before publishing a release."
  [[ $(git rev-parse HEAD) == "$RELEASE_COMMIT" ]] || die "HEAD changed while preparing the release. Nothing uploaded."
}

# Record only clean checkouts. A title can occur on different commits.
android_build_commit() {
  local changes commit
  commit="$(git rev-parse HEAD 2>/dev/null)" || return 1
  [[ $commit =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || return 1
  changes="$(git status --porcelain --untracked-files=normal 2>/dev/null)" || return 1
  [[ -z $changes ]] || return 1
  printf '%s\n' "$commit"
}

# A project can have separate modules and external build scripts. Only
# store the digest of the options, never a key path or credential.
android_build_record() {
  local type="$1" commit="$2" dir="$3" script builder="" options
  if [[ $type == fdroid ]]; then
    builder="$(jq -cS .splits "$WORK/fdroid.json" | sha256sum)" || return 1
  else
    script="$(find_script build apk "$type")"
    if [[ -f $script ]]; then builder="$(sha256sum < "$script")" || return 1; fi
    if [[ -n ${PMC_FLUTTER_RUNNER:-} ]]; then builder+=":$PMC_FLUTTER_RUNNER/$PMC_FLUTTER_SUBDIR"; fi
  fi
  options="$(printf '%s\0' "$builder" "${MODULE:-$(state_get module)}" "${FLAVOR_OPT:-$(state_get flavor)}" \
    "$KEY" "${ANDROID_KEY_ALIAS:-}" | sha256sum)"
  printf '%s/.pmc-%s-%s-%s.tsv\n' "$dir" "$type" "$commit" "${options%% *}"
}

remember_android_build() {
  local type="$1" commit="$2" dir="$3" record tmp path name digest
  [[ -n $commit && $(android_build_commit) == "$commit" ]] || return 0
  valid_app_id "$APP_ID" && [[ $VERSION_CODE =~ ^[1-9][0-9]{0,9}$ && $VERSION_NAME =~ ^[0-9.]+(-test\.[0-9]+)?$ ]] || return 0
  record="$(android_build_record "$type" "$commit" "$dir")" || return 0
  tmp="$(mktemp "$dir/.pmc-record.XXXXXXXX")"
  {
    printf '%s\t%s\t%s\n' "$APP_ID" "$VERSION_NAME" "$VERSION_CODE"
    for path in "${BUILT_FILES[@]}"; do
      name="${path##*/}"
      case "${name,,}" in *.apk|*.aab|*sha256sums.txt|*.sha256) ;; *) continue ;; esac
      [[ $path == "$dir/$name" && ! -L $path && $name != *[[:cntrl:]]* ]] || continue
      digest="$(sha256sum < "$path")"
      printf '%s\t%s\n' "${digest%% *}" "$name"
    done
  } > "$tmp"
  mv -fT "$tmp" "$record"
}

# A retry can use exactly the same test, including after a failed upload.
# Never revive a withdrawn build or overwrite a different published test.
current_test_build() {
  local id="$1" version="$2" code="$3" digest="$4" base="${2%-test.*}" wanted file
  [[ $version =~ ^[0-9]{1,4}\.[0-9]{1,2}\.[0-9]{1,2}-test\.[1-9][0-9]?$ ]] || return 1
  [[ $code == "$(test_code "$base" "${version##*.}")" ]] || return 1
  matches_test_id "$RELEASE_APP" "$base" "$id" || return 1
  [[ -z ${PMC_ANSWER_VERSION:-} || $version == "$PMC_ANSWER_VERSION" ]] || return 1
  [[ -z ${PMC_ANSWER_CODE:-} || $code == "$PMC_ANSWER_CODE" ]] || return 1
  [[ -z ${PMC_ANSWER_TEST_NUMBER:-} || ${version##*.} == "$PMC_ANSWER_TEST_NUMBER" ]] || return 1
  wanted="${PMC_ANSWER_COMING:-$(branch_version)}"
  if [[ -z $wanted ]]; then
    wanted="$(published_test_version)"
    [[ -z $wanted || $(printf '%s\n' "$wanted" "$base" | sort -V | tail -1) == "$base" ]] || return 1
  else
    if [[ $wanted =~ ^[0-9]+\.[0-9]+$ ]]; then wanted+=".0"; fi
    [[ $base == "$wanted" ]] || return 1
  fi
  file="${id}_$code.apk"
  [[ ! -e $PMC_FDROID_TEST_REPO/cache/withdrawn/$file ]] || return 1
  (( code >= $(highest_test_code "$base") )) || return 1
  if [[ -s $WORK/test.json ]]; then
    jq -e --arg id "$id" --argjson code "$code" --arg hash "$digest" '
      all(.packages[$id][]?; (.versionCode | tonumber) < $code or
        ((.versionCode | tonumber) == $code and .hashType == "sha256" and .hash == $hash))
    ' "$WORK/test.json" >/dev/null || return 1
  fi
}

reuse_android_build() {
  local type="$1" commit="$2" dir="$3" record id version code digest name path actual apk="" bundle=""
  local -a files=()
  [[ -n $commit && $REPUBLISH == 0 && $LEGACY_PUBLISHERS == 0 ]] || return 1
  record="$(android_build_record "$type" "$commit" "$dir")" || return 1
  [[ -s $record && ! -L $record ]] || return 1
  {
    IFS=$'\t' read -r id version code || return 1
    [[ $code =~ ^[1-9][0-9]{0,9}$ ]] || return 1
    if [[ $type != test ]]; then
      [[ $version == "$SET_NAME" && $code == "$SET_CODE" && ( -z $RELEASE_APP || $id == "$RELEASE_APP" ) ]] || return 1
    fi
    while IFS=$'\t' read -r digest name; do
      [[ $name != */* && $name != *[[:cntrl:]]* && $digest =~ ^[a-f0-9]{64}$ ]] || return 1
      case "${name,,}" in
        *.apk) [[ -z $apk || $type != test ]] || return 1; apk="$digest" ;;
        *.aab) (( BUILD_AAB )) || continue; [[ -z $bundle ]] || return 1; bundle="$digest" ;;
        *sha256sums.txt|*.sha256) ;;
        *) return 1 ;;
      esac
      path="$dir/$name"
      [[ -f $path && ! -L $path ]] || return 1
      actual="$(sha256sum < "$path")" || return 1
      [[ ${actual%% *} == "$digest" ]] || return 1
      files+=("$path")
    done
  } < "$record"
  [[ -n $apk && ( $BUILD_AAB == 0 || -n $bundle ) ]] || return 1
  if [[ $type == fdroid && ${#files[@]} != 3 ]]; then return 1; fi
  if [[ $type == test ]]; then
    current_test_build "$id" "$version" "$code" "$apk" || return 1
    SET_NAME="$version"
    REUSED_TEST_ID="$id"
  fi
  BUILT_FILES=("${files[@]}")
  ok "Reusing $version from commit ${commit:0:12}. Skipping the build."
}

# New builds use a private destination until verification has succeeded.
build_for_stores() {
  local destination path name commit reused=0 REUSED_TEST_ID="" root
  local -x PMC_FLUTTER_RUNNER="" PMC_FLUTTER_SUBDIR=""
  if [[ -s $WORK/fdroid.json && ( $1 == fdroid || ( $FDROID_SPLIT == 0 && -z $FDROID_APK ) ) ]]; then
    root="$(jq -r '.flutterRoot // empty' "$WORK/fdroid.json")"
    if [[ $root == /home/runner/work/* ]]; then
      PMC_FLUTTER_RUNNER="${root##*/}"
      PMC_FLUTTER_SUBDIR="$(jq -er .subdir "$WORK/fdroid.json")"
    fi
  fi
  destination="$(output_dir)"
  local OUTPUT="$WORK/verified"
  commit="$(android_build_commit || true)"
  if reuse_android_build "$1" "$commit" "$destination"; then
    reused=1
  elif [[ $1 == fdroid ]]; then
    OUTPUT="$WORK/splits"
    build_fdroid_splits
    BUILT_FILES=("$OUTPUT"/*.apk)
  else
    BUILT_FILES=()
    cmd_build "$1"
  fi
  verify_build "$1"
  if [[ $1 != test ]]; then clean_release_source; fi
  if (( reused )) && [[ $(android_build_commit) != "$commit" ]]; then
    die "The source changed while checking the saved APK. Retry the upload."
  fi
  local -a checked=("${BUILT_FILES[@]}")
  BUILT_FILES=()
  APKS_FOR_GITHUB=()
  RELEASE_APK=""
  for path in "${checked[@]}"; do
    name="${path##*/}"
    case "${name,,}" in
      *.apk)
        if [[ -z $RELEASE_APK || $name == *-arm64-v8a.apk ]]; then RELEASE_APK="$destination/$name"; fi ;;
      *.aab) PLAY_BUNDLE="$destination/$name" ;;
      *sha256sums.txt|*.sha256) ;;
      *) continue ;;
    esac
    if (( ! reused )); then mv -fT "$path" "$destination/$name"; fi
    BUILT_FILES+=("$destination/$name")
    if [[ ${path,,} != *.aab ]]; then APKS_FOR_GITHUB+=("$destination/$name"); fi
    if (( ! reused )); then ok "Saved $destination/$name"; fi
  done
  if (( ! reused )); then remember_android_build "$1" "$commit" "$destination"; fi
}

# Recheck saved files just like freshly built files. Reject an
# unexpected split, app, signer or version before contacting any uploader.
verify_build() {
  local path sha apk="" id="$RELEASE_APP" abi expected signer="" split=0
  local -a references=()
  if [[ $1 == fdroid ]]; then
    split=1
  elif [[ $1 == release ]] && split_apk_set "${BUILT_FILES[@]}"; then
    [[ -z $FDROID_GITHUB || $FDROID_SPLIT == 1 || -n $FDROID_APK ]] ||
      die "F-Droid expects one reference APK for this recipe."
    (( SET_CODE * 10 + 3 <= 2100000000 )) || die "The split APK version codes exceed Android's limit."
    split=1
  elif [[ $1 == release ]] && (( ! FDROID_SPLIT && GITHUB_SPLIT_FLOOR >= SET_CODE )); then
    die "The previous GitHub release has split APKs. Supply all three or raise the single APK code above $GITHUB_SPLIT_FLOOR."
  fi
  for path in "${BUILT_FILES[@]}"; do
    [[ -f $path && ! -L $path && $path != *$'\n'* ]] || die "Invalid build output: $path"
    case "${path,,}" in
      *.apk)
        [[ -z $apk || $split == 1 ]] || die "Expected one ARM64 APK or one complete ARM32, ARM64 and x86_64 release set."
        apk="$path" ;;
      *.aab)
        [[ $BUILD_AAB == 1 && -z $PLAY_BUNDLE ]] || die "Unexpected bundle from the project build script."
        PLAY_BUNDLE="$path" ;;
      *) continue ;;
    esac
    sha="$(cert_sha "$path")"
    [[ $sha =~ ^[a-f0-9]{64}$ ]] || die "Cannot verify a single signing certificate for $path."
    # Some existing test apps have an original certificate named Android Debug.
    # Only the exact certificate declared for this test app can use that name.
    if [[ $BUILD_PUBLISH == test && $path == "$apk" && -n $TEST_CERT_SHA256 ]]; then
      [[ $sha == "$TEST_CERT_SHA256" ]] || die "The APK signer differs from PMC_TEST_CERT_SHA256."
    else
      case "$(signature_status "$path")" in
        release) ;;
        debug) die "Android Debug certificate on $path. Use the app's signing key. For an existing test key, see pmc test -h." ;;
        *) die "Signature verification failed for $path." ;;
      esac
    fi
    if [[ $path == "$apk" && -n $PUB_SHA && $sha != "$PUB_SHA" ]]; then die "The APK signing key differs from $PUB_TAG."; fi
    if [[ $path == "$apk" && -s $WORK/fdroid.json ]]; then
      jq -e --arg sha "$sha" '(.allowedSigners // []) | length == 0 or index($sha) != null' "$WORK/fdroid.json" >/dev/null ||
        die "The APK signing certificate is not allowed by F-Droid."
    fi
    if (( split )) && [[ $path == "$apk" ]]; then
      read_apk_info "$apk"
      case "$apk" in
        *-armeabi-v7a.apk) abi=armeabi-v7a; expected="${SET_CODE}1" ;;
        *-arm64-v8a.apk) abi=arm64-v8a; expected="${SET_CODE}2" ;;
        *-x86_64.apk) abi=x86_64; expected="${SET_CODE}3" ;;
        *) die "Unexpected split APK name: $apk" ;;
      esac
      if [[ $1 == fdroid ]]; then
        expected="$(jq -er --arg abi "$abi" '.splits[$abi].code' "$WORK/fdroid.json")" ||
          die "Unexpected F-Droid APK name: $apk"
      fi
      if [[ -z $id ]]; then id="$APP_ID"; fi
      valid_app_id "$id" && [[ $id != *.test && $id != *.test.v* ]] || die "Invalid release app ID: $id."
      [[ $APP_ID == "$id" && $VERSION_NAME == "$SET_NAME" && $VERSION_CODE == "$expected" &&
         $APK_DEBUGGABLE == 0 && $APK_ABIS == "'$abi'" && ${signer:-$sha} == "$sha" ]] ||
        die "Expected a signed $id $SET_NAME ($expected) release for $abi with the same key as the other APKs."
      signer="$sha"
      if [[ $1 == release && $abi == arm64-v8a ]]; then MYREPO_CODE="$VERSION_CODE"; fi
      references+=(--apk "$path")
    fi
  done
  [[ -n $apk ]] || die "No APK saved by this build."
  if [[ $1 == fdroid ]]; then
    "$PMC_FDROID" check "$WORK" "$SET_CODE" "${references[@]}" || die "Cannot use these F-Droid reference APKs."
    VERSION_CODE="$SET_CODE"
    return
  fi
  if (( split )); then
    VERSION_CODE="$SET_CODE"
  else
    read_apk_info "$apk"
    require_arm64
  fi
  (( ! APK_DEBUGGABLE )) || die "Cannot publish a debuggable APK. Build the release variant."
  if ! valid_app_id "$APP_ID" || [[ ! $VERSION_CODE =~ ^[1-9][0-9]{0,9}$ || -z $VERSION_NAME ]] || (( VERSION_CODE > 2100000000 )); then
    die "Cannot read the package name or version from $apk. Check aapt2."
  fi
  if [[ $BUILD_PUBLISH == test ]]; then
    [[ $APP_ID =~ \.test(\.v[0-9]+_[0-9]+_[0-9]+)?$ && $VERSION_NAME =~ ^[0-9]{1,4}\.[0-9]{1,2}\.[0-9]{1,2}-test\.[1-9][0-9]?$ ]] ||
      die "Expected a separate .test application and an X.Y.Z-test.N version."
    local base="${VERSION_NAME%%-test.*}" expected_name="${SET_NAME:-${PMC_ANSWER_VERSION:-}}"
    [[ $VERSION_CODE == "$(test_code "$base" "${VERSION_NAME##*-test.}")" ]] ||
      die "Test version $VERSION_NAME does not match Android code $VERSION_CODE."
    if [[ -n $expected_name && $VERSION_NAME != "$expected_name" ]]; then
      die "Expected test version $expected_name, got $VERSION_NAME. Nothing uploaded."
    fi
    [[ -z $id ]] || matches_test_id "$id" "$base" "$APP_ID" ||
      die "Unexpected test ID $APP_ID for $id $base. Nothing uploaded."
    [[ -z $REUSED_TEST_ID || $REUSED_TEST_ID == "$APP_ID" ]] || die "Saved test ID differs from its build record."
    if [[ -s $WORK/test.json ]]; then
      if [[ -z $REUSED_TEST_ID ]]; then
        jq -e --arg id "$APP_ID" --argjson code "$VERSION_CODE" \
          'all(.packages[$id][]?; (.versionCode | tonumber) < $code)' "$WORK/test.json" >/dev/null ||
          die "Test version code $VERSION_CODE is already in use or outdated."
      fi
      local previous_cert
      previous_cert="$(jq -r --arg id "$APP_ID" '.packages[$id] // [] | max_by(.versionCode | tonumber) | .signer // empty' "$WORK/test.json")"
      if [[ -n $previous_cert && $(normalize_sha "$previous_cert") != "$sha" ]]; then die "Test signer differs from the published APK."; fi
    fi
  else
    [[ $APP_ID != *.test && $APP_ID != *.test.v* && ( -z $id || $APP_ID == "$id" ) ]] ||
      die "Unexpected release application $APP_ID. Check applicationId."
    [[ $VERSION_NAME == "$SET_NAME" && $VERSION_CODE == "$SET_CODE" ]] ||
      die "Expected $SET_NAME ($SET_CODE), got $VERSION_NAME ($VERSION_CODE). Nothing uploaded."
    if (( BUILD_AAB )); then
      [[ -n $PLAY_BUNDLE ]] || die "Google Play requires a signed .aab from this build."
      verify_bundle "$PLAY_BUNDLE"
    fi
  fi
}

verify_bundle() {
  local bundle="$1" name expected value
  for name in package android:versionName android:versionCode; do
    case $name in
      package) expected="$APP_ID" ;;
      android:versionName) expected="$VERSION_NAME" ;;
      android:versionCode) expected="$VERSION_CODE" ;;
    esac
    value="$(limited bundletool dump manifest --bundle="$bundle" --xpath="/manifest/@$name")" ||
      die "Cannot check $name in $bundle."
    [[ $value == "$expected" ]] || die "The Play bundle has $name=$value. Expected $expected."
  done
}

publish_release() {
  local f RELEASE_APK="" MYREPO_CODE="" MYREPO_FLOOR=0
  (( ! ${#PASS_ARGS[@]} )) || die "pmc publish takes destinations, not files or program arguments."
  if [[ -n $REQUESTED_VERSION && ! $REQUESTED_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then die "--version needs x.y.z."; fi
  if (( STATUS_ONLY && REPUBLISH )); then die "Use pmc publish --status."; fi
  BUILD_AAB=0
  if [[ -n $KIND && $KIND != apk ]] && (( ! STATUS_ONLY && ! REPUBLISH )); then
    [[ -z $REQUESTED_VERSION ]] || die "--version is for Android releases."
    cmd_publish "$@"
    return
  fi
  choose_targets "$@"
  (( ${#SELECTED[@]} )) || return 0
  BUILD_PUBLISH=release
  if (( STATUS_ONLY )); then publish_status; return; fi
  KIND=apk
  enter_branch
  if [[ -z $REQUESTED_VERSION ]]; then REQUESTED_VERSION="$(branch_version)"; fi
  if [[ -z $REQUESTED_VERSION && $ASK == 1 ]]; then REQUESTED_VERSION="$(ask "Release version (x.y.z)")"; fi
  [[ $REQUESTED_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || missing "version (use a vX.Y.Z branch or --version x.y.z)"
  read_release "$REQUESTED_VERSION"
  RELEASE_TAG="v$REQUESTED_VERSION"
  RELEASE_SOURCE="$(git rev-parse --show-toplevel)" || die "Run this in the project's Git checkout."
  RELEASE_COMMIT="$(git rev-parse HEAD)" || die "The release needs a commit."
  clean_release_source
  android_lock
  if [[ -z $(find_script build apk release) ]]; then
    open_project
    pick_app
    find_version_source
  elif is_flutter_root . || is_flutter_root apps/flutter; then
    # A monorepo's custom build can still use the Flutter version as a
    # starting point, including on machines with no local build history.
    local flutter_dir=.
    if ! is_flutter_root .; then flutter_dir=apps/flutter; fi
    local project_version
    project_version="$(cd "$flutter_dir" && PROJECT_TYPE=flutter find_version_source && printf '%s+%s' "$CUR_NAME" "$CUR_CODE")"
    CUR_NAME="${project_version%%+*}"
    CUR_CODE="${project_version##*+}"
  elif is_android_root . && ! is_mach_root .; then
    find_version_source
  fi
  RELEASE_APP="$(known_application)"
  # The release certificate is taken only from the requested stores. Play's
  # distribution certificate may legitimately differ from its upload key.
  PUB_STATE=none
  APP_ID="$RELEASE_APP"
  if selected fdroid && [[ -n $APP_ID ]]; then fdroid_prepare; fi
  if selected github; then github_prepare; fi
  if [[ -z $RELEASE_APP && $ASK == 1 ]]; then RELEASE_APP="$(ask "Release application ID")"; fi
  if [[ -n $RELEASE_APP ]] && ! valid_app_id "$RELEASE_APP"; then
    die "Invalid release application ID."
  fi
  if [[ -z $RELEASE_APP && ( ${#SELECTED[@]} -gt 1 || ${SELECTED[0]} != github ) ]]; then
    missing "applicationId in $RELEASE_SPEC"
  fi
  APP_ID="$RELEASE_APP"
  if (( LEGACY_PUBLISHERS )) && [[ -n $APP_ID ]]; then
    find_own_repo
    if [[ -n $OWN_REPO && -n $(own_app_conf) ]]; then SELECTED+=(myrepo); fi
  fi
  if selected myrepo; then myrepo_prepare; fi
  if selected playstore; then
    BUILD_AAB=1
    need bundletool
    play_credentials || die "Configure key-playstore before building."
    play_request check "$REQUESTED_VERSION" > "$WORK/play.json" ||
      die "Google Play is not ready for this update. Check pmc publish playstore --status."
    remote_build_info "Google Play" "$(jq -r '.name // empty' "$WORK/play.json")" "$(jq -r '.code // empty' "$WORK/play.json")"
  fi
  if selected fdroid && [[ ! -s $WORK/fdroid.json ]]; then fdroid_prepare; fi
  prepare_code
  if [[ -n ${FDROID_SCRIPT:-} ]]; then fdroid_project n; fi
  if selected fdroid; then
    "$PMC_FDROID" check "$WORK" "$SET_CODE" || die "The F-Droid build recipe needs attention."
    fdroid_source_notes
  fi
  unset PMC_ANSWER_FILES
  if (( FDROID_SPLIT )); then
    fdroid_split_files
    # The normal project build supplies myrepo and Play with the base code.
    if selected myrepo || selected playstore; then build_for_stores release; fi
    APKS_FOR_GITHUB=("${FDROID_REFERENCES[@]}")
  else
    build_for_stores release
  fi
  if [[ -n $FDROID_GITHUB && $FDROID_SPLIT == 0 ]]; then
    "$PMC_FDROID" check "$WORK" "$VERSION_CODE" --apk "${FDROID_APK:-$RELEASE_APK}" ||
      die "Cannot use this APK as F-Droid's signed reference."
  fi
  if selected myrepo && [[ $MYREPO_FLOOR =~ ^[1-9][0-9]{0,9}$ ]] && (( ${MYREPO_CODE:-$SET_CODE} <= MYREPO_FLOOR )); then
    die "The ARM64 APK code must exceed $MYREPO_FLOOR for myrepo. Nothing uploaded."
  fi
  state_set appId "$APP_ID"
  state_set versionName "$VERSION_NAME"
  state_set versionCode "$VERSION_CODE"
  keep_code "$VERSION_NAME" "$VERSION_CODE"
  for f in "${SELECTED[@]}"; do
    case "$f" in
      github) github_send "${APKS_FOR_GITHUB[@]}" ;;
      myrepo) myrepo_send "$RELEASE_APK" ;;
      playstore) play_request publish "$PLAY_BUNDLE" \
        "$VERSION_NAME" "$VERSION_CODE" "$WORK/release.json" || die "Play submission failed. Check pmc publish --status." ;;
      fdroid) fdroid_send "$RELEASE_APK" ;;
    esac
  done
  if (( LEGACY_PUBLISHERS )); then project_publishers; fi
  ok "Published $VERSION_NAME ($VERSION_CODE) to ${SELECTED[*]}."
}

# Keep build-publish's extra project hooks separate from explicit store
# selection. In particular, never call the F-Droid adapter a second time.
project_publishers() {
  local script count=0
  while IFS= read -r script; do
    if [[ -z $script || ${script##*/} == publish-apk-fdroid* ]] || is_repo_script "$script"; then continue; fi
    publish_script "$script" PMC_ANSWER_VERSION="$VERSION_NAME" PMC_ANSWER_TAG="$RELEASE_TAG" \
      PMC_ANSWER_FILES="$(printf '%s\n' "${BUILT_FILES[@]}")"
    count=$((count + 1))
  done < <(publish_scripts apk)
  if (( ! count )) && [[ $BUILD_PUBLISH == test && -z $TEST_SCRIPT ]]; then
    die "No configured destination for this test build of $APP_LABEL."
  fi
}

# Bind an optional public fingerprint to the project that declared it. Never
# take an exception to the debug certificate check from the environment.
load_test_certificate() {
  local script="$1" app="${2:-}" line declared
  [[ -f $script ]] || return 0
  line="$(sed -n '/^# PMC_TEST_CERT_SHA256\b/p' "$script")"
  [[ -n $line ]] || return 0
  [[ $line =~ ^#\ PMC_TEST_CERT_SHA256=([a-fA-F0-9]{64})$ ]] ||
    die "Expected one # PMC_TEST_CERT_SHA256=<64 hex digits> in $script."
  TEST_CERT_SHA256="${BASH_REMATCH[1],,}"
  if [[ -z $app ]]; then app="$(known_application)"; fi
  declared="$(sed -n 's/^# PMC_APP_ID=//p' "$script")"
  [[ -n $app && $declared == "$app" ]] ||
    die "PMC_TEST_CERT_SHA256 requires a matching # PMC_APP_ID=$app in $script."
  remote_build_info "the project's test certificate" "" "" "$TEST_CERT_SHA256"
}

cmd_test() {
  local script
  (( ! $# && ! ${#PASS_ARGS[@]} )) || die "Usage: pmc test [build options]"
  [[ -z $KIND || $KIND == apk ]] || die "pmc test publishes an Android test APK."
  KIND=apk
  BUILD_PUBLISH="test"
  BUILD_AAB=0
  enter_branch
  android_lock
  script="$(find_script build apk test)"
  test_package_settings "$script"
  if [[ -z $script ]]; then
    open_project
    pick_app
  fi
  RELEASE_APP="$(known_application)"
  if [[ -z $RELEASE_APP ]] && (( ! LEGACY_PUBLISHERS )); then
    RELEASE_APP="$(answer APP_ID "Application ID before .test")"
    valid_app_id "$RELEASE_APP" || die "Invalid application ID."
  fi
  PUB_STATE=none
  load_test_certificate "$script" "$RELEASE_APP"
  APP_ID="${RELEASE_APP:+$RELEASE_APP.test}"
  find_test_repo
  if (( ! LEGACY_PUBLISHERS )) && [[ -z $TEST_SCRIPT ]]; then
    missing "test repository (PMC_FDROID_TEST_REPO) and publish-apk-test.sh for ${APP_ID:-this app}"
  fi
  # The shared publisher runs in a different project. Resolve the app's
  # origin here, before changing directories or starting the build.
  if [[ -n $TEST_SCRIPT ]] && grep -qxF '# PMC_TEST_ROADMAP=1' "$TEST_SCRIPT"; then
    find_github_repo
    [[ $GH_REPO =~ ^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$ ]] ||
      missing "GitHub origin for the test roadmap in $BRANCH_DIR"
    export PMC_ANSWER_ROADMAP_REPO="$GH_REPO"
  fi
  if [[ -n $TEST_SCRIPT ]] && grep -qxF '# PMC_CHECK_REPO=1' "$TEST_SCRIPT"; then
    run_script -q "$TEST_SCRIPT" PMC_ANSWER_CHECK=y PMC_ANSWER_TEST_ID="$APP_ID" PMC_TEST_SNAPSHOT="$WORK/test.json" ||
      die "Check the test repository settings above before building."
  fi
  if [[ -s $WORK/test.json ]] || repo_index test; then
    export PMC_TEST_INDEX="$WORK/test.json"
  else
    caution "Test index unavailable. Checking local builds and test repository files."
  fi
  export PMC_TEST_APP="$RELEASE_APP"
  unset PMC_ANSWER_FILES
  build_for_stores test
  RELEASE_TAG="v$VERSION_NAME"
  NOTES="$WORK/test.md"
  commit_notes "$(last_release_tag "$RELEASE_TAG")" HEAD > "$NOTES"
  if (( LEGACY_PUBLISHERS )); then TEST_LOOKED=0; find_test_repo; fi
  if [[ -n $TEST_SCRIPT ]]; then
    [[ $(repo_script test) == "$TEST_SCRIPT" ]] || die "No test publisher for $APP_ID."
    test_repo_step "$RELEASE_APK"
  fi
  if (( LEGACY_PUBLISHERS )); then project_publishers; fi
  state_set testName "$VERSION_NAME"
  state_set testCode "$VERSION_CODE"
}


# Restrict APK tasks at configuration time. Merely throwing other APKs away
# would still compile them. Bundle tasks run separately, without this script.
arm64_init_script() {
  local file="$WORK/pmc-arm64.gradle"
  cat > "$file" <<'GRADLE'
gradle.beforeProject { project ->
    project.pluginManager.withPlugin("com.android.application") {
        project.extensions.getByName("androidComponents").finalizeDsl { android ->
            def abi = android.splits.abi
            if (abi.enable) {
                abi.reset()
                abi.include("arm64-v8a")
                abi.universalApk = false
            } else {
                android.defaultConfig.ndk.abiFilters.clear()
                android.defaultConfig.ndk.abiFilters.add("arm64-v8a")
                android.productFlavors.each { it.ndk.abiFilters.clear() }
            }
        }
    }
}
GRADLE
  printf '%s\n' "$file"
}

# Read this before checking the cache or choosing a number. A script's own
# exports only reach the child process, after both decisions have been made.
test_package_settings() {
  local version coming="${PMC_ANSWER_COMING:-}"
  [[ -f $1 ]] && grep -qxF '# PMC_TEST_PER_VERSION=1' "$1" || return 0
  export PMC_TEST_PER_VERSION=1
  version="$(branch_version)"
  [[ -n $version ]] || return 0
  if [[ $coming =~ ^[0-9]+\.[0-9]+$ ]]; then coming+=".0"; fi
  [[ -z $coming || $coming == "$version" ]] ||
    die "The checked-out branch needs a $version test. Check PMC_ANSWER_COMING."
  [[ -z ${PMC_ANSWER_VERSION:-} || ${PMC_ANSWER_VERSION%-test.*} == "$version" ]] ||
    die "The checked-out branch needs a $version test. Check PMC_ANSWER_VERSION."
  export PMC_ANSWER_COMING="$version"
}

matches_test_id() {
  [[ $3 == "$1.test.v${2//./_}" || ( ${PMC_TEST_PER_VERSION:-0} != 1 && $3 == "$1.test" ) ]]
}

test_app_id() {
  local base="${PMC_TEST_APP:-}" coming="$1" id index="${PMC_TEST_INDEX:-}"
  if [[ -z $base ]]; then base="$(known_application)"; fi
  id="$base.test.v${coming//./_}"
  if [[ ${PMC_TEST_PER_VERSION:-0} == 1 ]] ||
    { [[ -s $index ]] && jq -e --arg id "$id" '.packages[$id] != null' "$index" >/dev/null; } ||
    compgen -G "$PMC_FDROID_TEST_REPO/repo/$base.test.v*_*_*_*.apk" >/dev/null ||
    compgen -G "$PMC_FDROID_TEST_REPO/cache/withdrawn/$base.test.v*_*_*_*.apk" >/dev/null; then
    printf '%s\n' "$id"
  else
    printf '%s\n' "$base.test"
  fi
}

# On a non-version branch a second build machine may know neither the
# upcoming version nor the tests already published from another checkout.
published_test_version() {
  local base="${PMC_TEST_APP:-}" index="${PMC_TEST_INDEX:-}"
  [[ -n $base && -s $index ]] || return 0
  jq -r --arg app "$base.test" '
    .packages | to_entries[] | select(.key == $app or (.key | startswith($app+".v"))) |
    .value[].versionName | strings | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+-test\\.[1-9][0-9]?$")) |
    split("-test.")[0]' "$index" | sort -V | tail -1
}

highest_test_code() {
  local f code high coming="$1" last id index="${PMC_TEST_INDEX:-}"
  high="$(state_get testCode)"
  high="${high:-0}"
  id="$(test_app_id "$coming")"
  if [[ $id == *.test.v* ]]; then
    last="$(state_get testName)"
    if [[ ${last%-test.*} != "$coming" ]]; then high=0; fi
  fi
  if [[ -s $index ]]; then
    code="$(jq -r --arg id "$id" '[.packages[$id][]?.versionCode | tonumber] | max // 0' "$index")"
    if [[ $code =~ ^[0-9]{1,10}$ ]] && (( code > high )); then high="$code"; fi
  fi
  for f in "$PMC_FDROID_TEST_REPO/repo/$id"_*.apk "$PMC_FDROID_TEST_REPO/cache/withdrawn/$id"_*.apk; do
    [[ -f $f && ${f##*/} =~ ^${id//./\\.}_[1-9][0-9]*\.apk$ ]] || continue
    code="${f##*_}"
    code="${code%.apk}"
    if [[ $code =~ ^[0-9]{1,10}$ ]] && (( code > high )); then high="$code"; fi
  done
  # Testers may still have a withdrawn build or one made on a different
  # branch. Keep the next number above the project's archived APKs too.
  for f in "$(default_output_dir)"/*-v"$coming"-test.*.apk "$(default_output_dir)"/*-"$coming"-test.*-SHA256SUMS.txt; do
    [[ -f $f ]] || continue
    if [[ ${f##*-test.} =~ ^([1-9][0-9]?)([-.]) ]]; then
      code="$(test_code "$coming" "${BASH_REMATCH[1]}")"
      if (( code > high )); then high="$code"; fi
    fi
  done
  echo "$high"
}

test_key_info() {
  local id cert index="${PMC_TEST_INDEX:-}"
  # Test packages can have their own keys. Never use a production signing
  # identity as proof of a test build's identity.
  # pmc test already passed the project's pinned test certificate to its
  # builder. A standalone build looks it up here before selecting a key.
  if [[ $BUILD_PUBLISH != test ]]; then
    PUB_STATE=none PUB_SHA="" PUB_TAG=""
    load_test_certificate "$(find_script build apk test)"
  fi
  [[ -s $index ]] || return 0
  id="$(test_app_id "${SET_NAME%-test.*}")"
  cert="$(jq -r --arg id "$id" '.packages[$id] // [] | max_by(.versionCode | tonumber) | .signer // empty' "$index")"
  if [[ -n $cert ]]; then remote_build_info "test repository ($id)" "" "" "$cert"; fi
}

