// net — who this machine is talking to, and what it listens on.
//
// `ss -tinp` gives every open TCP connection with the bytes it has carried
// so far; the screen turns two snapshots into a rate, which is how "firefox
// is downloading from github.com at 2 MB/s" is seen without capturing a
// single packet. Web traffic is the connections to ports 80 and 443 — the
// requests themselves are encrypted and stay that way.
//
// Process names come with a connection only for this user's own programs
// (all of them as root), which is ss's rule, not ours.
//
// The devices on the local network are the neighbour table, the kernel's
// list of every address it has talked to there (/proc/net/arp), which any
// user may read: no scan, nothing sent. Which Wi-Fi that is, NetworkManager
// says.

use std::collections::{HashMap, HashSet};
use std::net::IpAddr;
use std::sync::mpsc::{Sender, channel};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use crate::agent::procs::clean_name;
use crate::proto::{Conn, Listen, Neigh, Net};
use crate::util;

pub struct NetCollector {
    resolver: Resolver,
}

impl NetCollector {
    pub fn new() -> Self {
        NetCollector { resolver: Resolver::start() }
    }

    pub fn sample(&mut self) -> Option<Net> {
        let listen_out = util::run("ss", &["-H", "-tulnp"], Duration::from_secs(4))?;
        let mut listen = parse_listen(&listen_out);
        let addrs = util::if_addrs();
        for l in listen.iter_mut() {
            l.iface = iface_of(&l.addr, &addrs);
        }
        let tcp_ports: HashSet<u16> = listen.iter().filter(|l| l.proto == "tcp").map(|l| l.port).collect();

        let est = util::run("ss", &["-H", "-tinp", "state", "established"], Duration::from_secs(4)).unwrap_or_default();
        let mut conns = parse_established(&est, &tcp_ports);
        for c in conns.iter_mut() {
            if !util::is_tailnet(&c.rip) && !util::is_private(&c.rip) && !util::is_loopback(&c.rip) {
                c.rname = self.resolver.lookup(&c.rip).unwrap_or_default();
            }
        }
        let routers = gateways(&std::fs::read_to_string("/proc/net/route").unwrap_or_default());
        let neigh = parse_arp(&std::fs::read_to_string("/proc/net/arp").unwrap_or_default(), &routers);
        Some(Net { conns, listen, neigh })
    }
}

/// The Wi-Fi each card is on, by card: what NetworkManager knows, no scan.
pub fn wifi() -> HashMap<String, String> {
    connected_wifi().unwrap_or_default()
}

/// Distinguish a disconnected radio from an unavailable NetworkManager.
pub fn connected_wifi() -> Option<HashMap<String, String>> {
    // LC_ALL: other languages have another word for "yes".
    let args = ["-t", "-f", "ACTIVE,DEVICE,SSID", "device", "wifi", "list", "--rescan", "no"];
    util::run_env("nmcli", &args, &[("LC_ALL", "C")], Duration::from_secs(4)).and_then(|(out, code)| (code == 0).then(|| parse_wifi(&out)))
}

/// "yes:wlp0s20f3:Home": a : or \ of the name comes as \: or \\.
fn parse_wifi(text: &str) -> HashMap<String, String> {
    text.lines()
        .filter_map(|l| l.strip_prefix("yes:")?.split_once(':'))
        .filter(|(_, ssid)| !ssid.is_empty())
        .map(|(card, ssid)| (card.to_string(), ssid.replace("\\:", ":").replace("\\\\", "\\")))
        .collect()
}

/// An interface a person's devices are on: Wi-Fi or cable, not a bridge,
/// a container's link, a VPN or the tailnet.
pub fn lan_iface(dev: &str) -> bool {
    ["wl", "en", "eth", "usb"].iter().any(|p| dev.starts_with(p))
}

/// The default routes' gateways, from /proc/net/route (addresses in hex,
/// lowest byte first).
pub fn gateways(text: &str) -> HashSet<String> {
    let mut out = HashSet::new();
    for line in text.lines().skip(1) {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.len() < 3 || f[1] != "00000000" {
            continue;
        }
        if let Ok(v) = u32::from_str_radix(f[2], 16) {
            if v != 0 {
                let b = v.to_le_bytes();
                out.insert(format!("{}.{}.{}.{}", b[0], b[1], b[2], b[3]));
            }
        }
    }
    out
}

