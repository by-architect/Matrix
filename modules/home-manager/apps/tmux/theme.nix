# Safe to source on a running server. Leave key bindings and hooks alone.
{ spinner }:
ui:
let
  windowFormat = " #{?#{P:#{E:@matrix-agent}},#{T:@agent-spinner} ,#{?@command_running,#{T:@command-spinner} ,}}"
    + "#{?@needs_attention,#[fg=${ui.warning}],#{?@project_match,#[fg=${ui.fg}],}}#I·#W ";
in
''
  set -g status-style bg='${ui.bgAlt}',fg='${ui.fg}'
  set -g status-left '#[fg=${ui.fg},bg=${ui.surface},bold] #S #[fg=${ui.surface},bg=${ui.bgAlt}]'
  set -g window-status-style fg='${ui.fgDim}',bg='${ui.bgAlt}'
  set -g window-status-current-style fg='${ui.fg}',bg='${ui.surfaceAlt}',bold
  set -g @agent-spinner '#[fg=${ui.claudeOrange}]${spinner "⠋" "⠙" "⠸" "⠴"}#[default]'
  set -g window-status-format '${windowFormat}'
  set -g window-status-current-format '${windowFormat}'
  set -g pane-border-style fg='${ui.border}'
  set -g pane-active-border-style fg='${ui.accent}',bold
  set -g window-style bg='${ui.inactivePane}'
  set -g message-style bg='${ui.surface}',fg='${ui.fg}'
  set -g clock-mode-colour '${ui.accent}'
  set -g status-right '#[fg=${ui.bgAlt},bg=${ui.accent},bold] #h #[fg=${ui.fgDim},bg=${ui.surfaceAlt},nobold] %H:%M #[fg=${ui.fg},bg=${ui.surface}] %d-%m-%Y '
''
