# obtainium — apps from their developers' own releases (GitHub, GitLab, Codeberg, Forgejo), as Obtainium gets them:
# android.packages.obtainium.
#
# Imported by every app module that installs that way (modules/android/apps). Their updates install by themselves.
{ ... }:
{
  android.settings.repo.obtainium.autoupdatePackages = true;   # install updates by themselves (every 6 hours, on Wi-Fi)
}