/// /proc/net/arp: "IP address  HW type  Flags  HW address  Mask  Device".
pub fn parse_arp(text: &str, routers: &HashSet<String>) -> Vec<Neigh> {
    let mut out = Vec::new();
    for line in text.lines().skip(1) {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.len() < 6 || !lan_iface(f[5]) {
            continue;
        }
        let flags = u32::from_str_radix(f[2].trim_start_matches("0x"), 16).unwrap_or(0);
        let mac = f[3].to_lowercase();
        // Asked for and never answered: nobody is there.
        if flags & 0x2 == 0 || mac == "00:00:00:00:00:00" {
            continue;
        }
        out.push(Neigh {
            ip: f[0].to_string(),
            mac,
            dev: f[5].to_string(),
            state: if flags & 0x4 != 0 { "permanent".into() } else { "reachable".into() },
            router: routers.contains(f[0]),
        });
    }
    out
}

/// The card a listening address belongs to: "*%wlan0" is wlan0's, a
/// loopback address lo's, a specific address its card's; every address ("*",
/// 0.0.0.0, ::) none.
pub fn iface_of(addr: &str, addrs: &[(String, String)]) -> String {
    if let Some((_, dev)) = addr.split_once('%') {
        return dev.to_string();
    }
    if util::is_loopback(addr) {
        return "lo".into();
    }
    if matches!(addr, "*" | "0.0.0.0" | "::" | "") {
        return String::new();
    }
    addrs.iter().find(|(_, a)| a == addr).map(|(card, _)| card.clone()).unwrap_or_default()
}

/// "[fd7a::1]:2422", "100.64.0.11:443", "*:22", "127.0.0.1%lo:53" ->
/// (address, device, port).
fn split_addr(s: &str) -> (String, String, u16) {
    let Some(i) = s.rfind(':') else { return (s.to_string(), String::new(), 0) };
    let port = s[i + 1..].parse().unwrap_or(0);
    let mut addr = s[..i].trim_start_matches('[').trim_end_matches(']').to_string();
    let mut dev = String::new();
    if let Some(j) = addr.find('%') {
        dev = addr[j + 1..].to_string();
        addr.truncate(j);
    }
    let addr = addr.trim_start_matches("::ffff:").to_string();
    (addr, dev, port)
}

fn process_of(rest: &str) -> (String, u32) {
    // users:(("syncthing",pid=2600,fd=33),…)
    let Some(i) = rest.find("((\"") else { return (String::new(), 0) };
    let tail = &rest[i + 3..];
    let name = tail.split('"').next().unwrap_or("").to_string();
    let pid = tail
        .split("pid=")
        .nth(1)
        .and_then(|p| p.split(|c: char| !c.is_ascii_digit()).next())
        .and_then(|p| p.parse().ok())
        .unwrap_or(0);
    (clean_name(&name), pid)
}

/// "uid:10355" from ss -e: who owns the socket (on a phone, which app).
fn uid_of(rest: &str) -> u32 {
    rest.split_whitespace().find_map(|t| t.strip_prefix("uid:")).and_then(|v| v.parse().ok()).unwrap_or(0)
}

fn scope_of(addr: &str, dev: &str) -> &'static str {
    if util::is_loopback(addr) || dev == "lo" {
        "local"
    } else if util::is_tailnet(addr) || dev.starts_with("tailscale") {
        "tailnet"
    } else if ["virbr", "docker", "br-", "veth", "lxcbr", "vnet", "waydroid"].iter().any(|p| dev.starts_with(p)) {
        "bridge"
    } else if addr == "*" || addr == "0.0.0.0" || addr == "::" || addr.is_empty() {
        // Every address, but on one interface: one network, as
        // security-manager says it.
        if dev.is_empty() { "all" } else { "lan" }
    } else {
        "lan"
    }
}

pub fn parse_listen(text: &str) -> Vec<Listen> {
    let mut out: Vec<Listen> = Vec::new();
    for line in text.lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.len() < 5 {
            continue;
        }
        let proto = f[0];
        if proto != "tcp" && proto != "udp" {
            continue;
        }
        let (addr, dev, port) = split_addr(f[4]);
        let scope = scope_of(&addr, &dev);
        // UDP sockets on temporary ports are a program's own lookups and
        // replies, not a service — security-manager leaves them out too.
        if proto == "udp" && port >= 32768 && scope != "local" {
            continue;
        }
        let rest = f[5..].join(" ");
        let (process, _) = process_of(&rest);
        let uid = uid_of(&rest);
        // One row per service: its IPv4 and IPv6 sockets say the same thing.
        if let Some(e) = out.iter_mut().find(|l| l.proto == proto && l.port == port && l.scope == scope) {
            if e.process.is_empty() {
                e.process = process;
            }
            continue;
        }
        // An interface it is bound to stays part of the address: "*%wlan0"
        // is every address of the Wi-Fi only.
        let addr = if dev.is_empty() || scope == "local" { addr } else { format!("{addr}%{dev}") };
        out.push(Listen { proto: proto.into(), addr, port, process, scope: scope.into(), uid, iface: String::new() });
    }
    out.sort_by(|a, b| (a.scope == "local", a.port).cmp(&(b.scope == "local", b.port)));
    out
}

