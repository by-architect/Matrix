# ollama — runs AI language models on this machine, for AnythingLLM.
#
# How it works:
#   1. Runs NixOS's own Ollama service on port 8005 (on the GPU when the host
#      sets services.ollama.package = pkgs.ollama-cuda; that also needs the
#      NVIDIA driver: modules/system/hardware/nvidia.nix).
#   2. Downloads the models in services.ollama.loadModels when it starts,
#      and removes any other model, so the list there is the whole truth.
#   3. Listens on every network card, because AnythingLLM runs in Docker and
#      reaches it through the docker0 bridge — but the firewall opens the
#      port on docker0 only. The tailnet is already trusted; the home LAN
#      stays closed.
#
# Use it:      import it in a host: imports = [ …/modules/server/ollama ];
{ config, pkgs, lib, ... }:

let
  cfg = config.services.ollama;
in
{
  imports = [ ../common.nix ];   # the shared AppData/server folder
  options.services.ollama = {
    maxLoadedModels = lib.mkOption {
      type = lib.types.int;
      default = 1;
      description = ''
        How many models may sit in memory at once.

        One keeps a small GPU from running out of memory; a second request
        for another model waits for the first to unload.
      '';
    };

    parallel = lib.mkOption {
      type = lib.types.int;
      default = 1;
      description = "How many requests one model answers at the same time.";
    };

    openOnDocker = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Open the port on the docker0 bridge, so containers can reach it.

        Needed by AnythingLLM, which runs in Docker.
      '';
    };
  };

  config = {
    services.ollama = {
      enable = true;
      # Every network card: from inside a container, 127.0.0.1 is the
      # container itself, so AnythingLLM has to come in over docker0.
      host = "0.0.0.0";
      port = lib.mkDefault 8005;
      syncModels = true;
      environmentVariables = {
        OLLAMA_MAX_LOADED_MODELS = toString cfg.maxLoadedModels;
        OLLAMA_NUM_PARALLEL = toString cfg.parallel;
      };
    };

    networking.firewall.interfaces."docker0".allowedTCPPorts =
      lib.optionals cfg.openOnDocker [ cfg.port ];
  };
}
