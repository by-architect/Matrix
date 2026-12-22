# jtx-board — jtx Board: journals, notes and tasks (iCalendar), where services.caldav syncs the task lists (tasksApp).
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    at.techbee.jtx   # jtx Board
  ];
  android.apps."at.techbee.jtx".backup = true;
}
