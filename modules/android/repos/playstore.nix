# playstore — Google Play, as Aurora Store reaches it: android.packages.playstore, by package name in quotes.
#
# Imported by every app module that installs from it (modules/android/apps). Downloads with the Google account the
# host file gives from the vault (android.playstore.account: its address, and android.playstore.tokenFile: its token
# itself), which each build puts on the phone readable by root alone, so no phone needs to sign in (the Nixup app's
# ⋮ → Google Play account is left unused).
{ ... }:
{
  android.settings.repo.playstore.autoupdatePackages = true;   # install updates by themselves (every 6 hours, on Wi-Fi)
}
