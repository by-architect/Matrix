# Android Studio manages its own workspace, recent projects and caches locally.
{ pkgs, ... }:

{
  home.packages = with pkgs; [
    android-studio-full
  ];
}
