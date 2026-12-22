# ide-android — Android and Flutter development setup.
#
# How it works:
#   1. Installs adb, scrcpy, a JDK and the libraries the Android emulator needs.
#   2. Points ANDROID_HOME and PATH at ~/Opt/Android/Sdk and ~/Opt/flutter.
#      The SDK itself is installed there by hand (for example by Android Studio).
#   3. On every rebuild, wraps the SDK's `emulator` so it finds those libraries
#      (the real one is kept as emulator.original).
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ ../../profiles/home/ide-android.nix ];
{ config, options, pkgs, lib, ... }:

let
  # Libraries needed by Android Emulator
  emulatorLibs = pkgs.lib.makeLibraryPath [
    pkgs.libglvnd
    pkgs.vulkan-loader
    pkgs.vulkan-validation-layers
    pkgs.libpulseaudio
    pkgs.stdenv.cc.cc.lib
    pkgs.libx11
    pkgs.libxext
    pkgs.libxrender
    pkgs.libxcb
    pkgs.libxcomposite
    pkgs.libxcursor
    pkgs.libxdamage
    pkgs.libxfixes
    pkgs.libxi
    pkgs.libxrandr
    pkgs.libxtst
    pkgs.libGL
    pkgs.glib
    pkgs.fontconfig
    pkgs.freetype
    pkgs.dbus
    pkgs.zlib
    pkgs.libpng
    pkgs.nss
    pkgs.nspr
    pkgs.expat
    pkgs.alsa-lib
    pkgs.libdrm
    pkgs.mesa
    pkgs.libxkbcommon
    pkgs.wayland
    pkgs.libxinerama
    pkgs.libxscrnsaver
    pkgs.libxmu
    pkgs.libxkbfile
    pkgs.libbsd
    pkgs.xcb-util-cursor
    pkgs.libxcb-wm
    pkgs.libxcb-image
    pkgs.libxcb-keysyms
    pkgs.libxcb-render-util
  ];

  # Wrapper script for Android Emulator
  emulatorWrapper = pkgs.writeShellScriptBin "android-emulator-wrapper" ''
    export LD_LIBRARY_PATH="${emulatorLibs}:$LD_LIBRARY_PATH"
    export QT_XKB_CONFIG_ROOT="${pkgs.xkeyboard_config}/share/X11/xkb"
    export ANDROID_EMULATOR_USE_SYSTEM_LIBS=1
    export ANDROID_AVD_HOME="$HOME/.config/.android/avd"

    # Find the actual emulator binary
    EMULATOR="$HOME/Opt/Android/Sdk/emulator/emulator"

    if [ -f "$EMULATOR" ]; then
      exec "$EMULATOR" "$@"
    else
      echo "Error: Android emulator not found at $EMULATOR"
      echo "Please install Android SDK via Android Studio first"
      exit 1
    fi
  '';
in
{
  config = {
    home.packages = with pkgs; [
      delta
      android-tools # adb, fastboot, etc.
      scrcpy # screen mirroring for physical devices
      openjdk
      # Android Emulator dependencies
      libglvnd
      vulkan-loader
      vulkan-validation-layers
      emulatorWrapper
    ];

    # Android SDK paths
    home.sessionVariables = {
      ANDROID_SDK_ROOT = "$HOME/Opt/Android/Sdk";
      ANDROID_HOME = "$HOME/Opt/Android/Sdk";
      ANDROID_AVD_HOME = "$HOME/.config/.android/avd";
      # Never set LD_LIBRARY_PATH here: it leaks a newer glibc into every
      # program and breaks git and others. The emulator wrappers set it.
      ANDROID_EMULATOR_USE_SYSTEM_LIBS = "1";
      QT_XKB_CONFIG_ROOT = "${pkgs.xkeyboard_config}/share/X11/xkb";
    };

    home.sessionPath = [
      "$HOME/Opt/Android/Sdk/emulator"
      "$HOME/Opt/Android/Sdk/platform-tools"
      "$HOME/Opt/Android/Sdk/cmdline-tools/latest/bin"
      "$HOME/Opt/Android/Sdk/build-tools/36.1.0"
      "$HOME/Opt/flutter/bin"
    ];

    # The SDK will not create ~/Opt; without it the first SDK install fails.
    home.activation.ensureOptDirAndroid = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      mkdir -p "$HOME/Opt"
    '';

    # Replace the SDK's emulator with a wrapper that sets the library path.
    home.activation.fixAndroidEmulator = lib.hm.dag.entryAfter ["writeBoundary"] ''
      EMULATOR_DIR="$HOME/Opt/Android/Sdk/emulator"
      if [ -d "$EMULATOR_DIR" ]; then
        # Backup original emulator if not already backed up
        if [ -f "$EMULATOR_DIR/emulator" ] && [ ! -f "$EMULATOR_DIR/emulator.original" ]; then
          mv "$EMULATOR_DIR/emulator" "$EMULATOR_DIR/emulator.original"
        fi

        # Create wrapper script
        cat > "$EMULATOR_DIR/emulator" << 'EOF'
  #!/usr/bin/env bash
  export LD_LIBRARY_PATH="${emulatorLibs}:$LD_LIBRARY_PATH"
  export QT_XKB_CONFIG_ROOT="${pkgs.xkeyboard_config}/share/X11/xkb"
  export ANDROID_EMULATOR_USE_SYSTEM_LIBS=1
  export ANDROID_AVD_HOME="$HOME/.config/.android/avd"
  exec "$(dirname "$0")/emulator.original" "$@"
  EOF
        chmod +x "$EMULATOR_DIR/emulator"
      fi
    '';
  }
  # pmc builds with the tools this profile brings, so it comes with them
  # wherever pm is imported (matrix/home/project-manager).
  // lib.optionalAttrs (options ? services.project-manager.pmc.enable) {
    services.project-manager.pmc.enable = lib.mkDefault true;
  };
}
