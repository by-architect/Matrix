# kde-connect — KDE Connect: the phone and the PCs together (notifications, files, SMS, the remote keyboard).
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
# F-Droid's builds are signed with another key than Google Play's, so they cannot update a copy from Google Play,
# and a build stops while the phone has one. To move it: let it be backed up (su -c nixup-backup now
# org.kde.kdeconnect_tp), uninstall it; the next build installs it from F-Droid and brings its data back from the
# backup, pairings included.
#
# Every permission and every special access is given: SMS to and from the PCs (Matrix gets the phone's texts from
# its own service, modules/android/services/sms-bridge), notifications, files, the remote keyboard and mouse, calls,
# and more. What the app does not ask for is told while building and left out.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    org.kde.kdeconnect_tp   # KDE Connect
  ];

  android.apps."org.kde.kdeconnect_tp" = {
    permissions = {
      camera = false;
      microphone = false;
      location = false;                        # the Wi-Fi network's name, for its trusted networks
      preciseLocation = false;
      contacts = true;                            # names for the numbers
      calendar = true;
      phone = true;                               # calls, and which SIM a message came on
      callLogs = true;
      sms = true;                                 # without it no SMS reaches the PCs or Matrix
      nearbyDevices = true;                       # its Bluetooth link
      physicalActivity = false;
      bodySensors = false;
      notifications = true;
      photosAndVideos = true;
      musicAndAudio = true;
      files = true;
      mediaLocation = true;
    };
    battery = "unrestricted";                     # keeps the link to the PCs up while the phone sleeps, so SMS arrive at once
    network = {
      backgroundData = true;
      unrestrictedData = true;
      wifi = true;
      mobile = true;
      vpn = true;                                 # the PCs over the tailnet
    };
    access = {
      displayOverOtherApps = false;
      modifySystemSettings = false;
      installUnknownApps = false;
      allFilesAccess = true;                      # sharing and browsing the phone's files from the PCs
      usageAccess = true;
      alarmsAndReminders = false;
      pictureInPicture = false;
      mediaManagement = false;
      fullScreenNotifications = true;
      turnScreenOn = false;
      wifiControl = true;
      restrictedSettings = false;
      notificationAccess = true;                  # sends notifications to the PCs
      accessibility = true;                       # the PCs' remote keyboard and mouse
    };
    pauseIfUnused = false;                        # never loses its permissions for being unused

    # Backed up as android.backup.defaults says: on logos its data (its pairings with the PCs), not its APK, which
    # F-Droid has.
    backup = true;
  };
}
