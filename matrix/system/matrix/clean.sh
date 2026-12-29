# Included in the fixed-argument system job. Never start an idle Docker
# daemon via its socket or follow the caller's remote Docker context.
# shellcheck shell=bash
docker_running() {
  unset DOCKER_CONTEXT DOCKER_CONFIG BUILDKIT_HOST
  export DOCKER_HOST=unix:///run/docker.sock BUILDX_BUILDER=default
  if command -v docker >/dev/null && systemctl is-active --quiet docker.service; then
    return 0
  fi
  echo "Skipping Docker (not installed or inactive)."
  return 1
}

preview_images() {
  local used id details
  local -a filters=()
  if [[ $1 != clean-preview-deep ]]; then filters=(--filter dangling=true); fi
  # Compare full IDs. Multiple tags can refer to one image, and stopped
  # containers protect their images too. Docker rechecks at prune time.
  used="$(docker container ls --all --quiet | xargs -r docker container inspect --format '{{.Image}}')" || return
  docker image ls --no-trunc "${filters[@]}" --format '{{.ID}} {{.Repository}}:{{.Tag}} {{.Size}}' |
    while read -r id details; do
      if [[ $'\n'$used$'\n' != *$'\n'"$id"$'\n'* ]]; then
        printf '  %s  %s\n' "$details" "$id"
      fi
    done
}

preview_cache() {
  # Buildx 0.38 accepts an "until" filter for du but ignores that duration.
  # Use Docker's UTC timestamps and exclude records that require prune --all.
  local cutoff id size busy shared kind last
  cutoff="$(date -u -d '168 hours ago' '+%F %T')" || return
  TZ=UTC docker system df --verbose --format \
    '{{range .BuildCache}}{{.ID}}|{{.Size}}|{{.InUse}}|{{.Shared}}|{{.CacheType}}|{{or .LastUsedAt .CreatedAt}}{{println}}{{end}}' |
    while IFS='|' read -r id size busy shared kind last; do
      if [[ $busy == false && $shared == false && $kind != internal && $kind != frontend &&
            -n $last && $last < "$cutoff" ]]; then
        printf '  %s  %s  %s\n' "$id" "$size" "$last"
      fi
    done
}

case "$1" in
  clean-report)
    echo "System filesystem"
    df -h -- /
    echo "Nix store and temporary directories"
    du -shx -- /nix/store /tmp /var/tmp
    echo "System journal (active and archived)"
    journalctl --disk-usage
    if docker_running; then
      echo "Docker storage"
      docker system df
    fi
    exit 0
    ;;
  clean-preview | clean-preview-deep)
    echo "Dry run. No cleanup will be performed."
    if [[ $1 == clean-preview-deep ]]; then
      echo "Nix generations older than 30 days and currently unreachable store paths"
      nix-collect-garbage --dry-run --delete-older-than 30d
      echo "Archived journals over 14 days old or beyond the 1G limit"
      journalctl --disk-usage
    else
      echo "Unreachable Nix store paths (keeping all generations)"
      nix-collect-garbage --dry-run
    fi
    echo "Identical Nix store files would be deduplicated."
    echo "Temporary files eligible under systemd rules"
    systemd-tmpfiles --dry-run --clean
    if docker_running; then
      if [[ $1 == clean-preview-deep ]]; then
        echo "Unused Docker images, including tagged images"
      else
        echo "Dangling Docker images"
      fi
      preview_images "$1" || echo "Could not list unused Docker images." >&2
      echo "Docker build cache older than 7 days (only eligible records can be removed)"
      preview_cache || echo "Could not estimate old Docker build cache." >&2
    fi
    exit 0
    ;;
  clean | clean-deep | clean-docker) ;;
  *) exit 2 ;;
esac

# During a Matrix build only Docker's routine cleanup is allowed.
if [[ $1 == clean-deep ]]; then
  echo "Removing Nix generations older than 30 days and unreachable files."
  nix-collect-garbage --delete-older-than 30d
  echo "Removing archived journal files beyond 14 days or 1G."
  journalctl --vacuum-time=14d
  journalctl --vacuum-size=1G
elif [[ $1 == clean ]]; then
  echo "Collecting unreachable Nix files and keeping all generations."
  nix-collect-garbage
fi
if [[ $1 != clean-docker ]]; then
  echo "Deduplicating identical Nix store files."
  nix-store --optimise
  echo "Cleaning temporary files under systemd retention rules."
  systemd-tmpfiles --clean
fi
if docker_running; then
  if [[ $1 == clean-deep ]]; then
    echo "Removing all images unused by containers, including tagged and local Matrix images."
    docker image prune --all --force || echo "Docker image cleanup failed. Continuing." >&2
  else
    echo "Removing dangling Docker images."
    docker image prune --force || echo "Docker image cleanup failed. Continuing." >&2
  fi
  echo "Removing eligible Docker build cache older than 7 days."
  docker builder prune --force --filter until=168h || echo "Docker build cache cleanup failed. Continuing." >&2
fi
