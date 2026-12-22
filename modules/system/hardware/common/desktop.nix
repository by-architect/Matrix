# desktop — hardware support for a desktop PC.
#
# Turns on firmware, Intel CPU microcode, graphics, sound (PipeWire),
# Bluetooth and a weekly SSD trim. Written for an Intel Core i5 (12th gen)
# with an NVMe disk.
#
# Use it:      import it in a host: imports = [ …/modules/system/hardware/common/desktop.nix ];
{ config, pkgs, lib, ... }:

{
  config = {
    hardware = {
      # Enable all firmware (WiFi, Bluetooth, GPU, etc.)
      enableAllFirmware = true;

      # CPU microcode updates
      cpu.intel.updateMicrocode = true;

      graphics = {
        enable = true;
        enable32Bit = true; # needed for Steam/Wine/32-bit CUDA apps
      };

      bluetooth = {
        enable = true;
        powerOnBoot = true;
        settings = {
          General = {
            Enable = "Source,Sink,Media,Socket";
          };
        };
      };
    };

    # Modern audio stack (recommended over PulseAudio)
    services.pipewire = {
      enable = true;
      alsa.enable = true;
      alsa.support32Bit = true;
      pulse.enable = true;
      jack.enable = true;
    };
    # Note: PulseAudio is disabled by default when PipeWire is enabled

    services.blueman.enable = true; # Bluetooth manager GUI

    # NVMe/SSD: enable periodic TRIM instead of continuous discard
    services.fstrim.enable = true;

    # No thermald/power-profiles-daemon/acpid/libinput/upower here — those are
    # laptop-specific (battery, touchpad, ACPI lid/button events); a desktop
    # has none of that hardware.
  };
}
