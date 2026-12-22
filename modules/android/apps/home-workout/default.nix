# home-workout — Home Workout (homeworkout.homeworkouts.noequipment): exercises.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "homeworkout.homeworkouts.noequipment"   # Home Workout
  ];
  android.apps."homeworkout.homeworkouts.noequipment".backup = true;
}
