# tailnet-routes — lets every app on the phone reach the tailnet, by address and by name, not only
# apps that take a proxy.
#
# Seraph's Tailscale runs in userspace mode, so it takes no VPN slot. The cost is that the phone
# gets no network interface and no routes for tailnet addresses, so an app's connection to
# 100.x.y.z goes out over Wi-Fi or mobile data and never arrives; and Android asks the network's
# DNS server for names like mjolnir.<tailnet>.ts.net, which does not know them.
#
# How it works:
#   1. tailscaled also runs a SOCKS5 proxy on 127.0.0.1 (the flag is added below).
#   2. tun2socks makes a network interface (tailnet0) and passes every connection that enters it
#      to that proxy, so Tailscale carries it.
#   3. A routing table of its own holds one route per tailnet address, into tailnet0. The phone's
#      own and its peers' addresses come from `tailscale status`, checked again every 30 seconds,
#      so a new machine is reachable without a rebuild. A rule placed before Android's own rules
#      looks there first; anything else (the internet, the local network) finds nothing there and
#      goes on as before.
#   4. Names: a small DNS server (dnsmasq, on 127.0.0.1 only) knows the tailnet's names, from the
#      same status. Only the DNS questions that end in this tailnet's name (<tailnet>.ts.net) are
#      sent to it, picked out by their content (iptables' string match); every other question goes
#      to the network's DNS server as before. Over IPv6 Android has no way to redirect one, so such
#      a question is refused there, and Android asks the network's IPv4 server next (redirected).
#      Short names (`mjolnir` alone) are not answered: use the full one.
#   5. When it stops, it takes its rules and routes out again (routes into a gone interface go by
#      themselves, and an empty table is passed over), and each start first clears what an earlier
#      run left.
#
# Use it: import it in a phone's hosts/<name>/seraph.nix, next to services.tailscale.
{ config, pkgs, ... }:
let
  socks = "127.0.0.1:1055";
  dnsPort = "5354";
  device = "tailnet0";
  table = "5255";    # a table number of its own; Android's own tables are 97–99 and 1000 and up
  priority = "5255"; # before Android's rules, which start at 10000
  chain = "tailnet_dns";
  socket = "/run/tailscale/tailscaled.sock";
  run = "/run/tailnet-routes";
  # Android's own, which its kernel's tables are made for (nixpkgs' would be nftables).
  iptables = "/system/bin/iptables -w";
  ip6tables = "/system/bin/ip6tables -w";
