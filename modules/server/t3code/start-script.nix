# start-script — what the t3 sandbox runs: T3 Code's server, with its settings in place.
#
# Runs inside the sandbox as its user. Merges the settings this module insists on into T3's
# own settings.json (everything else in it stays as the apps left it), then becomes `t3 serve`
# on the sandbox's loopback, where the forward reaches it. default.nix sets `port` and
# `wanted` (the settings file) before this text.
# Inside this Nix string, '' is written ''' and ${ is written ''${.
{ ... }:

''
  : "''${T3CODE_HOME:?}" "''${CLAUDE_CONFIG_DIR:?}" "''${CODEX_HOME:?}"
  mkdir -p "$T3CODE_HOME/userdata" "$CLAUDE_CONFIG_DIR" "$CODEX_HOME"

  settings="$T3CODE_HOME/userdata/settings.json"
  if ! jq -e 'type == "object"' "$settings" >/dev/null 2>&1; then
    echo '{}' >"$settings"
  fi
  jq --slurpfile wanted "$wanted" '. * $wanted[0]' "$settings" >"$settings.new"
  mv "$settings.new" "$settings"

  exec t3 serve --host 127.0.0.1 --port "$port"
''
