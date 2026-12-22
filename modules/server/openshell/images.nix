# images — the OpenShell release's three container images, fetched while
# NixOS builds, so nothing is downloaded when the gateway runs.
#
#   gateway      the control plane (the container modules/server/openshell runs)
#   supervisor   the half of each sandbox that enforces its policy
#   sandbox      the runtime staged into each sandbox
#
# Each is loaded as ghcr.io/nvidia/openshell/<name>:<version>, the name the
# gateway asks Docker for, so it finds them already there. A new release is
# `version`, and for each image the digest of its linux/amd64 manifest on
# ghcr.io and its hash (build once with lib.fakeHash; the error names the
# right one), together with the openshell command in
# modules/system/apps/openshell/package.nix.
{ dockerTools }:

let
  version = "0.1.8";

  pull = name: imageDigest: hash: dockerTools.pullImage {
    imageName = "ghcr.io/nvidia/openshell/${name}";
    inherit imageDigest hash;
    finalImageTag = version;
  };

  ref = name: "ghcr.io/nvidia/openshell/${name}:${version}";
in
{
  inherit version;

  gateway = {
    ref = ref "gateway";
    file = pull "gateway"
      "sha256:ed4fe731bb7c3a7fca794b0671e618b60170a42a4c8107b2567ed596621a8014"
      "sha256-gYP9dsLVnw3gOKfMuqygFG/YFyhnYQi1lYln1rFhtAk=";
  };

  supervisor = {
    ref = ref "supervisor";
    file = pull "supervisor"
      "sha256:21c0c9000f4eaf3fb7c5b97b3e0a3bb1c01a77fb3f773b4aa7b7c90ff6db2b98"
      "sha256-dI934hU+WMehP6ETUQNnbhqehF16V+kLdF8Aln9X7Z0=";
  };

  sandbox = {
    ref = ref "sandbox";
    file = pull "sandbox"
      "sha256:d833a81ff771feeb2067dc9958595ee1cceec1903d4513fc57997972ae4d2bf3"
      "sha256-eJD6EyOIfxUWf3K70tK8StbUDdlL5ADK2ATOyP74fsU=";
  };
}
