# shellcheck shell=bash
# Apply the highest resolution and fallback scale once per new connector.
# Later changes in display settings must survive the next output event.
umbriel subscribe outputs |
  jq --unbuffered -nr --argjson scales "$SCALES" '
    foreach (inputs | .data | map(select(.enabled))) as $outputs
      ({seen: []};
       {seen: ($outputs | map(.name)), added: (($outputs | map(.name)) - .seen)};
       .added[] as $name | $outputs[] | select(.name == $name) |
       ("output." + ($name | tojson)) as $key |
       (if ($scales | has($name)) then empty else
          ($scales["*"] // empty) as $scale | [$key + ".scale", $scale]
        end),
       (.modes | max_by([.width * .height, .refresh_mhz]) | select(. and (.current | not)) |
         [$key + ".mode", ("\(.width)x\(.height)" | tojson)]))
    | @tsv
  ' |
  while IFS=$'\t' read -r key value; do
    umbriel config set "$key" "$value" || continue
  done
