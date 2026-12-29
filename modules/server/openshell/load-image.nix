# One lock in /run, independent of the system generation and Docker client.
{ pkgs, docker ? pkgs.docker }:
let
  lock = "/run/matrix-docker.lock";
  loader = pkgs.writeShellApplication {
    name = "matrix-load-image";
    runtimeInputs = [ docker ];
    text = ''
      exec ${pkgs.python3}/bin/python3 -I ${./load_image.py} ${lock} "$@"
    '';
  };
  command = pkgs.lib.getExe loader;
  # streamLayeredImage's configuration references the store paths in every
  # layer. Estimate the archive size without materialising it a second time.
  size = image: "${pkgs.closureInfo { rootPaths = [ image.conf ]; }}/total-nar-size";
in {
  inherit lock command size;
  stream = image: "${command} ${image.imageName}:${image.imageTag} --stream ${image} --size ${size image}";
  archive = image: "${command} ${image.ref} --archive ${image.file}";
  # Leave room for the loader's own deadline and for sandbox setup.
  serviceConfig = {
    Type = "oneshot";
    Restart = "no";
    TimeoutStartSec = "30min";
    TimeoutStopSec = "30s";
    KillMode = "control-group";
  };
}
