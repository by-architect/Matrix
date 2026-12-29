# Run after NixOS removes the previous container. Docker can leave its name
# in the network even after the container itself is gone.
{ config, pkgs, lib, serviceName, network ? "bridge" }:
let
  check = pkgs.writeShellApplication {
    name = "check-docker-network";
    runtimeInputs = [ config.virtualisation.docker.package pkgs.jq ];
    text = ''
      unset DOCKER_CONTEXT
      export DOCKER_HOST=unix:///run/docker.sock
      network=$1
      container=$2

      endpoint_owner() {
        docker network inspect "$network" | jq -r --arg name "$container" '
          .[0].Containers // {} | to_entries | map(select(.value.Name == $name)) |
          if length > 1 then error("Multiple endpoints named " + $name) else .[].key end'
      }
      owner=$(endpoint_owner)
      if [[ -z $owner ]]; then exit 0; fi

      # Include stopped containers. A renamed container can still own the
      # endpoint by ID. A failed lookup must stop the check.
      containers=$(docker container ls --all --no-trunc --format '{{.ID}} {{.Names}}')
      while read -r id name; do
        if [[ $id == "$owner" || $name == "$container" ]]; then
          echo "A container still owns the name or network entry for $container on $network." >&2
          exit 1
        fi
      done <<< "$containers"

      echo "Removing the leftover $container endpoint from Docker network $network."
      if ! docker network disconnect --force "$network" "$container"; then
        # Docker may have finished cleanup between inspection and disconnect.
        owner=$(endpoint_owner)
        [[ -z $owner ]]
      fi
    '';
  };
in
lib.mkAfter [ "${lib.getExe check} ${lib.escapeShellArgs [ network serviceName ]}" ]
