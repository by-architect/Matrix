# messaging — the messaging app the phone came with (com.android.messaging): the default for SMS.
#
# Installs nothing: sets the app up as below where the phone has it (a phone without it is told, and skips it).
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  android.apps."com.android.messaging".defaultFor = [ "sms" ];   # the SMS app
  android.apps."com.android.messaging".backup = true;
}
