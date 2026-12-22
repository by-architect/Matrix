# izzyondroid — IzzyOnDroid, the repository of apps built by their developers: its apps are pkgs.izzyondroid.
#
# Imported by every app module that installs from it (modules/android/apps), so a phone gets it with its first such
# app. Its apps update when asked: a notification tells about new versions, the Seraph app's Updates tab installs them.
{ ... }:
{
  android.repos.izzyondroid.url = "https://apt.izzysoft.de/fdroid/repo?fingerprint=3BF0D6ABFEAE2F401707B6D966BE743BF0EEE49C2561B9BA39073711F628937A";   # address?fingerprint=key
  android.settings.repo.izzyondroid.autoupdatePackages = true;   # true: install updates by themselves (every 6 hours, on Wi-Fi)
}
