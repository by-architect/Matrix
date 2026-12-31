---
name: android
description: Build Android apps in a PM project shell and verify changes on one user-selected ADB device. Use for APKs, Gradle or Flutter builds, installation, app debugging and on-device tests.
---

# Android apps in PM shells

Work in the requested checkout. Check the project's build instructions, scripts, module, flavor and application ID. Use `pmc build debug` for a local APK or `pmc limited` with the project's Gradle wrapper or Flutter commands. Run relevant unit tests. `pmc test` distributes a build to testers, so keep it out of local testing.

The host shares `~/Opt` at `/sandbox/Opt` read-only. Check `$ANDROID_HOME` for the required platforms, build tools and NDK. Keep caches and build output in writable project or sandbox storage. If a tool is missing, identify the exact missing version or project override. Leave the shared SDK unchanged.

## Choose one device

For app changes, test the affected behavior on one device unless the user has limited the task to local work. Skip device selection for build-only and documentation tasks.

1. Run `adb devices -l` against the shell's existing ADB server. It lists devices authorized on the machine running the project, including emulators and wireless devices. Only entries in state `device` are ready.
2. Match the user's choice to a unique serial or model. If offered several devices, choose one compatible ready device from that set. **If the user offered none, ask which device to use, even if only one is connected.** Give the available choices. Ask if the choice is ambiguous, offline, unauthorized or missing. Continue local checks while waiting.
3. Set `serial` to the exact chosen serial and verify `adb -s "$serial" get-state` before installing. Use `adb -s "$serial"` for every device command and `flutter … -d "$serial"` for Flutter. Avoid commands that deploy to all connected devices. If the target disappears, stop device work and ask before switching.

## Verify the app

- Use the APK from this build. Check its application ID with `aapt2 dump badging "$apk"` and match any ABI split to `adb -s "$serial" shell getprop ro.product.cpu.abilist`.
- Use `pmc limited adb -s "$serial" install -r "$apk"` to preserve app data. For signature conflicts or downgrades, explain the choices before proceeding. Get permission before uninstalling, clearing data or forcing a downgrade.
- Launch the correct activity and exercise the requested behavior. Prefer a focused instrumentation test on the chosen serial when available. Check the observed UI or test assertion. A successful install alone does not verify the fix.
- For failures, collect a short app-specific log with `adb -s "$serial" logcat -d --pid="$pid" -t 100` while the process is alive. Avoid clearing device logs or sharing unrelated content. Report the tested variant, device model, steps and outcome. Distinguish local checks from any device checks still blocked.

If the connection or build service is unavailable, check the project's host-side `pm shell config`. The Android skill supplies `builds` and `adb` by default. Network restrictions and explicit overrides still apply. Do not replace the host ADB server, pair another device or copy host keys.
