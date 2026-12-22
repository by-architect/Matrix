# element-classic — Element Classic: the earlier Matrix chat app.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    im.vector.app   # Element Classic
  ];

  # Not in the backups: its database is locked with a key in the phone's keystore, which a reinstall loses, so a copy
  # of its data could not be opened; the messages come back from the server after a login (with the key backup).
  android.apps."im.vector.app".backup = false;
}
