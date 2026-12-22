# proton-mail — Proton Mail: Proton's encrypted email.
#
# Installs it from its GitHub releases (modules/android/repos/obtainium.nix, imported here), signed with the key of
# the copy that was on the phone, so it updates that copy in place; and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/obtainium.nix ];

  android.packages.obtainium = [
    {
      id = "ch.protonmail.android";           # package name
      url = "https://github.com/ProtonMail/android-mail";   # where its releases are
      apkFilter = "^ProtonMail-.*\\.apk$";       # which APK: its one APK
      signer = "DC:C9:43:9E:C1:A6:C6:A8:D0:20:3F:34:23:EE:42:BC:C8:B9:70:62:8E:53:CB:73:A0:39:3F:39:8D:D5:B8:53";   # its key: others refused
      prerelease = false;                         # true: pre-releases too
    }
  ];

  # Not in the backups: its mail stays on Proton's servers and comes back after a login, and what it keeps on the
  # phone is locked with the phone's keystore, which a reinstall loses.
  android.apps."ch.protonmail.android".backup = false;
}
