# voice-helper — what the snapcast module and `matrix voice` share.
#
# How it works:
#   1. A computer keeps its part of `matrix voice` in its user's home, in
#      ~/.local/state/matrix/voice: listen (the machine it plays), away (its
#      sound plays elsewhere), speaker-paused and players-paused (what a pause
#      stopped). Being files, they last through rebuilds and restarts.
#   2. Its speaker is the user unit matrix-snapclient (the snapcast module),
#      which runs while `listen` is there and no pause stopped it.
#   3. A phone's side is fixed by its own config (modules/android/services/mpd):
#      MPD's Snapcast output on port 1704, MPD itself on 6600, both reached at
#      the phone's tailnet address; MPD's outputs are named Phone and Snapcast.
{ vault ? import ./vault.nix { optional = true; } }:
let
  # Older phones have no module records. Respect a phone's explicit
  # cutover on every peer, including the assistant device socket.
  hasMpd = host: (vault.hostSettings host).modules."modules/android/services/mpd".enabled or true;
in
{
  # Under the user's home.
  dir = ".local/state/matrix/voice";

  unit = "matrix-snapclient.service";

  phonePort = 1704;
  mpdPort = 6600;
  inherit hasMpd;
  # An inherited host expression can resolve to an IP only at build time.
  allowsMpd = address: !(builtins.any (host: !hasMpd host &&
    (host == address || (vault."host-${host}".ip or null) == address)) vault.hostNames);
}
