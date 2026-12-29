# shellcheck shell=bash
# Run on one host only. Keep the clipboard owner's background process
# from holding the SSH channel open after it has taken the input.
receive() {
  command -v "$1" >/dev/null || return 1
  printf '+'
  exec timeout -k 1s 8s "$@" >/dev/null 2>&1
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
display="${WAYLAND_DISPLAY:-}"
[[ $display == /* ]] || display="$XDG_RUNTIME_DIR/$display"
if [[ -S $display ]]; then
  receive wl-copy
else
  for socket in "$XDG_RUNTIME_DIR"/wayland-*; do
    [[ -S $socket && ${socket##*/} =~ ^wayland-[0-9]+$ ]] || continue
    export WAYLAND_DISPLAY="${socket##*/}"
    receive wl-copy
  done
fi

# Ignore X11 forwarding to a different machine.
if [[ ${DISPLAY:-} == :* ]]; then
  receive xclip -selection clipboard -in
  receive xsel --clipboard --input
fi
receive termux-clipboard-set
exit 1
