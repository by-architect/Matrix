# Shared by interactive zsh and Bash. /proc/PID/environ only knows the
# environment at exec. Save exports at the prompt, after unlinking the file.
# Only the descriptor location goes into tmux, never the values.
_matrix_save_env() {
  # A final empty record distinguishes a complete snapshot from a rewrite.
  { command env -0 && printf "\0"; } >| "/proc/$$/fd/$_matrix_env_fd"
}

_matrix_copy_env() {
  local pane=${MATRIX_TMUX_FROM%:*} pid=${MATRIX_TMUX_FROM##*:} ref input entry key complete
  local -A copied
  unset MATRIX_TMUX_FROM
  [[ $pane =~ ^%[0-9]+$ && $pid =~ ^[0-9]+$ ]] || return 0
  ref=$(tmux show-options -pqv -t "$pane" @matrix-env 2>/dev/null)
  # Panes without a shell hook can still pass their launch environment.
  input="/proc/$pid/environ"
  if [[ $ref =~ ^[0-9]+/fd/[0-9]+$ &&
        $(readlink "/proc/$ref" 2>/dev/null) == */matrix-pane.*" (deleted)" ]]; then
    input="/proc/$ref"
  fi
  [[ -r $input ]] || return 0

  # Leave the new terminal, shell and working directory assigned by tmux.
  for key in TMUX TMUX_PANE TERM TERM_PROGRAM TERM_PROGRAM_VERSION PWD OLDPWD SHLVL _ SHELL PROMPT_COMMAND MATRIX_TMUX_FROM; do
    copied[$key]=1
  done
  while IFS= read -r -d "" entry; do
    if [[ -z $entry ]]; then
      complete=1
      break
    fi
    key=${entry%%=*}
    [[ $key =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || continue
    [[ -z ${copied[$key]:-} ]] || continue
    copied[$key]=1
    typeset -gx "$entry"
  done < "$input"

  # Honor explicit unsets too, but only with a full shell snapshot.
  if [[ -n $complete ]]; then
    while IFS= read -r -d "" entry; do
      key=${entry%%=*}
      [[ $key =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || continue
      [[ -n ${copied[$key]:-} ]] || unset "$key"
    done < <(command env -0)
  fi
}

_matrix_init_env() {
  local tmp
  [[ -n ${TMUX_PANE:-} && -z ${_matrix_env_fd:-} ]] || return 0
  tmp=$(mktemp "${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/matrix-pane.XXXXXXXX" 2>/dev/null) ||
    tmp=$(mktemp /tmp/matrix-pane.XXXXXXXX) || return
  exec {_matrix_env_fd}<>"$tmp"
  command unlink "$tmp" || return
  if [[ -n ${MATRIX_TMUX_FROM:-} ]]; then
    _matrix_copy_env
  fi
  _matrix_save_env
  tmux set-option -p -t "$TMUX_PANE" @matrix-env "$$/fd/$_matrix_env_fd"
  if [[ -n ${ZSH_VERSION:-} ]]; then
    autoload -Uz add-zsh-hook
    add-zsh-hook precmd _matrix_save_env
  else
    PROMPT_COMMAND=_matrix_save_env
  fi
}
_matrix_init_env
