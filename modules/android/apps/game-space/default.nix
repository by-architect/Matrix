# game-space — Game Space, crDroid's own app for games.
#
# Installs nothing: sets the app up as below where the phone has it (a phone without it is told, and skips it).
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  android.apps."io.chaldeaprjkt.gamespace".battery = "unrestricted";   # runs in the background
  android.apps."io.chaldeaprjkt.gamespace".backup = true;
}
