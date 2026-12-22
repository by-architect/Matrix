# nvidia — the closed NVIDIA driver, for a machine with an NVIDIA card.
#
# How it works:
#   1. Installs NVIDIA's own driver (needed for CUDA, e.g. Ollama on the GPU;
#      the open-source nouveau driver has no CUDA).
#   2. Tells the display server to use it.
#
# Use it:      import it in a host: imports = [ …/modules/system/hardware/nvidia.nix ];
{ config, lib, ... }:

{
  config = {
    hardware.nvidia = {
      modesetting.enable = true;
      # A desktop card has no hybrid-graphics power switching to manage.
      powerManagement.enable = false;
      # The GTX 1650 (Turing) predates full support in the open kernel module.
      open = false;
      nvidiaSettings = true;
      package = config.boot.kernelPackages.nvidiaPackages.stable;
    };

    services.xserver.videoDrivers = [ "nvidia" ];
  };
}
