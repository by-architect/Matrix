# user-js — Zen browser settings, written as user.js into every Zen profile.
#
# Zen reads user.js at each start, and it wins over the profile's prefs.js.
# Profile folder names are random, so they are found in profiles.ini.
# Not loaded right now: the import in default.nix is commented out.
{ config, lib, pkgs, ... }:
let
  userJsContent = ''
    // Managed by home-manager (modules/home-manager/apps/zen/user-js.nix)
    // Do not edit by hand — changes here are overwritten on the next rebuild.

    // Disable telemetry
    user_pref("toolkit.telemetry.enabled", false);
    user_pref("toolkit.telemetry.unified", false);
    user_pref("datareporting.healthreport.uploadEnabled", false);

    // Disable startup/new-tab sponsored content
    user_pref("browser.newtabpage.activity-stream.showSponsored", false);
    user_pref("browser.newtabpage.activity-stream.showSponsoredTopSites", false);

    // Ask where to save downloads instead of using a fixed default dir
    user_pref("browser.download.useDownloadDir", false);

    // Use the desktop's file-chooser portal rather than Gecko's own GTK
    // dialog, which is what routes "save this download" and "attach a file"
    // to the fuzzel picker in
    // modules/home-manager/desktop/main/xdg-portal.nix.
    //
    // 0 = never, 1 = always, 2 = auto. The default is auto, and auto is not
    // enough: it only reaches for the portal when Gecko decides it is
    // sandboxed (Flatpak/Snap), which a nixpkgs build is not — so left alone
    // this stays the GTK dialog no matter what the portal is configured to
    // do. Combined with useDownloadDir above, every download goes through
    // the picker.
    user_pref("widget.use-xdg-desktop-portal.file-picker", 1);

    // Disable the password-save prompt (passwords live in the vault,
    // outside the browser, in this setup)
    user_pref("signon.rememberSignons", false);
  '';

  userJsFile = pkgs.writeText "zen-user.js" userJsContent;
in
{
  home.activation.zenUserJs = config.lib.dag.entryAfter [ "writeBoundary" ] ''
    ZEN_DIR="$HOME/.zen"
    INI="$ZEN_DIR/profiles.ini"

    if [ -f "$INI" ]; then
      # Extract every "Path=..." line under a [ProfileN] section
      while IFS= read -r profilePath; do
        [ -z "$profilePath" ] && continue
        profileDir="$ZEN_DIR/$profilePath"
        if [ -d "$profileDir" ]; then
          install -m 644 ${userJsFile} "$profileDir/user.js"
        fi
      done < <(${pkgs.gnused}/bin/sed -n 's/^Path=//p' "$INI")
    fi
  '';
}
