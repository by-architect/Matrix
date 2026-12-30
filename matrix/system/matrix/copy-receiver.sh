# shellcheck shell=bash
# Run on one host only. Keep the clipboard owner's background process
# from holding the SSH channel open after it has taken the input.
receive() {
  # An SSH peer can have the same forwarding commands on PATH. Only
  # announce readiness for a real clipboard, never another matrix-copy.
  local tool
  local -a tools
  mapfile -t tools < <(type -aP "$1")
  for tool in "${tools[@]}"; do
    [[ -e ${tool%/*}/.matrix-copy ]] && continue
    printf '+'
    # Take the input once, even if the chosen clipboard later fails.
    # shellcheck disable=SC2093
    exec timeout -k 1s 8s "$tool" "${@:2}" >/dev/null 2>&1
  done
  return 1
}

# SSH logins often have no display variables. Read only the desktop
# settings from the user's service manager, without evaluating shell text.
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$UID}"
if [[ -z ${WAYLAND_DISPLAY:-} && -z ${DISPLAY:-} ]]; then
  while IFS='=' read -r key value; do
    case "$key" in
      WAYLAND_DISPLAY|DISPLAY|XAUTHORITY) export "$key=$value" ;;
    esac
  done < <(systemctl --user show-environment </dev/null 2>/dev/null)
fi

# A tmux pane can still name a socket from a previous login.
wayland_args=()
if [[ -n ${1:-} ]]; then wayland_args=(--type "$1"); fi
display="${WAYLAND_DISPLAY:-}"
[[ $display == /* ]] || display="$XDG_RUNTIME_DIR/$display"
if [[ -S $display ]]; then
  receive wl-copy "${wayland_args[@]}"
else
  for socket in "$XDG_RUNTIME_DIR"/wayland-*; do
    [[ -S $socket && ${socket##*/} =~ ^wayland-[0-9]+$ ]] || continue
    export WAYLAND_DISPLAY="${socket##*/}"
    receive wl-copy "${wayland_args[@]}"
  done
fi

# Ignore X11 forwarding to a different machine.
if [[ ${DISPLAY:-} == :* ]]; then
  receive xclip -selection clipboard -in
  receive xsel --clipboard --input
fi
receive termux-clipboard-set
exit 1
