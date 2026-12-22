# signal — Signal: the messenger.
#
# Installs it from guardianproject (modules/android/repos/guardianproject.nix, imported here) and keeps it up to date; and sets it up as below.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/guardianproject.nix ];

  android.packages.guardianproject = with pkgs.guardianproject; [
    org.thoughtcrime.securesms   # Signal
  ];

  android.apps."org.thoughtcrime.securesms".battery = "unrestricted";   # gets messages in the background

  # Not in Seraph's backups, even on a phone that backs up every app: Signal's database is locked with a key in
  # the phone's keystore, which a reinstall loses, so a copy of its data could not be opened. Signal makes its
  # own backups for that (Settings › Chats › Chat backups), with a passphrase of their own.
  android.apps."org.thoughtcrime.securesms".backup = false;
}
