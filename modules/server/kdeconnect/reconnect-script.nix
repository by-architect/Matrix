# reconnect-script — the loop behind matrix-server-kdeconnect-reconnect.
#
# Every `seconds`, reads which addresses the daemon's devices are linked from.
# When one of `addresses` (customDevices) has no link, or no paired phone is
# linked at all, it makes the daemon call every customDevices address again
# (forceOnNetworkChange). Inside this Nix string '' is written ''' and ${ as ''${.
{ pkgs, lib, busAddress, addresses, seconds }:

pkgs.writeShellScript "kdeconnect-reconnect" ''
  call() {
    ${pkgs.dbus}/bin/dbus-send --bus=${busAddress} --print-reply \
      --dest=org.kde.kdeconnect "$@"
  }
  strings() { ${pkgs.gnused}/bin/sed -n 's/^ *string "\(.*\)"$/\1/p'; }
  wanted=(${lib.escapeShellArgs addresses})
  while true; do
    sleep ${toString seconds}
    # Devices linked right now, paired or not (onlyReachable, onlyPaired),
    # and the addresses they are linked from.
    ids="$(call /modules/kdeconnect org.kde.kdeconnect.daemon.devices boolean:true boolean:false 2>/dev/null)" || continue
    linked=" "
    for id in $(printf '%s\n' "$ids" | strings); do
      for address in $(call "/modules/kdeconnect/devices/$id" org.freedesktop.DBus.Properties.Get \
          string:org.kde.kdeconnect.device string:reachableAddresses 2>/dev/null | strings); do
        linked="$linked$address "
      done
    done
    missing=""
    for address in "''${wanted[@]}"; do
      case "$linked" in *" $address "*) ;; *) missing="$missing $address" ;; esac
    done
    paired="$(call /modules/kdeconnect org.kde.kdeconnect.daemon.devices boolean:true boolean:true 2>/dev/null | strings)"
    if [ -n "$missing" ] || [ -z "$paired" ]; then
      echo "not linked:''${missing:- any paired phone}; calling again"
      call /modules/kdeconnect org.kde.kdeconnect.daemon.forceOnNetworkChange >/dev/null || true
    fi
  done
''
