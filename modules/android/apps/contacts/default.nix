# contacts — the contacts app the phone came with (com.android.contacts), turned off: modules/android/apps/ma-contacts is the contacts app.
#
# Installs nothing: sets the app up as below where the phone has it (a phone without it is told, and skips it).
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  android.apps."com.android.contacts".enabled = false;   # off (disabled and hidden; its data kept)
}
