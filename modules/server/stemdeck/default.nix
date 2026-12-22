# stemdeck — splits songs into vocals, drums, bass and more, in the browser.
#
# How it works:
#   1. Runs the StemDeck container (Demucs behind a web page). One track at a
#      time, on the CPU unless `useGpu` is on: a song takes minutes.
#   2. Finished jobs (the song and its stems) are kept in `dataPath`, the
#      ~170 MB of model files in `cachePath`.
#   3. Its mixer only works over HTTPS, so other devices need
#      `tailscaleServe` (HTTPS on port 10000 of the tailnet name).
#
# Use it:      import it in a host: imports = [ …/modules/server/stemdeck ];
{ config, pkgs, lib, ... }:
{
  imports = [ ../common.nix ];   # the shared AppData/server folder
  options.services.stemdeck = {
    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        The user StemDeck's folders belong to, who may also use docker without sudo: the machine's
        main user.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8011;
      description = "Host port stemdeck's web UI is published on.";
    };

    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/stemdeck";
      description = ''
        Folder for the library: each job's song and its stems.

        The part worth keeping, since separating again takes minutes. It grows
        forever unless jobTtlSeconds is set.
      '';
    };

    cachePath = lib.mkOption {
      type = lib.types.str;
      default = "/var/cache/stemdeck";
      description = ''
        Folder for the Demucs model files (about 170 MB).

        Kept apart from dataPath: losing it costs only one download, and the
        container can be recreated without downloading them again.
      '';
    };

    image = lib.mkOption {
      type = lib.types.str;
      default = "ghcr.io/stemdeckapp/stemdeck:0.17.2";
      description = ''
        Container image, pinned to a release.

        Not `edge` or `latest`: those change with every upstream merge, so a
        restart would upgrade it.
      '';
    };

    device = lib.mkOption {
      type = lib.types.enum [ "auto" "cpu" "cuda" "mps" ];
      default = "auto";
      description = ''
        Which processor Demucs runs on.

        "auto" uses the GPU when the container can see one (`useGpu`), else
        the CPU. On the CPU a track takes minutes, not seconds; that is
        expected.
      '';
    };

    model = lib.mkOption {
      type = lib.types.str;
      default = "htdemucs_6s";
      description = ''
        Demucs model.

        The default splits six ways (vocals, drums, bass, guitar, piano,
        other); the four-stem models put guitar and piano into "other".
      '';
    };

    maxDurationSec = lib.mkOption {
      type = lib.types.int;
      default = 1200;
      description = ''
        Longest track accepted, in seconds.

        Twenty minutes by default. Work grows with length, so this keeps the
        queue moving.
      '';
    };

    maxPendingJobs = lib.mkOption {
      type = lib.types.int;
      default = 3;
      description = ''
        How many jobs may wait before new ones are refused with a 503.

        One Demucs worker runs at a time, so this is the queue length, not
        how many run at once.
      '';
    };

    jobTtlSeconds = lib.mkOption {
      type = lib.types.int;
      default = 0;
      description = ''
        How long finished jobs stay on disk, in seconds.

        Zero keeps them forever, like a library. Stems are large, so a host
        that adds a lot and rarely looks back may want a limit.
      '';
    };

    useGpu = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Give the container the NVIDIA GPU.

        Also turns on the NVIDIA container toolkit, which Docker needs for
        `--runtime=nvidia`. Off by default because of GPU memory: Ollama
        already keeps a model on this host's 4 GB card and Demucs needs most
        of a card, so whichever asks second fails. Turn it on where the GPU is
        otherwise idle.
      '';
    };

    tailscaleServe = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Publish over HTTPS on the tailnet with `tailscale serve`.

        Needed to use it from any other device: stemdeck refuses plain HTTP
        from anywhere but this machine, because its mixer needs a secure page.
      '';
    };

    tailscaleServePort = lib.mkOption {
      type = lib.types.port;
      default = 10000;
      description = ''
        HTTPS port for `tailscale serve`.

        Must be 443, 8443 or 10000, the only ports Tailscale offers HTTPS on;
        here 443 is Synapse's and 8443 is ntfy's.
      '';
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Open `port` in the firewall.";
    };
  };

  config = {
    assertions = [
      {
        assertion =
          !config.services.stemdeck.tailscaleServe
          || builtins.elem config.services.stemdeck.tailscaleServePort [ 443 8443 10000 ];
        message = ''
          services.stemdeck.tailscaleServePort must be 443,
          8443 or 10000: those are the only ports tailscale terminates TLS
          on. Any other value is accepted by `tailscale serve` and then never
          reachable.
        '';
      }
    ];

    virtualisation.docker.enable = true;
    users.users.${config.services.stemdeck.user}.extraGroups = [ "docker" ];

    # Registers the `nvidia` Docker runtime. Adds one, rather than replacing
    # the default, so containers that do not ask for it are unaffected.
    hardware.nvidia-container-toolkit.enable =
      lib.mkIf config.services.stemdeck.useGpu true;

    # Owned by the host user rather than root: systemd-tmpfiles refuses to act
    # below a directory whose owner differs from its parent ("unsafe path
    # transition"), which silently breaks every app under the shared
    # Storage/Data/AppData/server parent. Docker does not care about host-side
    # ownership.
    systemd.tmpfiles.rules = [
      "d ${config.services.stemdeck.dataPath} 0777 ${config.services.stemdeck.user} users -"
      "d ${config.services.stemdeck.cachePath} 0777 ${config.services.stemdeck.user} users -"
    ];

    virtualisation.oci-containers = {
      backend = "docker";
      containers."matrix-server-stemdeck" = {
        image = config.services.stemdeck.image;
        ports = [ "${toString config.services.stemdeck.port}:8000" ];
        extraOptions =
          lib.optionals config.services.stemdeck.useGpu [ "--runtime=nvidia" ];
        volumes = [
          "${config.services.stemdeck.dataPath}:/app/jobs"
          "${config.services.stemdeck.cachePath}:/cache"
        ];
        environment = {
          # The library is the reason to run this at all; without it tracks
          # are cleaned up behind you.
          STEMDECK_PERSIST_LIBRARY = "1";
          STEMDECK_DEMUCS_DEVICE = config.services.stemdeck.device;
          STEMDECK_DEMUCS_MODEL = config.services.stemdeck.model;
          STEMDECK_MAX_DURATION_SEC = toString config.services.stemdeck.maxDurationSec;
          STEMDECK_MAX_PENDING_JOBS = toString config.services.stemdeck.maxPendingJobs;
          STEMDECK_JOB_TTL_SECONDS = toString config.services.stemdeck.jobTtlSeconds;
        } // lib.optionalAttrs config.services.stemdeck.useGpu {
          NVIDIA_VISIBLE_DEVICES = "all";
          NVIDIA_DRIVER_CAPABILITIES = "compute,utility";
        };
      };
    };

    systemd.services."matrix-server-stemdeck-tailscale-serve" =
      lib.mkIf config.services.stemdeck.tailscaleServe {
        description = "Serve stemdeck over HTTPS on the tailnet";
        after = [ "tailscaled.service" "docker-matrix-server-stemdeck.service" ];
        wants = [ "tailscaled.service" ];
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        # Idempotent; the certificate is fetched lazily on the first request,
        # so the very first load can take a few seconds. stemdeck reads
        # X-Forwarded-Proto, so this plain-http hop counts as secure.
        script = ''
          ${config.services.tailscale.package}/bin/tailscale serve --bg \
            --https=${toString config.services.stemdeck.tailscaleServePort} \
            http://127.0.0.1:${toString config.services.stemdeck.port}
        '';
      };

    networking.firewall.allowedTCPPorts =
      lib.optionals config.services.stemdeck.openFirewall [ config.services.stemdeck.port ];
  };
}