pub fn parse_established(text: &str, listening: &HashSet<u16>) -> Vec<Conn> {
    let mut out: Vec<Conn> = Vec::new();
    let mut lines = text.lines().peekable();
    while let Some(line) = lines.next() {
        if line.starts_with(char::is_whitespace) {
            continue;
        }
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.len() < 4 {
            continue;
        }
        let (lip, _, lport) = split_addr(f[2]);
        let (rip, _, rport) = split_addr(f[3]);
        let rest = f[4..].join(" ");
        let (process, pid) = process_of(&rest);
        let uid = uid_of(&rest);
        let mut sent = 0;
        let mut recv = 0;
        if let Some(next) = lines.peek() {
            if next.starts_with(char::is_whitespace) {
                for tok in next.split_whitespace() {
                    if let Some(v) = tok.strip_prefix("bytes_acked:") {
                        sent = v.parse().unwrap_or(sent);
                    } else if let Some(v) = tok.strip_prefix("bytes_sent:") {
                        if sent == 0 {
                            sent = v.parse().unwrap_or(0);
                        }
                    } else if let Some(v) = tok.strip_prefix("bytes_received:") {
                        recv = v.parse().unwrap_or(0);
                    }
                }
                lines.next();
            }
        }
        // A program talking to itself on this machine is plumbing.
        if util::is_loopback(&lip) && util::is_loopback(&rip) {
            continue;
        }
        let dir = if listening.contains(&lport) { "in" } else { "out" };
        out.push(Conn { lip, lport, rip, rport, rname: String::new(), process, pid, sent, recv, dir: dir.into(), uid });
    }
    out
}

// --- reverse DNS -------------------------------------------------------------
//
// One lookup at a time on a thread of its own, cached: a slow DNS server
// delays names, never the snapshot.

pub struct Resolver {
    cache: Arc<Mutex<HashMap<String, Option<String>>>>,
    tx: Sender<String>,
}

impl Resolver {
    pub fn start() -> Resolver {
        let cache: Arc<Mutex<HashMap<String, Option<String>>>> = Arc::new(Mutex::new(HashMap::new()));
        let (tx, rx) = channel::<String>();
        let c = cache.clone();
        std::thread::spawn(move || {
            while let Ok(ip) = rx.recv() {
                let name = reverse(&ip);
                if let Ok(mut m) = c.lock() {
                    if m.len() > 4000 {
                        m.clear();
                    }
                    m.insert(ip, name);
                }
            }
        });
        Resolver { cache, tx }
    }

    pub fn lookup(&self, ip: &str) -> Option<String> {
        let mut m = self.cache.lock().ok()?;
        match m.get(ip) {
            Some(v) => v.clone(),
            None => {
                // Pending: an empty entry, so it is asked once.
                m.insert(ip.to_string(), None);
                let _ = self.tx.send(ip.to_string());
                None
            }
        }
    }
}

