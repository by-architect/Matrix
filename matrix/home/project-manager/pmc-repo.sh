# Global repository commands. Resolve the user's selections against one index.
# The publisher checks that snapshot again under its lock before changing files.
repo_catalog() {
  local repo="$1" lang="${REPO_LANG:-en-US}"
  if ! repo_index "$repo"; then
    caution "$repo: no public or local index. Check the repository folder or its index URL (pmc repo -h)."
    return 1
  fi
  # Index text is displayed on the terminal. Keep control characters and
  # untrusted file names out of the menu and the publisher's selections.
  # shellcheck disable=SC2016
  jq -e --arg lang "$lang" '
    def plain: tostring | gsub("[[:cntrl:]]"; " ");
    def app_id: test("\\A[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z][A-Za-z0-9_]*)+\\z");
    def version($id):
      (.versionCode | tostring) as $code |
      if (($code | test("\\A[1-9][0-9]{0,9}\\z")) and (.packageName // $id) == $id and
          (.versionName | type == "string" and length > 0 and (test("[[:cntrl:]]") | not)) and
          (.apkName // ($id+"_"+$code+".apk")) == ($id+"_"+$code+".apk"))
      then {code:$code, name:.versionName, file:($id+"_"+$code+".apk"),
            size:(if (.size | type) == "number" then "  \((.size / 1048576 | round)) MB" else "" end)}
      else error("Invalid version for " + $id) end;
    (.apps // [] | INDEX(.packageName)) as $apps |
    [.packages | to_entries[] | .key as $id |
      if ($id | app_id | not) or (.value | type != "array") then error("Invalid package") else . end |
      select(.value | length > 0) |
      ($apps[$id] // {}) as $app |
      (($app.localized["en-US"] // {}) + ($app.localized[$lang] // {})) as $text |
      {id:$id, title:(($text.name // $app.name // $id) | plain),
       summary:(($text.summary // $app.summary // "") | plain),
       description:(($text.description // $app.description // "") | plain),
       notes:(($text.whatsNew // "") | plain),
       versions:(.value | map(version($id)) | sort_by(.code | tonumber) | reverse)} |
      if (.versions | unique_by(.code) | length) != (.versions | length) then error("Duplicate version code") else . end
    ] | sort_by(.id)' "$WORK/$repo.json" > "$WORK/catalog.json" || die "Invalid $repo index."
}

repo_list() {
  local repo="$1" id="${2:-}" source=published
  cmp -s "$WORK/$repo.remote" "$WORK/$repo.json" || source="local copy"
  printf '\n%s (%s)\n' "$repo" "$source"
  if [[ -n $id ]]; then
    jq -e --arg id "$id" 'any(.[]; .id == $id)' "$WORK/catalog.json" >/dev/null || die "No app $id in $repo."
  fi
  # shellcheck disable=SC2016
  jq -r --arg id "$id" '
    if length == 0 then "  No apps" else
      .[] | select($id == "" or .id == $id) |
      "  \(.title)  \(.id)",
      (if .summary != "" then "    " + .summary else empty end),
      (if $id != "" and .description != "" then "    " + .description else empty end),
      (if $id != "" and .notes != "" then "    Latest notes: " + .notes else empty end),
      (.versions[] | "    \(.name)  (code \(.code))\(.size)")
    end' "$WORK/catalog.json"
}

# A short test-N label is usable only when it identifies one version of the
# selected app. Older releases can have several APKs with one version name.
repo_select_version() {
  local repo="$1" id="$2" value="$3" match
  [[ -n $value ]] || die "Give a version name, Android code or test-N."
  # shellcheck disable=SC2016
  match="$(jq -r --arg v "$value" '
    .[] | select(.code == $v or .name == $v or
      (($v | test("^test-[1-9][0-9]*$")) and (.name | endswith("-test." + $v[5:])))) | .file' "$WORK/versions.json")"
  [[ -n $match ]] || die "No version $value for $id in $repo."
  [[ $match != *$'\n'* ]] || die "Several builds match $value. Give the Android code."
  printf '%s\n' "$match"
}

repo_change() {
  local repo="$1" action="$2" id="$3" manager="" f field="" value="" lang="" repo_pick="" selection
  local target=main root="$PMC_FDROID_REPO"
  local -a choices=() files=()
  shift 3
  if [[ $repo == test ]]; then target="test"; root="$PMC_FDROID_TEST_REPO"; fi
  if [[ -z $id ]]; then
    (( ASK )) || missing "application ID (pmc repo manage $repo lists the apps)"
    mapfile -t choices < <(jq -r '.[] | .id + "  " + .title' "$WORK/catalog.json")
    (( ${#choices[@]} )) || die "No apps in $repo."
    id="$(answer_choice APP_ID "Which app?" "${choices[@]}")"
    id="${id%% *}"
  fi
  valid_app_id "$id" || die "Invalid application ID."
  jq -e --arg id "$id" '.[] | select(.id == $id) | .versions' "$WORK/catalog.json" > "$WORK/versions.json" ||
    die "No app $id in $repo."
  if [[ $action == edit ]]; then
    if (( $# )); then field="$1"; shift
    else field="$(answer_choice FIELD "What to edit?" title summary description notes)"; fi
    case "$field" in
      title|summary|description) repo_pick="$id" ;;
      notes) ;;
      *) die "Choose title, summary, description or notes." ;;
    esac
  fi
  if [[ $action == remove || $field == notes ]]; then
    if (( ! $# )); then
      if (( ! ASK )); then
        [[ $action != remove ]] || missing "version name, Android code or all to remove the app"
        missing "version name or Android code for the notes"
      fi
      mapfile -t choices < <(jq -r '.[] | .code + "  " + .name' "$WORK/versions.json")
      if [[ $action == remove ]]; then choices+=("all  every version of $id"); fi
      selection="$(answer_choice VERSION "Which version?" "${choices[@]}")"
      set -- "${selection%% *}"
    fi
    if [[ $action == remove && $1 == all ]]; then
      (( $# == 1 )) || die "Use all alone to remove every version of $id."
      mapfile -t files < <(jq -r '.[].file' "$WORK/versions.json")
      shift
    else
      while (( $# )); do
        f="$(repo_select_version "$repo" "$id" "$1")"
        if ! in_list "$f" "${files[@]}"; then files+=("$f"); fi
        shift
        if [[ $field == notes ]]; then break; fi
      done
    fi
    repo_pick="${files[*]}"
  fi
  if [[ $action == edit ]]; then
    (( $# <= 1 )) || die "Quote the new $field as one argument."
    lang="${REPO_LANG:-en-US}"
    if (( $# )); then value="$1"; else value="$(answer TEXT "New $field ($lang)")"; fi
    [[ $value =~ [^[:space:]] ]] || die "Give nonempty text for $field."
    info "Edit $field ($lang) in $repo for $repo_pick"
    info "$value"
  else
    action=versions
    info "Remove from $repo: $repo_pick"
  fi
  [[ -d $root/repo ]] || die "Missing $root/repo. Run this on the machine with the synchronized repository."
  for f in "$PMC_PROJECTS_ROOT"/*/scripts/publish-fdroid-manage.sh; do
    [[ -f $f ]] || continue
    [[ -z $manager ]] || die "Several repository managers found. Check $PMC_PROJECTS_ROOT/*/scripts."
    manager="$f"
  done
  [[ -n $manager ]] || missing "publish-fdroid-manage.sh in a project's scripts/ folder"
  grep -qxF '# PMC_REPO_MANAGE=1' "$manager" || die "Update $manager for pmc repo."
  if (( ASK )) && ! answer_yes SURE "Apply this change and upload the updated repository?" n; then
    info "No changes made."
    return 0
  fi
  # Every choice is settled. Never inherit a build, upload or repository
  # selection from an unrelated invocation.
  local ASK=0
  run_script -q "$manager" PMC_FDROID_REPO="$PMC_FDROID_REPO" PMC_FDROID_TEST_REPO="$PMC_FDROID_TEST_REPO" \
    PMC_REPO_SNAPSHOT="$WORK/$repo.json" PMC_ANSWER_REPO="$target" \
    PMC_ANSWER_ACTION="$action" PMC_ANSWER_PICK="$repo_pick" PMC_ANSWER_FIELD="$field" \
    PMC_ANSWER_TEXT="$value" PMC_ANSWER_LOCALE="$lang" PMC_ANSWER_SURE=y PMC_ANSWER_UPLOAD=y \
    PMC_ANSWER_FILES="" PMC_ANSWER_CHECK=n PMC_BUILD_PUBLISH="" ||
    die "Could not finish the repository change. See the publisher's message above."
}

cmd_repo() {
  local action="${1:-}" repo="${2:-}" id="${3:-}" any_listed=0
  [[ -z $KIND && -z $KEY && -z $MODULE && -z $FLAVOR_OPT && -z $OUTPUT ]] ||
    die "pmc repo does not take build options."
  if (( ${#PASS_ARGS[@]} )); then
    [[ $action == edit && $# -ge 4 && ${#PASS_ARGS[@]} == 1 ]] || die "Use -- only before the new listing text."
    set -- "$@" "${PASS_ARGS[0]}"
  fi
  case "$action" in
    manage) (( $# <= 3 )) || die "Usage: pmc repo manage [test|myrepo] [app-id] [--ask]" ;;
    edit|remove) ;;
    "") help_output repo; return ;;
    *) die "Use pmc repo manage, edit or remove." ;;
  esac
  [[ -z $REPO_LANG || ( $action != remove && $REPO_LANG =~ ^[a-z]{2,3}(-[a-zA-Z0-9]{2,8})*$ ) ]] ||
    die "Use --lang en-US or another language tag with repo manage or edit."
  if [[ -z $repo && $action == manage && $ASK == 0 ]]; then
    for repo in test myrepo; do
      if repo_catalog "$repo"; then repo_list "$repo"; any_listed=1; fi
    done
    (( any_listed )) || die "No repository index available."
    return 0
  fi
  if [[ -z $repo ]]; then
    (( ASK )) || missing "repository and app. See pmc repo $action -h"
    repo="$(answer_choice REPO "Which repository?" test myrepo)"
  fi
  [[ $repo != main ]] || repo=myrepo
  in_list "$repo" test myrepo || die "Choose test or myrepo."
  if [[ $action != manage && -z $id && $ASK == 0 ]]; then missing "application ID (pmc repo manage $repo lists the apps)"; fi
  if [[ $action == remove && $# -lt 4 && $ASK == 0 ]]; then missing "version name, Android code or all to remove the app"; fi
  repo_catalog "$repo" || die "Cannot read the $repo index."
  if [[ $action == manage ]]; then
    repo_list "$repo" "$id"
    (( ASK )) || return 0
    action="$(answer_choice ACTION "What to do?" show edit remove)"
    [[ $action != show ]] || return 0
  fi
  repo_change "$repo" "$action" "$id" "${@:4}"
}
