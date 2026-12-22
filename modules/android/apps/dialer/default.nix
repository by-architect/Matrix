# dialer — the phone app the phone came with (com.android.dialer): the default for calls.
#
# Installs nothing: sets the app up as below where the phone has it (a phone without it is told, and skips it).
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  android.apps."com.android.dialer" = {
    backup = true;
    defaultFor = [ "dialer" ];                    # the phone app
    access.displayOverOtherApps = true;           # calls over other apps
  };
}
