# fdroid — f-droid.org, F-Droid's own repository: its apps are pkgs.fdroid.
#
# Imported by every app module that installs from it (modules/android/apps), so a phone gets it with its first such
# app. Its apps update when asked: a notification tells about new versions, the Seraph app's Updates tab installs them.
{ ... }:
{
  android.repos.fdroid = {
    url = "https://f-droid.org/repo";                           # address
    fingerprint = "43238d512c1e5eb2d6569f4a3afbf5523418b82e0a3ed1552770abb9a9c9ccab";   # its signing key (SHA-256)
  };
  android.settings.repo.fdroid.autoupdatePackages = true;   # true: install updates by themselves (every 6 hours, on Wi-Fi)
}
