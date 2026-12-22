# librera — Librera: a reader for books and PDFs.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    com.foobnix.pro.pdf.reader   # Librera
  ];
  android.apps."com.foobnix.pro.pdf.reader".backup = true;
}
