# byarchitect — ByArchitect's own repository (Dejavu, Operator): its apps are pkgs.byarchitect.
#
# Imported by every app module that installs from it (modules/android/apps), so a phone gets it with its first such
# app. Its apps update when asked: a notification tells about new versions, the Seraph app's Updates tab installs them.
{ ... }:
{
  android.repos.byarchitect.url = "https://fdroid.byarchitect.org/fdroid/repo?fingerprint=50941BDAC56B056A520ABFA3FC7DAAB789DEE5B83B295DA54A1961C7BC8A91C9";
  android.settings.repo.byarchitect.autoupdatePackages = true;   # true: install updates by themselves (every 6 hours, on Wi-Fi)
}
