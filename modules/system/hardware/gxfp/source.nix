# source — the pinned source for the gxfp kernel module, tools and libfprint.
#
# All three must come from the same commit, because they speak one protocol.
# After a bump, test a capture (gxfp_capture), not just the build.
{ fetchFromGitHub }:

fetchFromGitHub {
  owner = "Metrohan";
  repo = "gxfp5130-linux";
  rev = "1192682e8cc85519a9edd461353ce9602e2ef2e5";
  hash = "sha256-Z/JQHTNOtJN8m1hK7YMzIoZHCPaPj9n1YTeVdsXV2w8=";
}
