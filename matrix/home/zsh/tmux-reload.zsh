# A private FIFO next to the tmux socket lets Alt+0 notify this shell without
# sending keystrokes. ZLE only reads it when we're back at an editable prompt.
if [[ -n $TMUX && -n $TMUX_PANE && -o interactive ]]; then
  _matrix_reload_zsh() {
    local _matrix_reloading=1 REPLY
    read -r -u "$_matrix_reload_fd" || return
    if [[ $REPLY == theme ]]; then
      _matrix_theme_prompt
    else
      source "${ZDOTDIR:-$HOME}/.zshrc"
    fi
    zle reset-prompt
  }

  if [[ -z ${_matrix_reload_fd:-} ]]; then
    _matrix_reload_pipe="${TMUX%,*}.zsh-$$"
    if command mkfifo -m 600 "$_matrix_reload_pipe"; then
      exec {_matrix_reload_fd}<>"$_matrix_reload_pipe"
      zle -N _matrix_reload_zsh
      zle -F -w "$_matrix_reload_fd" _matrix_reload_zsh
      _matrix_close_reload_pipe() {
        command unlink "$_matrix_reload_pipe"
      }
      autoload -Uz add-zsh-hook
      add-zsh-hook zshexit _matrix_close_reload_pipe
    fi
  fi
fi
