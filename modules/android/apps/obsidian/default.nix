# obsidian — Obsidian: notes in Markdown.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date; its data
# (its settings) is backed up, and the vaults are folders of the shared storage, which Syncthing keeps.
# Its GitHub releases (obsidianmd/obsidian-releases) have it too, signed with another key, so they cannot update the
# copy from Google Play. To move there (as modules/android/apps/omni-browser did): let it be backed up (su -c
# nixup-backup now md.obsidian), uninstall it, then list it in android.packages.obtainium here instead; the next build
# installs it and brings its data back from the backup.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "md.obsidian"   # Obsidian
  ];
}
