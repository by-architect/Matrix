# setup-script — the shell script behind matrix-server-t3code.
#
# Makes sure the t3 sandbox runs: its image loaded into Docker, its volume there and the sandbox
# user's, and the sandbox itself, made once and made again only when what it was made from
# changes (a new image, port, limits or providers). The volume outlives that, so threads,
# projects and Claude Code's and Codex's history stay. A sandbox the gateway left in Error (a
# shutdown that stopped it halfway) is stopped and started again, or made again when that
# fails. Then it waits until T3 Code answers inside.
#
# default.nix puts the values it uses before it: gateway, state_dir, name, image_ref,
# image_stream, volume, port, cpu, memory, providers (an array), driver_config, recreate_key.
# Inside this Nix string, '' is written ''' and ${ is written ''${.
{ ... }:

''
  # root's openshell settings, the ones matrix-server-openshell-setup uses.
  export HOME="$state_dir"
  export XDG_CONFIG_HOME="$state_dir/.config"
  unset OPENSHELL_GATEWAY

  # The image, from the Nix store, never pulled.
  if ! docker image inspect "$image_ref" >/dev/null 2>&1; then
    echo "Loading $image_ref"
    "$image_stream" | docker load
  fi

  # The volume, labelled so OpenShell's admission lets the sandbox mount it, and owned by the
  # sandbox's user (1000), whose home it is part of.
  if ! docker volume inspect "$volume" >/dev/null 2>&1; then
    docker volume create \
      --label openshell.ai/sandbox-attachable=true \
      --label openshell.ai/sandbox-attachable-workspace=default \
      "$volume" >/dev/null
  fi
  docker run --rm --user 0 --network none --entrypoint /bin/sh -v "$volume:/data" "$image_ref" \
    -c 'chown 1000:1000 /data && chmod 0700 /data'

  phase() {
    openshell sandbox get "$name" -g "$gateway" -o json 2>/dev/null | jq -r '.phase // empty'
  }

  # wait_for <phases…>: up to 2 minutes, until the sandbox is in one of them ("" is gone).
  wait_for() {
    local _ current
    for _ in $(seq 1 60); do
      current="$(phase)"
      for wanted in "$@"; do
        [ "$current" = "$wanted" ] && return 0
      done
      sleep 2
    done
    return 1
  }

  remove_sandbox() {
    openshell sandbox delete "$name" -g "$gateway" </dev/null
    wait_for "" || true
  }

  make_sandbox() {
    local provider_args=()
    for provider in "''${providers[@]}"; do
      provider_args+=(--provider "$provider")
    done
    echo "Making the sandbox $name from $image_ref (providers: ''${providers[*]})"
    openshell sandbox create --name "$name" --from "$image_ref" --detach \
      --restart-policy always --no-auto-providers "''${provider_args[@]}" \
      --cpu "$cpu" --memory "$memory" --driver-config-json "$driver_config" \
      -g "$gateway" -- /bin/t3-start </dev/null
  }

  # Made again when what it was made from changed; its own files go, the volume's stay.
  mark="$state_dir/sandbox-$name.made-from"
  if [ -n "$(phase)" ] && [ "$(cat "$mark" 2>/dev/null || true)" != "$recreate_key" ]; then
    echo "Making the sandbox $name again (its image or settings changed)"
    remove_sandbox
  fi

  if [ -z "$(phase)" ]; then
    make_sandbox
  fi
  echo "$recreate_key" >"$mark"

  # A sandbox the gateway left stopped (or that ended) is started again. One in Error must be
  # stopped first (the gateway refuses to start it otherwise); when it still will not start, it
  # is made again from the same image, and the volume keeps its data.
  current="$(phase)"
  case "$current" in
    Stopped|Completed|Error)
      if [ "$current" = Error ]; then
        echo "Stopping the sandbox $name (Error), to start it again"
        openshell sandbox stop "$name" -g "$gateway" </dev/null || true
        wait_for Stopped Completed || true
      fi
      echo "Starting the sandbox $name ($(phase))"
      if ! openshell sandbox start "$name" -g "$gateway" </dev/null; then
        echo "The sandbox $name did not start ($(phase)); making it again"
        remove_sandbox
        make_sandbox
      fi
      ;;
  esac

  ready=0
  for _ in $(seq 1 90); do
    if [ "$(phase)" = Ready ] && openshell sandbox exec -n "$name" --no-tty --no-login-shell -g "$gateway" \
        -- curl -sf -o /dev/null "http://127.0.0.1:$port/.well-known/t3/environment" </dev/null 2>/dev/null; then
      ready=1
      break
    fi
    sleep 2
  done
  if [ "$ready" != 1 ]; then
    echo "T3 Code did not answer in the sandbox $name within 3 minutes (phase: $(phase))." >&2
    echo "Its output: openshell sandbox connect $name -g $gateway" >&2
    exit 1
  fi
  echo "T3 Code runs in the sandbox $name; pair a device with: matrix vault create-key t3"
''
