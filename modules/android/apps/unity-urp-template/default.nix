# unity-urp-template — Unity's URP template (com.UnityTechnologies.com.unity.template.urpblank), installed by hand.
#
# Installs nothing: sets the app up as below where the phone has it (a phone without it is told, and skips it).
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  android.apps."com.UnityTechnologies.com.unity.template.urpblank".backup = true;
}
