# seraph-manager — Seraph's own app (dev.seraph.manager), installed by its Magisk module.
#
# Installs nothing: sets the app up as below where the phone has it (a phone without it is told, and skips it).
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  android.apps."dev.seraph.manager".backup = true;
}
