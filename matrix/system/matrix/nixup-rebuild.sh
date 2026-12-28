# shellcheck shell=bash
# The phone's release downloader cannot sign in to a private GitHub project.
# Only prepare the APK for an explicit Logos build. Pass all options to Nixup.
set -euo pipefail
flake=""
previous=""
for arg in "$@"; do
  case "$previous:$arg" in
    --flake:*) flake=$arg ;;
    *:--flake=*) flake=${arg#--flake=} ;;
  esac
  previous=$arg
done
case "${1:-}:$flake" in
  switch:*#logos | dry-activate:*#logos | build:*#logos) ;;
  *) exec "$NIXUP_REBUILD" "$@" ;;
esac

umask 077
repo=$(jq -er .repo "$DICIO_RELEASE")
tag=$(jq -er .tag "$DICIO_RELEASE")
asset=$(jq -er .asset "$DICIO_RELEASE")
hash=$(jq -er .sha256 "$DICIO_RELEASE")

download_apk() (
  # Scope the vault login to gh. A builder with its own gh login works too.
  vault=${MATRIX_VAULT_FILE:-/run/matrix-vault/vault.json}
  if [[ -z ${GH_TOKEN:-}${GITHUB_TOKEN:-} && -r $vault ]]; then
    if token=$(jq -er '((.items["config-accounts"] // .items["matrix-system-accounts"]).settings | fromjson | .gitItem) as $id
        | (.items["key-github"] // .items[$id]).key | strings | select(length > 0)' "$vault" 2>/dev/null); then
      export GH_TOKEN="$token"
    fi
  fi
  GH_PROMPT_DISABLED=1 gh release download "$tag" --repo "github.com/$repo" --pattern "$asset" --output "$1"
)

# builtins.path stores the release by hash. Reuse it until garbage collection.
if [[ -z ${DICIO_APK:-} ]]; then
  DICIO_APK=$(nix-store --print-fixed-path sha256 "$hash" "$asset")
  if [[ ! -f $DICIO_APK ]]; then
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    DICIO_APK="$work/$asset"
    if ! download_apk "$DICIO_APK"; then
      DICIO_APK="${PMC_PROJECTS_ROOT:-$HOME/Projects}/Matrix/builds/$asset"
      if [[ ! -f $DICIO_APK ]]; then
        echo "Cannot get $asset from $repo $tag. Check GitHub access or set DICIO_APK to the signed file." >&2
        exit 1
      fi
      echo "Using the local copy of $asset from Matrix/builds." >&2
    fi
  fi
fi
if [[ ! -f $DICIO_APK || $(sha256sum < "$DICIO_APK") != "$hash  -" ]]; then
  echo "Dicio does not match the signed $tag release. Stopping before contacting the phone." >&2
  exit 1
fi
export DICIO_APK
unset GH_TOKEN GITHUB_TOKEN
"$NIXUP_REBUILD" "$@"
