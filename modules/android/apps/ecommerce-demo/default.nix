# ecommerce-demo — the e-commerce demo app (com.kozmos.ecommercedemo), installed by hand.
#
# Installs nothing: sets the app up as below where the phone has it (a phone without it is told, and skips it).
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  android.apps."com.kozmos.ecommercedemo".backup = true;
}
