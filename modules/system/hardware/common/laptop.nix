# laptop — hardware support for a laptop.
#
# Turns on firmware, Intel CPU microcode, graphics, sound (PipeWire),
# Bluetooth, the touchpad, battery info, power profiles and backlight control.
#
# Use it:      import it in a host: imports = [ …/modules/system/hardware/common/laptop.nix ];
{ config, pkgs, lib, ... }:

{
  config = {
    # Graphics drivers, plus the 32-bit ones Steam and Wine need.
    hardware.graphics = {
      enable = true;
      enable32Bit = true;
    };

    # Essential laptop hardware support
    hardware = {
      # Enable all firmware (important for WiFi, Bluetooth, etc.)
      enableAllFirmware = true;

      # CPU microcode updates
      cpu.intel.updateMicrocode = true; # or cpu.amd.updateMicrocode

      # Battery and power management
      acpilight.enable = true; # For backlight control

    };

    # Modern audio stack (recommended over PulseAudio)
    services.pipewire = {
      enable = true;
      alsa.enable = true;
      alsa.support32Bit = true;
      pulse.enable = true;
      jack.enable = true;
    };

    # Power management
    services.thermald.enable = true; # Intel thermal management
    services.power-profiles-daemon.enable = true; # Or use TLP below
    # Note: PulseAudio is disabled by default when PipeWire is enabled

    # Alternatively, for more control use TLP instead of power-profiles-daemon
    # services.tlp = {
    #   enable = true;
    #   settings = {
    #     CPU_SCALING_GOVERNOR_ON_AC = "performance";
    #     CPU_SCALING_GOVERNOR_ON_BAT = "powersave";
    #   };
    # };

    # Laptop-specific services
    services.upower.enable = true; # Battery info for desktop environments

    # Function keys and special buttons
    services.acpid.enable = true; # ACPI event handling

    # Touchpad support
    services.libinput = {
      enable = true;
      touchpad = {
        naturalScrolling = true; # Optional
        tapping = true;
        disableWhileTyping = true;
      };
    };

    # Bluetooth
    hardware.bluetooth = {
      enable = true;
      powerOnBoot = true;
      settings = {
        General = {
          Enable = "Source,Sink,Media,Socket";
        };
      };
    };
    services.blueman.enable = true; # Bluetooth manager GUI

    # Backlight control for users
    # programs.light.enable = true; # Alternative to acpilight
  };
}
