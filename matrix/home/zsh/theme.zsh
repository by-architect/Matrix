# The default theme keeps the original oh-my-zsh prompt and Git indicators.
ZSH_AUTOSUGGEST_HIGHLIGHT_STYLE='fg=@ui.fgDim@'
RPROMPT=''
case '@prompt@' in
  strug)
    PROMPT=$_matrix_strug_prompt
    RPROMPT=$_matrix_strug_rprompt
    ;;
  compact)
    PROMPT='%F{@ui.accent@}%2~%f $(git_prompt_info)%(?.%F{@ui.success@}.%F{@ui.error@})❯%f '
    ;;
  minimal)
    PROMPT='%B%(?.%F{@ui.accent@}.%F{@ui.error@})❯%f%b '
    ;;
esac
