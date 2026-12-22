# bitwarden — Bitwarden: the password manager.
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
      id = "com.x8bit.bitwarden";             # package name
      url = "https://github.com/bitwarden/android";   # where its releases are
      apkFilter = "^com\\.x8bit\\.bitwarden\\.apk$"; # which APK: not the F-Droid build, not the Authenticator
      signer = "24:E0:6C:04:C2:08:04:8F:19:F1:C9:93:B4:DD:A4:43:0E:A8:B0:6D:B8:37:5E:A0:E3:7B:83:46:96:B9:AC:3A";   # its key: others refused
      prerelease = false;                         # true: pre-releases too
    }
  ];

  # Not in the backups: the vault comes back from Bitwarden after a login, and its copy on the phone is locked with
  # the phone's keystore, which a reinstall loses.
  android.apps."com.x8bit.bitwarden".backup = false;
}
