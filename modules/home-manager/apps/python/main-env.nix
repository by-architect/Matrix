# main-env — a general-purpose Python 3 with common packages.
# PyQt6, NumPy, SciPy, Matplotlib, SymPy, pip, and Google's speech and
# Generative AI clients.
{ config, lib, pkgs, ... }:


{
  config = {
    home.packages = [
      (pkgs.python3.withPackages (ps: with ps; [
        pyqt6
        numpy
        scipy
        matplotlib
        sympy
        pip
        google-cloud-speech
        google-generativeai
      ]))
    ];
  };
}
