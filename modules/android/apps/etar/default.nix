# etar — the calendar the phone came with (LineageOS's Etar), turned off: modules/android/apps/calendula is the calendar.
#
# Installs nothing: sets the app up as below where the phone has it (a phone without it is told, and skips it).
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  android.apps."org.lineageos.etar".enabled = false;   # off (disabled and hidden; its data kept)
}