fn reverse(ip: &str) -> Option<String> {
    let addr: IpAddr = ip.parse().ok()?;
    let mut host = [0 as libc::c_char; 1025];
    let rc = unsafe {
        match addr {
            IpAddr::V4(v4) => {
                let mut sa: libc::sockaddr_in = std::mem::zeroed();
                sa.sin_family = libc::AF_INET as libc::sa_family_t;
                sa.sin_addr = libc::in_addr { s_addr: u32::from_ne_bytes(v4.octets()) };
                libc::getnameinfo(
                    &sa as *const _ as *const libc::sockaddr,
                    std::mem::size_of::<libc::sockaddr_in>() as libc::socklen_t,
                    host.as_mut_ptr(),
                    host.len() as libc::socklen_t,
                    std::ptr::null_mut(),
                    0,
                    libc::NI_NAMEREQD,
                )
            }
            IpAddr::V6(v6) => {
                let mut sa: libc::sockaddr_in6 = std::mem::zeroed();
                sa.sin6_family = libc::AF_INET6 as libc::sa_family_t;
                sa.sin6_addr = libc::in6_addr { s6_addr: v6.octets() };
                libc::getnameinfo(
                    &sa as *const _ as *const libc::sockaddr,
                    std::mem::size_of::<libc::sockaddr_in6>() as libc::socklen_t,
                    host.as_mut_ptr(),
                    host.len() as libc::socklen_t,
                    std::ptr::null_mut(),
                    0,
                    libc::NI_NAMEREQD,
                )
            }
        }
    };
    if rc != 0 {
        return None;
    }
    let name = unsafe { std::ffi::CStr::from_ptr(host.as_ptr()) }.to_string_lossy().into_owned();
    (!name.is_empty() && name != ip).then_some(name)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn addresses_split_into_ip_device_and_port() {
        assert_eq!(split_addr("100.64.0.11:443"), ("100.64.0.11".into(), String::new(), 443));
        assert_eq!(split_addr("[fd7a:115c:a1e0::1]:2422"), ("fd7a:115c:a1e0::1".into(), String::new(), 2422));
        assert_eq!(split_addr("127.0.0.53%lo:53"), ("127.0.0.53".into(), "lo".into(), 53));
        assert_eq!(split_addr("*:22"), ("*".into(), String::new(), 22));
        assert_eq!(split_addr("[::ffff:192.168.1.5]:80").0, "192.168.1.5");
    }

    #[test]
    fn listening_sockets_become_one_row_per_service() {
        let text = "tcp LISTEN 0 128 0.0.0.0:2422 0.0.0.0:*\n\
                    tcp LISTEN 0 128 [::]:2422 [::]:*\n\
                    udp UNCONN 0 0 0.0.0.0:21027 0.0.0.0:* users:((\"syncthing\",pid=2600,fd=22))\n\
                    udp UNCONN 0 0 0.0.0.0:45000 0.0.0.0:*\n\
                    tcp LISTEN 0 4096 127.0.0.1:8384 0.0.0.0:* users:((\".syncthing-wrapp\",pid=2600,fd=9))\n";
        let l = parse_listen(text);
        assert_eq!(l.iter().filter(|x| x.port == 2422).count(), 1, "v4 and v6 are one row");
        assert!(l.iter().all(|x| x.port != 45000), "a UDP client socket is not a service");
        let ui = l.iter().find(|x| x.port == 8384).unwrap();
        assert_eq!(ui.scope, "local");
        assert_eq!(ui.process, "syncthing");
        assert_eq!(l.iter().find(|x| x.port == 21027).unwrap().scope, "all");
    }

    #[test]
    fn the_wifi_in_use_is_told_from_the_ones_nearby() {
        let on = parse_wifi("no:wlp0s20f3:Neighbour\nyes:wlp0s20f3:Home\\: 5G\\\\\nno:wlp0s20f3:\nyes:wlan1:\n");
        assert_eq!(on, HashMap::from([("wlp0s20f3".to_string(), "Home: 5G\\".to_string())]));
    }

    #[test]
    fn neighbours_come_from_the_arp_table() {
        let route = "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\nwlp0s20f3\t00000000\t0101A8C0\t0003\t0\t0\t600\t00000000\nwlp0s20f3\t0001A8C0\t00000000\t0001\t0\t0\t600\t00FFFFFF\n";
        let routers = gateways(route);
        assert!(routers.contains("192.168.1.1"));
        let arp = "IP address       HW type     Flags       HW address            Mask     Device\n\
                   192.168.1.1      0x1         0x2         6c:11:ba:a1:1e:e7     *        wlp0s20f3\n\
                   192.168.1.77     0x1         0x0         00:00:00:00:00:00     *        wlp0s20f3\n\
                   172.17.0.2       0x1         0x2         02:42:ac:11:00:02     *        docker0\n\
                   192.168.1.20     0x1         0x2         FA:81:2D:E8:F8:C4     *        wlp0s20f3\n";
        let n = parse_arp(arp, &routers);
        assert_eq!(n.len(), 2, "an unanswered address and a container's are left out");
        assert!(n[0].router && !n[1].router);
        assert_eq!(n[1].mac, "fa:81:2d:e8:f8:c4");
    }

    #[test]
    fn established_connections_carry_bytes_and_direction() {
        let text = "0      0      192.168.1.149:33036   140.82.114.25:443   users:((\".zen-beta-wrapp\",pid=4059073,fd=59))\n\
                    \t cubic wscale:10,10 rto:412 bytes_sent:4651 bytes_acked:4652 bytes_received:4388 segs_out:31\n\
                    0      0      100.64.0.12:2422   100.64.0.11:51234\n\
                    \t cubic bytes_acked:100 bytes_received:200\n\
                    0      0      127.0.0.1:5000   127.0.0.1:6000\n";
        let listening: HashSet<u16> = [2422].into_iter().collect();
        let c = parse_established(text, &listening);
        assert_eq!(c.len(), 2, "loopback to loopback is left out");
        assert_eq!(c[0].process, "zen-beta");
        assert_eq!((c[0].sent, c[0].recv), (4652, 4388));
        assert_eq!(c[0].dir, "out");
        assert_eq!(c[1].dir, "in");
    }
}
