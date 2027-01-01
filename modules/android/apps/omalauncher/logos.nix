# Omalauncher with Kvaesitso as a fallback and an inactive clock example.
# Use it: imports = [ ../../modules/android/apps/omalauncher/logos.nix ];
{ lib, ... }:
{
  imports = [ ./. ../kvaesitso ];

  android.apps."de.mm20.launcher2.release".defaultFor = lib.mkForce [ ];

  # Stage the source in Nixup without selecting a layout.
  programs.omalauncher.files."widgets/logos.owl" = ''
    face "logos" {
      meta { owl: 10 }

      source now = clock every 1m

      Text {
        text: fmtTime(now, "HH:mm")
        style: huge
      }
    }
  '';
}
