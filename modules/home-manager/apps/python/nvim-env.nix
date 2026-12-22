# nvim-env — a small Python 3 for Neovim tools.
# Only pip, and Google's speech and Generative AI clients.
{ config, lib, pkgs, ... }:


{
  config = {
    home.packages = [
      (pkgs.python3.withPackages (ps: with ps; [
        pip
        google-cloud-speech
        google-generativeai
      ]))
    ];
  };
}
