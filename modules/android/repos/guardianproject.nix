# guardianproject — the Guardian Project's repository (Signal, Tor Browser): its apps are pkgs.guardianproject.
#
# Imported by every app module that installs from it (modules/android/apps), so a phone gets it with its first such
# app. Its apps update when asked: a notification tells about new versions, the Seraph app's Updates tab installs them.
{ ... }:
{
  android.repos.guardianproject.url = "https://guardianproject.info/fdroid/repo?fingerprint=B7C2EEFD8DAC7806AF67DFCD92EB18126BC08312A7F2D6F3862E46013C7A6135";
  android.settings.repo.guardianproject.autoupdatePackages = true;   # true: install updates by themselves (every 6 hours, on Wi-Fi)
}
