# check-script — the shell script behind matrix-server-cliproxyapi-check.
#
# Waits until CLIProxyAPI lists a model (free: it loaded a login) and, when
# something changed since the last check, asks that model a sum through it.
# default.nix sets these first:
#   base       http://127.0.0.1:<port>
#   key_file   the file with the key clients send (cliproxyapi.apiKey)
#   stamp      a hash of what is being checked: the program and the settings
{ ... }:

''
  checked="''${STATE_DIRECTORY:?}/checked"

  # One call to CLIProxyAPI. curl reads the key from its config on stdin, so
  # the key never shows in the process list.
  api() {
    local path="$1"
    shift
    printf 'header = "Authorization: Bearer %s"\n' "$(<"$key_file")" \
      | curl --silent --show-error --config - "$@" "$base$path"
  }

  # The model for the check, from a /v1/models answer: the newest Claude Haiku
  # (the cheapest), else any Claude model, else the newest GPT Luna (the
  # ChatGPT login's light one), else any GPT model; nothing when it lists none.
  pick_model() {
    jq -r '[.data[]?.id] as $ids
      | [$ids[] | select(startswith("claude-"))] as $claude
      | [$ids[] | select(startswith("gpt-") and (startswith("gpt-image") | not))] as $gpt
      | ([$claude[] | select(startswith("claude-haiku"))] | sort | last)
        // ($claude | first)
        // ([$gpt[] | select(endswith("-luna"))] | sort | last)
        // ($gpt | first)
        // empty' \
      <<<"$1" 2>/dev/null || true
  }

  # 1. It has just started, and loads its logins a moment after it answers:
  #    wait until it lists a model, up to a minute. Free, so on every start.
  models=""
  model=""
  deadline=$((SECONDS + 60))
  while [ "$SECONDS" -lt "$deadline" ]; do
    models=$(api /v1/models --max-time 5 2>/dev/null || true)
    model=$(pick_model "$models")
    [ -n "$model" ] && break
    sleep 1
  done
  if [ -z "$models" ]; then
    echo "CLIProxyAPI does not answer on $base (journalctl -u cliproxyapi)." >&2
    exit 1
  fi
  if [ -z "$model" ]; then
    echo "CLIProxyAPI lists no Claude or GPT model: it has no login. Add one by a browser login in its web panel" >&2
    echo "(http://<this machine>:<port>/management.html; journalctl -u cliproxyapi)." >&2
    echo "Its answer to /v1/models: $models" >&2
    exit 1
  fi

  # 2. The model itself only after a change: each check is a request on a subscription.
  if [ -f "$checked" ] && [ "$(<"$checked")" = "$stamp" ]; then
    echo "CLIProxyAPI has a login ($model); nothing changed since a model last answered through it."
    exit 0
  fi

  # 3. The sum, three tries ten seconds apart: one hiccup upstream must not fail a switch.
  request=$(jq -n --arg model "$model" '{
    model: $model,
    max_tokens: 64,
    messages: [{role: "user", content: "What is 6123+1234? Reply with the number only."}]
  }')
  reply=""
  for attempt in 1 2 3; do
    reply=$(api /v1/chat/completions --max-time 90 --header 'Content-Type: application/json' --data-binary "$request" || true)
    answer=$(jq -r '.choices[0].message.content // empty' <<<"$reply" 2>/dev/null || true)
    if [[ "$answer" == *7357* ]]; then
      printf '%s' "$stamp" > "$checked"
      echo "$model answered the check through CLIProxyAPI: $answer"
      exit 0
    fi
    [ "$attempt" = 3 ] || sleep 10
  done
  echo "$model did not answer the check through CLIProxyAPI (journalctl -u cliproxyapi)." >&2
  echo "Its last answer: $reply" >&2
  exit 1
''