in
{
  services.tailscale.extraDaemonFlags = [ "--socks5-server=${socks}" ];

  systemd.services.tailnet-routes = {
    description = "Routes the tailnet's addresses and names into Tailscale";
    wantedBy = [ "multi-user.target" ];
    after = [ "tailscaled.service" ];
    wants = [ "tailscaled.service" ];
    path = [ pkgs.tun2socks pkgs.dnsmasq pkgs.iproute2 pkgs.jq config.services.tailscale.package ];
    script = ''
      # Takes everything out again: when it stops, and at start, after a run that never cleaned up.
      cleanup() {
        while ip -4 rule del pref ${priority} 2> /dev/null; do :; done
        while ip -6 rule del pref ${priority} 2> /dev/null; do :; done
        ip -4 route flush table ${table} 2> /dev/null || true
        ip -6 route flush table ${table} 2> /dev/null || true
        while ${iptables} -t nat -D OUTPUT -j ${chain} 2> /dev/null; do :; done
        ${iptables} -t nat -F ${chain} 2> /dev/null || true
        ${iptables} -t nat -X ${chain} 2> /dev/null || true
        while ${ip6tables} -D OUTPUT -j ${chain} 2> /dev/null; do :; done
        ${ip6tables} -F ${chain} 2> /dev/null || true
        ${ip6tables} -X ${chain} 2> /dev/null || true
        for pid in ${run}/*.pid; do [ -f "$pid" ] && kill "$(cat "$pid")" 2> /dev/null; rm -f "$pid"; done
        true
      }
      cleanup

      # A DNS name as it travels in a question, for iptables: mjolnir.ts.net is |07|mjolnir|02|ts|03|net|00|.
      wire() {
        local out= label
        for label in ''${1//./ }; do out+=$(printf '|%02x|%s' ''${#label} "$label"); done
        printf '%s|00|' "$out"
      }

      tun2socks --device tun://${device} --proxy socks5://${socks} --loglevel warn &
      echo $! > ${run}/tun2socks.pid
      : > ${run}/hosts
      dnsmasq --keep-in-foreground --conf-file=/dev/null --no-resolv --no-hosts --no-poll \
        --bind-interfaces --listen-address=127.0.0.1 --port=${dnsPort} --user=root --group=root \
        --pid-file= --log-facility=- --addn-hosts=${run}/hosts --local=/ts.net/ &
      echo $! > ${run}/dnsmasq.pid
      trap cleanup EXIT
      trap 'exit 0' TERM INT

      for i in $(seq 50); do ip link show ${device} > /dev/null 2>&1 && break; sleep 0.2; done
      # Link-local addresses, only for choosing a source address (the proxy never sees them), and
      # ones Tailscale does not offer its peers as the phone's own.
      ip -4 addr replace 169.254.52.55/30 dev ${device}
      ip -6 addr replace fe80::5255/64 dev ${device} 2> /dev/null || true
      ip link set ${device} up

      ${iptables} -t nat -N ${chain}
      ${ip6tables} -N ${chain}
      alive() { for pid in ${run}/*.pid; do kill -0 "$(cat "$pid")" 2> /dev/null || return 1; done; }
      while alive; do
        ip -4 rule show pref ${priority} | grep -q . || ip -4 rule add pref ${priority} lookup ${table}
        ip -6 rule show pref ${priority} | grep -q . || ip -6 rule add pref ${priority} lookup ${table}
        ${iptables} -t nat -C OUTPUT -j ${chain} 2> /dev/null || ${iptables} -t nat -I OUTPUT 1 -j ${chain}
        ${ip6tables} -C OUTPUT -j ${chain} 2> /dev/null || ${ip6tables} -I OUTPUT 1 -j ${chain}

        if status=$(tailscale --socket=${socket} status --json 2> /dev/null); then
          # Every tailnet address: the phone's own, its peers', and Tailscale's DNS (100.100.100.100).
          want=$(echo "$status" | jq -r '(.Self.TailscaleIPs // []), ((.Peer // {})[] | .TailscaleIPs // []) | .[]')
          want="$want 100.100.100.100"
          for ip in $want; do
            ip route replace "$ip" dev ${device} table ${table} 2> /dev/null || echo "no route for $ip"
          done
          for family in -4 -6; do
            ip $family route show table ${table} | while read -r ip _; do
              case " $(echo $want) " in *" $ip "*) ;; *) ip $family route del "$ip" table ${table} ;; esac
            done
          done

          # The tailnet's names, and the DNS questions for them sent to dnsmasq.
          suffix=$(echo "$status" | jq -r '.MagicDNSSuffix // empty')
          if [ -n "$suffix" ]; then
            hosts=$(echo "$status" | jq -r --arg s "$suffix." '
              [.Self] + [(.Peer // {})[]] | .[] | select((.DNSName // "") | endswith($s))
              | .DNSName as $name | (.TailscaleIPs // [])[] | select(test("^[0-9.]+$"))
              | "\(.) \($name | rtrimstr("."))"')
            if [ "$hosts" != "$(cat ${run}/hosts)" ]; then
              printf '%s\n' "$hosts" > ${run}/hosts
              kill -HUP "$(cat ${run}/dnsmasq.pid)"
            fi
            match=(-p udp --dport 53 -m string --algo bm --hex-string "$(wire "$suffix")")
            ${iptables} -t nat -C ${chain} "''${match[@]}" -j DNAT --to-destination 127.0.0.1:${dnsPort} 2> /dev/null || {
              ${iptables} -t nat -F ${chain}
              ${iptables} -t nat -A ${chain} "''${match[@]}" -j DNAT --to-destination 127.0.0.1:${dnsPort}
            }
            ${ip6tables} -C ${chain} "''${match[@]}" -j REJECT 2> /dev/null || {
              ${ip6tables} -F ${chain}
              ${ip6tables} -A ${chain} "''${match[@]}" -j REJECT
            }
          fi
        fi
        sleep 30 &
        wait $!
      done
      echo "tun2socks or dnsmasq stopped"
      exit 1
    '';
    serviceConfig = {
      RuntimeDirectory = "tailnet-routes";
      Restart = "always";
      RestartSec = 10;
    };
  };
}
