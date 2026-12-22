# cli-android — build Android apps on a machine with no screen (a server).
#
# How it works:
#   1. Installs adb, apksigner and a JDK; no emulator, no Android Studio
#      (ide-android is the desktop set).
#   2. Points ANDROID_HOME at ~/Opt/Android/Sdk, the same place as on the
#      laptop, so pmc and Gradle find it.
#   3. On every rebuild, makes that folder and accepts the SDK license in it.
#      With the license there, Gradle downloads the platforms, build tools
#      and NDK a project asks for by itself on its first build: nothing to
#      install by hand.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ ../../profiles/home/cli-android.nix ];
{ config, options, pkgs, lib, ... }:

let
  sdk = "${config.home.homeDirectory}/Opt/Android/Sdk";
  # The hash sdkmanager writes when you accept the Android SDK license; the
  # same on every machine (it is the license text's, not yours).
  sdkLicense = "24333f8a63b6825ea9c5514f83c2829b004d1fee";
in
{
  config = {
    home.packages = with pkgs; [
      android-tools # adb
      apksigner
      openjdk
    ];

    home.sessionVariables = {
      ANDROID_HOME = sdk;
      ANDROID_SDK_ROOT = sdk;
    };

    home.sessionPath = [ "${sdk}/platform-tools" ];

    # A real file, not a link into the store: the folder must stay writable
    # for Gradle's downloads.
    home.activation.androidSdkLicense = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      mkdir -p "${sdk}/licenses"
      if ! grep -qsx "${sdkLicense}" "${sdk}/licenses/android-sdk-license"; then
        printf '\n%s' "${sdkLicense}" >> "${sdk}/licenses/android-sdk-license"
      fi
    '';
  }
  # pmc builds with the tools this profile brings, so it comes with them
  # wherever pm is imported (matrix/home/project-manager).
  // lib.optionalAttrs (options ? services.project-manager.pmc.enable) {
    services.project-manager.pmc.enable = lib.mkDefault true;
  };
}
