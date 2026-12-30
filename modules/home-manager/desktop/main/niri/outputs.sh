# shellcheck shell=bash
# Niri has no wildcard output or highest-resolution mode. Act only when a
# connector appears so later changes in Display Settings survive.
niri msg --json event-stream |
  jq --unbuffered -r -n '
    foreach (inputs | .WorkspacesChanged.workspaces? // empty | map(.output // empty) | unique) as $now
      ({seen: []}; {seen: $now, added: ($now - .seen)}; .added[])
  ' |
  while IFS= read -r output; do
    mode=$(niri msg --json outputs | jq -r --arg name "$output" '
      .[$name].modes // [] | max_by([.width * .height, .refresh_rate]) // empty |
      "\(.width)x\(.height)"
    ')
    if [[ -n $mode ]]; then
      niri msg output "$output" mode "$mode" || continue
    fi
    scale=$(jq -r --arg name "$output" 'if has($name) then empty else .["*"] // empty end' <<<"$SCALES")
    if [[ -n $scale ]]; then
      niri msg output "$output" scale "$scale" || continue
    fi
  done
