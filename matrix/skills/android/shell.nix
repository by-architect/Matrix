# Host-approved defaults for PM projects that select the Android skill.
{
  packages = [
    "aapt" "android-tools" "apksigner" "bundletool" "fdroidserver"
    "openjdk" "gradle" "kotlin" "flutter"
  ];
  environment = {
    ANDROID_HOME = "/sandbox/Opt/Android/Sdk";
    ANDROID_SDK_ROOT = "/sandbox/Opt/Android/Sdk";
  };
  paths = [ { source = "~/Opt"; target = "/sandbox/Opt"; mode = "rx"; } ];
  adb = true;
  builds = true;
}
