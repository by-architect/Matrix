#!/usr/bin/env bash
# lint-scripts.sh — shellcheck a tool's script the way its build will, without
# building anything.
#
# How it works:
#   1. Reads each <name>-script.nix (and printer-helper-lib.nix) with
#      `nix-instantiate --eval`: they are plain functions that return text, so
#      this needs no nixpkgs and no nix daemon, and takes a fraction of a
#      second.
#   2. Puts them together the way printer-helper's mkApp does — the
#      `set -euo pipefail` header, stand-in colors and help spec, the shared
#      library, any --lib files, then the script — and runs `bash -n` and
#      shellcheck with mkApp's own exclusions.
#   3. The tool's preamble (the paths and lists its default.nix bakes in) is
#      not there, so "referenced but not assigned" (SC2154) and "possible
#      misspelling" of such a variable (SC2153) are left out. A real build is
#      still the final word; this is the quick check while editing.
#
#   scripts/lint-scripts.sh matrix/system/matrix/matrix-script.nix
#   scripts/lint-scripts.sh -e SC2016 matrix/system/matrix/matrix-script.nix
#   scripts/lint-scripts.sh --lib matrix/home/fct/lib-script.nix \
#       matrix/home/fct/cp-script.nix
#   scripts/lint-scripts.sh --keep <script.nix>   (print where the joined script is)
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() {
  sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
}

# mkApp's exclusions (matrix/helpers/printer-helper.nix), plus SC2154
# and SC2153: the preamble that assigns those variables is not part of this
# check.
excludes="SC2034,SC2329,SC2119,SC2120,SC2154,SC2153"
libs=()
scripts=()
keep=0

while [ $# -gt 0 ]; do
  case "$1" in
    -e | --exclude) excludes="$excludes,$2"; shift 2 ;;
    --lib) libs+=("$2"); shift 2 ;;
    --keep) keep=1; shift ;;
    -h | --help) usage; exit 0 ;;
    -*) echo "unknown option: $1" >&2; exit 2 ;;
    *) scripts+=("$1"); shift ;;
  esac
done
[ "${#scripts[@]}" -gt 0 ] || { usage >&2; exit 2; }

shellcheck_bin="$(command -v shellcheck 2>/dev/null || true)"
if [ -z "$shellcheck_bin" ]; then
  shellcheck_bin="$(find /nix/store -maxdepth 3 -path '*-shellcheck-*-bin/bin/shellcheck' 2>/dev/null | sort | tail -1 || true)"
fi
[ -n "$shellcheck_bin" ] || { echo "shellcheck not found (nix-shell -p shellcheck)" >&2; exit 2; }

# The text a <name>-script.nix (or a library) evaluates to. Every one of them
# is `{ ... }: ''…''` or takes only defaulted arguments.
nix_text() {
  local file
  file="$(realpath "$1")"
  nix-instantiate --eval --strict --json --store dummy:// \
    -E "let f = import $file; in if builtins.isFunction f then f { } else f" | jq -r .
}

work="$(mktemp -d)"
[ "$keep" = 1 ] || trap 'rm -rf "$work"' EXIT

status=0
for script in "${scripts[@]}"; do
  out="$work/$(basename "$script" .nix).sh"
  {
    printf '#!/usr/bin/env bash\nset -o errexit\nset -o nounset\nset -o pipefail\n'
    # Stand-ins for what mkApp generates: the help spec and the theme colors.
    printf 'MATRIX_HELP_SPEC="$(cat /dev/null)"\n'
    printf "C_RESET=\$'\\\\033[0m'\nC_BOLD=\$'\\\\033[1m'\nC_DIM=\$'\\\\033[2m'\n"
    for role in ACCENT SUCCESS ERROR WARNING MUTED INFO HEADING; do
      printf "C_%s=\$'\\\\033[36m'\n" "$role"
    done
    printf 'export C_RESET C_BOLD C_DIM C_ACCENT C_SUCCESS C_ERROR C_WARNING C_MUTED C_INFO C_HEADING\n'
    nix_text "$REPO/matrix/helpers/printer-helper-lib.nix"
    for lib in "${libs[@]}"; do nix_text "$lib"; done
    nix_text "$script"
  } > "$out"

  if ! bash -n "$out"; then
    echo "FAIL $script (bash -n)"
    status=1
    continue
  fi
  if "$shellcheck_bin" --shell=bash --exclude="$excludes" "$out"; then
    echo "ok $script"
  else
    echo "FAIL $script"
    status=1
  fi
  [ "$keep" = 1 ] && echo "   joined script: $out"
done
exit $status
