// android — a phone, as the screen sees every other machine.
//
// A phone runs no matrix and no NixOS: Nixup (once Seraph) configures it,
// and nothing built here can be installed on it (Nixup only fetches what
// cache.nixos.org has). So its agent (agent/android.sh) is a script that
// runs Android's own commands and sends what they print. This turns that
// output into the messages a NixOS agent sends — Sys, Procs, Net, Units,
// Sessions, Tailscale, Places, Downloads, Syncthing, records — with the
// same parsers (agent/sys.rs, agent/net.rs), so every tab shows the phone
// in full.
//
// It also answers what the screen asks a machine: `health` and `shield`,
// with the checks that mean something on a phone — Nixup's services and
// builds, SELinux, the security patch, verified boot, encryption, root
// (Magisk) and who has it, adb on the network, what listens where (a phone
// has no firewall), Tailscale, storage and the battery.
//
// What Android says and where (all of it sent by android.sh):
//   processes      ps -A as root, in Android's own view: every process of the
//                  phone with its command line (CPU time, so a rate between
//                  two samples), each named for its app (its uid) or the
//                  Nixup service that started it (its parents)
//   sockets        ss -tinpe / -tulnpe as root, with each socket's uid: the app
//   services       Nixup's units: /data/adb/nixup/units/<name>/
//   builds         /data/adb/nixup/apply.log ("Generation N")
//   disks          the phone's storage (/data/media/0) and each SD card
//                  (/mnt/media_rw/<id>), named as the sync config names
//                  them (/storage/emulated/0, /storage/<id>)
//   logins         sshd's log. It has no dates: lines are dated when they
//                  arrive, and the ones already there are only counted. Every
//                  login comes from 127.0.0.1, because Nixup's Tailscale
//                  (userspace) passes tailnet connections on to sshd there.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::time::Instant;

use serde_json::{Value, json};

use crate::agent::extras::TailscaleRates;
use crate::agent::net::{self, Resolver};
use crate::agent::procs::{classify, clean_name};
use crate::agent::sys::{SysCollector, SysTexts};
use crate::proto::*;
use crate::util::{self, now};

#[derive(Default)]
struct Facts {
    at: f64,
    props: HashMap<String, String>,
    selinux: String,
    magisk: String,
    /// (uid, allowed)
    policies: Vec<(u32, bool)>,
    sshd: HashMap<String, String>,
    keys: Vec<KeyFile>,
    /// The manager's module (Nixup, or Seraph before it): name, version,
    /// generation, its data folder.
    manager: HashMap<String, String>,
    battery: HashMap<String, String>,
    settings: HashMap<String, String>,
    /// su refused root (what it said): nothing root reads came back.
    noroot: Option<String>,
}

#[derive(Default)]
struct Logins {
    accepted: u64,
    failed: u64,
    invalid: u64,
    probes: u64,
    users: BTreeSet<String>,
    last: f64,
}

pub struct Android {
    host: String,
    sys: SysCollector,
    disks: Vec<Disk>,
    ps_prev: HashMap<u32, f64>,
    ps_prev_t: Option<Instant>,
    busy: HashMap<u32, u32>,
    packages: HashMap<u32, String>,
    facts: Facts,
    ts: TailscaleRates,
    tailscale: Option<Tailscale>,
    units: Vec<Unit>,
    /// A service's main and supervisor process, by pid: what its other
    /// processes descend from.
    unit_pids: HashMap<u32, String>,
    /// Each process's command line, by pid, as last read.
    args: HashMap<u32, String>,
    /// The SSH users' uids (Nixup gives them its app's uid): their names.
    login_uids: HashMap<u32, String>,
    listen: Vec<Listen>,
    links: Vec<(String, bool)>,
    /// The Wi-Fi it is on, by name.
    wifi: String,
    /// The DNS servers its apps ask.
    dns: Vec<String>,
    /// (address, mac, interface, state)
    neigh: Vec<(String, String, String, String)>,
    /// (router address, interface)
    routers: Vec<(String, String)>,
    /// The storage folders' top folders, by the path the config names.
    folders: HashMap<String, Vec<String>>,
    sessions: Vec<Session>,
    logins: Logins,
    /// Who the tailnet's rules kept out: when, from where, to which socket.
    knocks: Vec<(f64, String, std::net::SocketAddr)>,
    partial: HashMap<String, String>,
    backlog_done: bool,
    slow_at: f64,
    resolver: Resolver,
    last_build: Option<(f64, String, bool, String)>,
    /// Where the Commands tab's switches are (android.sh's "state", as
    /// key=value), and when that came.
    switches: HashMap<String, String>,
    switches_at: f64,
}

/// "@@name args" splits the text into sections: (header, body).
fn sections(text: &str) -> Vec<(String, String)> {
    let mut out: Vec<(String, String)> = Vec::new();
    for line in text.split_inclusive('\n') {
        if let Some(h) = line.strip_prefix("@@") {
            out.push((h.trim().to_string(), String::new()));
        } else if let Some(last) = out.last_mut() {
            last.1.push_str(line);
        }
    }
    out
}

/// [[dd-]hh:]mm:ss[.hh] as seconds: toybox ps's TIME+ and ELAPSED.
fn clock_secs(s: &str) -> f64 {
    let (days, rest) = match s.split_once('-') {
        Some((d, r)) => (d.parse::<f64>().unwrap_or(0.0), r),
        None => (0.0, s),
    };
    let mut total = 0.0;
    for part in rest.split(':') {
        total = total * 60.0 + part.parse::<f64>().unwrap_or(0.0);
    }
    days * 86400.0 + total
}

/// "2026-11-02 19:24:42" (the phone's local time) as epoch seconds.
fn local_epoch(date: &str, time: &str) -> Option<f64> {
    use chrono::{Local, NaiveDateTime, TimeZone};
    let t = NaiveDateTime::parse_from_str(&format!("{date} {time}"), "%Y-%m-%d %H:%M:%S").ok()?;
    Local.from_local_datetime(&t).earliest().map(|d| d.timestamp() as f64)
}

/// "2026/12/28 14:02:11 Drop: TCP{100.64.0.14:40000 > 100.64.0.13:2422} 60 no
/// rules matched": a connection the tailnet's rules do not allow, as
/// tailscaled writes it: when (None without a date), from where, which port.
fn dropped(line: &str) -> Option<(Option<f64>, String, std::net::SocketAddr)> {
    let (head, rest) = line.split_once("Drop: ")?;
    let (from, to) = rest.strip_prefix("TCP{").or_else(|| rest.strip_prefix("UDP{"))?.split('}').next()?.split_once(" > ")?;
    let (from, to): (std::net::SocketAddr, std::net::SocketAddr) = (from.parse().ok()?, to.parse().ok()?);
    let mut words = head.split_whitespace();
    let at = words.next().zip(words.next()).and_then(|(day, time)| local_epoch(&day.replace('/', "-"), time));
    Some((at, from.ip().to_string(), to))
}

/// The phone's apps as its config names them (`com.aurora.store   # Aurora
/// Store` in modules/android/apps), from MATRIX_ANDROID_APPS.
fn configured_apps() -> &'static HashMap<String, String> {
    static APPS: std::sync::OnceLock<HashMap<String, String>> = std::sync::OnceLock::new();
    APPS.get_or_init(|| {
        std::env::var("MATRIX_ANDROID_APPS")
            .ok()
            .and_then(|p| std::fs::read_to_string(p).ok())
            .and_then(|t| serde_json::from_str(&t).ok())
            .unwrap_or_default()
    })
}

/// An app as a person knows it: the config's name for it, or a well-known
/// one, or the part of its package name that says what it is
/// (com.android.chrome -> chrome).
pub fn app_name(package: &str) -> String {
    if let Some(n) = configured_apps().get(package) {
        // "Termux: terminal" -> "Termux": the name, not what follows it.
        let short = [": ", " — ", " - ", " ("].iter().fold(n.as_str(), |acc, sep| acc.split(sep).next().unwrap_or(acc));
        return short.trim().to_string();
    }
    const NAMES: [(&str, &str); 18] = [
        ("org.thoughtcrime.securesms", "signal"),
        ("com.termux", "termux"),
        ("com.whatsapp", "whatsapp"),
        ("im.vector.app", "element"),
        ("io.element.android.x", "element x"),
        ("org.mozilla.fennec_fdroid", "fennec"),
        ("org.mozilla.firefox", "firefox"),
        ("com.tailscale.ipn", "tailscale"),
        ("com.nextcloud.client", "nextcloud"),
        ("org.kde.kdeconnect_tp", "kde connect"),
        ("com.github.catfriend1.syncthingandroid", "syncthing"),
        ("org.localsend.localsend_app", "localsend"),
        ("at.bitfire.davdroid", "davx5"),
        ("dev.seraph.manager", "seraph"),
        ("com.zorinos.zorin_connect", "zorin connect"),
        ("com.termux.api", "termux:api"),
        ("com.machiav3lli.backup", "neo backup"),
        ("com.aurora.store", "aurora store"),
    ];
    if let Some((_, n)) = NAMES.iter().find(|(p, _)| *p == package) {
        return n.to_string();
    }
    let parts: Vec<&str> = package.split('.').collect();
    let generic = ["android", "app", "apps", "mobile", "client", "free", "pro", "lite", "module", "service", "provider"];
    let mut name = parts.last().copied().unwrap_or(package);
    if generic.contains(&name) && parts.len() >= 2 {
        name = parts[parts.len() - 2];
    }
    name.to_string()
}

impl Android {
    pub fn new(host: &str) -> Self {
        Android {
            host: host.to_string(),
            sys: SysCollector::new(),
            disks: Vec::new(),
            ps_prev: HashMap::new(),
            ps_prev_t: None,
            busy: HashMap::new(),
            packages: HashMap::new(),
            facts: Facts::default(),
            ts: TailscaleRates::default(),
            tailscale: None,
            units: Vec::new(),
            unit_pids: HashMap::new(),
            args: HashMap::new(),
            login_uids: HashMap::new(),
            listen: Vec::new(),
            links: Vec::new(),
            wifi: String::new(),
            dns: Vec::new(),
            neigh: Vec::new(),
            routers: Vec::new(),
            folders: HashMap::new(),
            sessions: Vec::new(),
            logins: Logins::default(),
            knocks: Vec::new(),
            partial: HashMap::new(),
            backlog_done: false,
            slow_at: 0.0,
            resolver: Resolver::start(),
            last_build: None,
            switches: HashMap::new(),
            switches_at: 0.0,
        }
    }

    /// When the phone last said where its switches are.
    pub fn switches_at(&self) -> f64 {
        self.switches_at
    }

    pub fn facts_at(&self) -> f64 {
        self.facts.at
    }

    /// When the last round of processes, sockets and services came in.
    pub fn slow_at(&self) -> f64 {
        self.slow_at
    }

    /// Who a uid is: root, one of Android's own accounts, or the app it was
    /// given to.
    fn owner(&self, uid: u32) -> String {
        const AIDS: [(u32, &str); 22] = [
            (1001, "radio"), (1002, "bluetooth"), (1003, "graphics"), (1004, "input"), (1005, "audio"),
            (1006, "camera"), (1007, "log"), (1010, "wifi"), (1013, "media"), (1016, "vpn"),
            (1017, "keystore"), (1020, "mdns"), (1021, "gps"), (1023, "media_rw"), (1027, "nfc"),
            (1036, "logd"), (1041, "audioserver"), (1046, "mediacodec"), (1047, "cameraserver"),
            (1066, "statsd"), (1069, "lmkd"), (1073, "network stack"),
        ];
        if let Some((_, n)) = AIDS.iter().find(|(u, _)| *u == uid) {
            return n.to_string();
        }
        match uid {
            0 => "root".into(),
            1000 => "system".into(),
            2000 => "shell".into(),
            9999 => "nobody".into(),
            u if u >= 10000 => self.packages.get(&(u % 100_000)).map(|p| app_name(p)).unwrap_or_else(|| format!("app {u}")),
            u => format!("uid {u}"),
        }
    }

    pub fn feed(&mut self, part: &str, text: &str) -> Vec<Msg> {
        let secs = sections(text);
        match part {
            "fast" => vec![Msg::Sys(self.fast(&secs))],
            "slow" => self.slow(&secs),
            "facts" => self.facts(&secs),
            "state" => {
                let body = secs.iter().find(|(h, _)| h == "settings").map(|(_, b)| b.as_str()).unwrap_or("");
                self.switches = body.lines().filter_map(|l| l.split_once('=')).map(|(k, v)| (k.trim().to_string(), v.trim().to_string())).collect();
                self.switches_at = now();
                Vec::new()
            }
            _ => Vec::new(),
        }
    }

    // --- fast: the machine's counters ------------------------------------------------

    fn fast(&mut self, secs: &[(String, String)]) -> Sys {
        let get = |n: &str| secs.iter().find(|(h, _)| h == n).map(|(_, b)| b.clone()).unwrap_or_default();
        let texts = SysTexts {
            uptime: get("uptime"),
            loadavg: get("loadavg"),
            stat: get("stat"),
            meminfo: get("meminfo"),
            diskstats: get("diskstats"),
            netdev: get("netdev"),
        };
        let mut s = self.sys.parse(&texts);
        s.disks = self.disks.clone();
        (s.temp, s.gpu_temp) = thermal(&get("thermal"));
        s.battery = power(&get("power"));
        if s.battery.is_some() {
            s.battery_temp = self.facts.battery.get("temperature").and_then(|v| crate::agent::sys::battery_celsius(v));
        }
        // wlan0 is the one that joins networks; the others are its hotspot's.
        if let Some(n) = s.nets.iter_mut().find(|n| n.name == "wlan0") {
            n.ssid = self.wifi.clone();
        }
        s.dns = self.dns.clone();
        s.privacy = self.vpn().map(|card| Privacy { vpn: card.to_string(), vpn_iface: card.to_string(), vpn_via: "direct".into(), ..Default::default() });
        s
    }

    /// The network card of the VPN an app has up.
    fn vpn(&self) -> Option<&str> {
        self.links.iter().find(|(n, up)| *up && ["tun", "ppp", "wg", "ipsec"].iter().any(|p| n.starts_with(p))).map(|(n, _)| n.as_str())
    }

    // --- slow: processes, sockets, services, logs --------------------------------------

    fn slow(&mut self, secs: &[(String, String)]) -> Vec<Msg> {
        let mut out = Vec::new();
        let mut ps_text = String::new();
        let mut est = String::new();
        let mut lis = String::new();
        let mut folders_read = false;
        // Which processes live: a service's main and supervisor process
        // count as running only if they are among them.
        let alive: HashSet<u32> = secs
            .iter()
            .find(|(h, _)| h == "ps")
            .map(|(_, b)| b.lines().skip(1).filter_map(|l| l.split_whitespace().next()?.parse().ok()).collect())
            .unwrap_or_default();
        for (h, body) in secs {
            let mut words = h.split_whitespace();
            match words.next().unwrap_or("") {
                "ps" => ps_text = body.clone(),
                "args" => {
                    // Command lines, kept until the next time they are read.
                    self.args = body
                        .lines()
                        .skip(1)
                        .filter_map(|l| {
                            let l = l.trim_start();
                            let (pid, rest) = l.split_once(char::is_whitespace)?;
                            Some((pid.parse().ok()?, rest.trim().to_string()))
                        })
                        .collect();
                }
                "ss-est" => est = body.clone(),
                "ss-listen" => lis = body.clone(),
                "units" => {
                    let (u, pids) = units(body, &alive);
                    self.units = u;
                    self.unit_pids = pids;
                }
                "disks" => self.disks = stat_disks(body),
                "links" => self.links = links(body),
                "wifi" => self.wifi = wifi(body),
                "networks" => self.dns = dns_servers(body),
                "neigh" => self.neigh = neigh(body),
                "route" => self.routers = routes(body),
                "downloads" => out.push(Msg::Downloads(downloads(body))),
                "folders" => {
                    self.folders = by_place(body).into_iter().map(|(p, lines)| (p, lines.into_iter().filter(|n| !n.starts_with('.') && n != "LOST.DIR").collect())).collect();
                    folders_read = true;
                }
                "log" => {
                    let name = words.next().unwrap_or("").to_string();
                    let first = words.next() == Some("1");
                    out.extend(self.log(&name, first, body));
                }
                "tailscale" => {
                    let v: Option<Value> = serde_json::from_str(body.trim()).ok();
                    if v.is_some() {
                        let t = self.ts.parse(v.as_ref());
                        self.tailscale = Some(t.clone());
                        out.push(Msg::Tailscale(t));
                    }
                }
                _ => {}
            }
        }

        // Sockets, each with the app it belongs to — when this round has
        // them: a round that lacks a section leaves what is known alone.
        let has_ss = secs.iter().any(|(h, _)| h == "ss-listen" || h == "ss-est");
        let listen = if has_ss { net::parse_listen(&lis) } else { self.listen.clone() };
        let tcp: HashSet<u16> = listen.iter().filter(|l| l.proto == "tcp").map(|l| l.port).collect();
        let mut conns = net::parse_established(&est, &tcp);
        for c in conns.iter_mut() {
            if c.uid >= 10000 && (c.process.is_empty() || c.process.contains('.')) {
                c.process = self.owner(c.uid);
            }
            if !util::is_tailnet(&c.rip) && !util::is_private(&c.rip) && !util::is_loopback(&c.rip) {
                c.rname = self.resolver.lookup(&c.rip).unwrap_or_default();
            }
        }
        let mut listen = listen;
        for l in listen.iter_mut() {
            // A native program run by an app (Termux's mpd) keeps its own
            // name; an app's own process is named for the app.
            if l.uid >= 10000 && (l.process.is_empty() || l.process.contains('.')) {
                l.process = self.owner(l.uid);
            }
        }
        // DHCP's client ports are the phone asking for an address.
        listen.retain(|l| !(l.proto == "udp" && (l.port == 68 || l.port == 546)));
        if has_ss {
            self.listen = listen.clone();
            let neigh = self
                .neigh
                .iter()
                .filter(|(_, mac, dev, _)| !mac.is_empty() && net::lan_iface(dev))
                .map(|(ip, mac, dev, state)| Neigh {
                    ip: ip.clone(),
                    mac: mac.to_lowercase(),
                    dev: dev.clone(),
                    state: state.to_lowercase(),
                    router: self.routers.iter().any(|(r, d)| r == ip && d == dev),
                })
                .collect();
            out.push(Msg::Net(Net { conns, listen, neigh }));
        }

        if !ps_text.is_empty() {
            out.push(Msg::Procs(self.procs(&ps_text)));
            out.push(Msg::Sessions(Sessions { items: self.sessions.clone(), keys: self.facts.keys.clone() }));
        }
        if folders_read {
            out.push(Msg::Places(self.places()));
        }
        if secs.iter().any(|(h, _)| h == "units") {
            let failed = self.units.iter().filter(|u| u.active == "failed").cloned().collect();
            out.push(Msg::Units(Units { units: self.units.clone(), failed, timers: Vec::new() }));
        }
        if secs.iter().any(|(h, _)| h == "units") {
            self.slow_at = now();
        }
        if !self.backlog_done && secs.iter().any(|(h, _)| h.starts_with("log ")) {
            self.backlog_done = true;
            out.push(Msg::BacklogDone(BacklogDone { kinds: vec!["build".into(), "system".into(), "login".into()] }));
        }
        out
    }

    /// `ps -A -o PID,PPID,UID,RSS,TIME+,ETIME,NAME`: every process, with
    /// its command line as last read (ARGS) while it is the same program.
    fn procs(&mut self, text: &str) -> Procs {
        let t = Instant::now();
        let dt = self.ps_prev_t.map(|p| t.duration_since(p).as_secs_f64()).unwrap_or(0.0);
        self.ps_prev_t = Some(t);
        struct P {
            pid: u32,
            ppid: u32,
            uid: u32,
            rss: u64,
            cpu: f32,
            age: f64,
            /// Its command line, as ps writes it (a program may rewrite it:
            /// "sshd-session: casey@notty").
            args: String,
        }
        let mut list: Vec<P> = Vec::new();
        let mut next = HashMap::new();
        for line in text.lines().skip(1) {
            let f: Vec<&str> = line.split_whitespace().collect();
            if f.len() < 7 {
                continue;
            }
            let Ok(pid) = f[0].parse::<u32>() else { continue };
            let ppid: u32 = f[1].parse().unwrap_or(0);
            // Kernel threads: [kworker/0:1] and the like.
            if ppid == 2 || pid == 2 || f[6].starts_with('[') {
                continue;
            }
            let time = clock_secs(f[4]);
            let cpu = match self.ps_prev.get(&pid) {
                Some(prev) if dt > 0.0 => ((time - prev).max(0.0) / dt * 100.0) as f32,
                _ => 0.0,
            };
            next.insert(pid, time);
            let name = f[6..].join(" ");
            let first = |s: &str| util::base(s.split_whitespace().next().unwrap_or("")).to_string();
            let args = match self.args.get(&pid) {
                Some(a) if *a == name || first(a) == first(&name) => a.clone(),
                _ => name,
            };
            list.push(P {
                pid,
                ppid,
                uid: f[2].parse().unwrap_or(0),
                rss: f[3].parse::<u64>().unwrap_or(0) * 1024,
                cpu,
                age: clock_secs(f[5]),
                args,
            });
        }
        self.ps_prev = next;

        // The Nixup service each process runs under: the nearest of its
        // parents that is a service's main or supervisor process.
        let parent: HashMap<u32, u32> = list.iter().map(|p| (p.pid, p.ppid)).collect();
        let unit_of = |pid: u32| -> String {
            let mut cur = pid;
            for _ in 0..32 {
                if let Some(u) = self.unit_pids.get(&cur) {
                    return u.clone();
                }
                match parent.get(&cur) {
                    Some(&pp) if pp > 1 && pp != cur => cur = pp,
                    _ => break,
                }
            }
            String::new()
        };

        // Who is logged in over SSH: each "sshd-session: user@tty" process
        // that runs as that user (its [postauth] twin runs as root).
        self.sessions = list
            .iter()
            .filter(|p| p.uid != 0 && p.args.starts_with("sshd-session: ") && p.args.contains('@'))
            .map(|p| {
                let rest = p.args.trim_start_matches("sshd-session: ");
                let (user, tty) = rest.split_once('@').unwrap_or((rest, ""));
                Session {
                    id: p.pid.to_string(),
                    user: user.to_string(),
                    remote: true,
                    from: "tailnet".into(),
                    service: "sshd".into(),
                    tty: if tty == "notty" { String::new() } else { tty.to_string() },
                    seat: String::new(),
                    class: "user".into(),
                    state: "active".into(),
                    since: Some(now() - p.age),
                }
            })
            .collect();

        for p in list.iter().filter(|p| p.uid >= 10000 && p.args.starts_with("sshd-session: ") && p.args.contains('@')) {
            let user = p.args.trim_start_matches("sshd-session: ").split('@').next().unwrap_or("").to_string();
            self.login_uids.insert(p.uid, user);
        }

        // A process as a person knows it: an app's says its package
        // (com.android.chrome:sandboxed → chrome), a program its name.
        let program = |p: &P| -> String { util::base(p.args.split_whitespace().next().unwrap_or("")).to_string() };
        let display = |p: &P| -> String {
            let first = p.args.split_whitespace().next().unwrap_or("");
            if p.args.starts_with("sshd-session: ") {
                p.args.clone()
            } else if p.uid >= 10000 && first.contains('.') && !first.starts_with('.') && !first.contains('/') {
                app_name(first.split(':').next().unwrap_or(first))
            } else {
                clean_name(&program(p))
            }
        };

        list.sort_by(|a, b| b.cpu.partial_cmp(&a.cpu).unwrap_or(std::cmp::Ordering::Equal).then(b.rss.cmp(&a.rss)));
        // A process of the SSH user is that user's, not its uid's app's.
        let user_of = |uid: u32| self.login_uids.get(&uid).cloned().unwrap_or_else(|| self.owner(uid));
        let proc_of = |p: &P| Proc {
            pid: p.pid,
            user: user_of(p.uid),
            name: display(p),
            cmd: util::trunc(&p.args, 160),
            cpu: p.cpu,
            rss: p.rss,
            age: p.age,
            unit: unit_of(p.pid),
        };
        let all: Vec<Proc> = list.iter().map(proc_of).collect();
        let top: Vec<Proc> = all.iter().take(14).cloned().collect();

        let mut busy_next = HashMap::new();
        let mut jobs = Vec::new();
        for p in &list {
            let streak = if p.cpu > 60.0 { self.busy.get(&p.pid).copied().unwrap_or(0) + 1 } else { 0 };
            if streak > 0 {
                busy_next.insert(p.pid, streak);
            }
            let name = clean_name(&program(p));
            let argv: Vec<String> = p.args.split_whitespace().map(String::from).collect();
            if let Some((kind, label, cmd)) = classify(&name, &|| argv.clone(), p.age, p.cpu, streak) {
                let label = if kind == "busy" { format!("{} is using {:.0}% CPU", display(p), p.cpu) } else { label };
                jobs.push(Job { pid: p.pid, kind: kind.into(), label, cmd, user: self.owner(p.uid), cpu: p.cpu, age: p.age });
            }
        }
        self.busy = busy_next;
        let mut seen = HashSet::new();
        jobs.retain(|j| seen.insert((j.kind.clone(), j.label.clone())));
        jobs.truncate(24);
        Procs { top, jobs, all }
    }

    /// The phone's storage and SD cards, with their top folders.
    fn places(&self) -> Places {
        let items = self
            .disks
            .iter()
            .map(|d| {
                let (path, kind, label) = if d.mount == "/storage/emulated" {
                    ("/storage/emulated/0".to_string(), "phone", "phone storage")
                } else {
                    (d.mount.clone(), "sd", "SD card")
                };
                Place { folders: self.folders.get(&path).cloned().unwrap_or_default(), path, kind: kind.into(), label: label.into(), mounted: true, total: d.total, used: d.used }
            })
            .collect();
        Places { items }
    }

    // --- logs ------------------------------------------------------------------------

    /// Complete lines of a log's new bytes; a cut-off last line waits for
    /// the rest.
    fn lines(&mut self, name: &str, first: bool, body: &str) -> Vec<String> {
        let mut text = if first { String::new() } else { self.partial.remove(name).unwrap_or_default() };
        text.push_str(body);
        let mut lines: Vec<String> = text.split('\n').map(String::from).collect();
        let rest = lines.pop().unwrap_or_default();
        if !rest.is_empty() {
            self.partial.insert(name.to_string(), rest);
        }
        // A backlog starts mid-line: drop the piece before the first break.
        if first && body.len() >= 16384 && !lines.is_empty() {
            lines.remove(0);
        }
        lines.into_iter().filter(|l| !l.trim().is_empty()).collect()
    }

    fn log(&mut self, name: &str, first: bool, body: &str) -> Vec<Msg> {
        let lines = self.lines(name, first, body);
        let mut out = Vec::new();
        let rec = |kind: &str, backlog: bool, epoch: f64, service: &str, command: &str, status: &str, name: &str, log: &str, data: &str| {
            Msg::Rec(Rec {
                kind: kind.into(),
                backlog,
                r: json!({
                    "host": "", "service": service, "command": command, "status": status,
                    "name": if name.is_empty() { Value::Null } else { json!(name) },
                    "log": if log.is_empty() { Value::Null } else { json!(log) },
                    "data": if data.is_empty() { Value::Null } else { json!(data) },
                    "epoch": format!("{}", epoch as i64),
                }),
            })
        };
        let since = now() - 2.0 * 86400.0;
        if name == "apply" {
            // "2026-11-02 19:24:42 [ssh] Generation 65": a build that worked.
            // A failed one ends with the module's own words for it.
            for line in &lines {
                let f: Vec<&str> = line.splitn(4, ' ').collect();
                if f.len() < 4 {
                    continue;
                }
                let Some(t) = local_epoch(f[0], f[1]) else { continue };
                let via = f[2].trim_matches(|c| c == '[' || c == ']');
                let msg = f[3];
                if let Some(g) = msg.strip_prefix("Generation ") {
                    self.last_build = Some((t, g.trim().to_string(), true, via.to_string()));
                    if !first || t >= since {
                        out.push(rec("build", first, t, "seraph", "build", "success", &format!("generation {}", g.trim()), "", &format!("generation={} via={via}", g.trim())));
                    }
                } else if msg.contains("nothing was changed") || msg.contains("stopped partway") {
                    self.last_build = Some((t, String::new(), false, msg.to_string()));
                    if !first || t >= since {
                        out.push(rec("build", first, t, "seraph", "build", "fail", "", msg, &format!("via={via}")));
                    }
                }
            }
        } else if name == "sshd" {
            for line in &lines {
                let line = line.replace("127.0.0.1", "tailnet");
                let kind = if line.starts_with("Accepted ") {
                    "accepted"
                } else if line.starts_with("Failed ") && line.contains("invalid user") || line.starts_with("Invalid user ") {
                    "invalid"
                } else if line.starts_with("Failed ") {
                    "failed"
                } else if line.contains("[preauth]") {
                    "probe"
                } else {
                    continue;
                };
                // Already there when the screen came: counted, not dated.
                match kind {
                    "accepted" => {
                        self.logins.accepted += 1;
                        if let Some(u) = line.split(" for ").nth(1).and_then(|r| r.split_whitespace().next()) {
                            self.logins.users.insert(u.to_string());
                        }
                    }
                    "invalid" => {
                        self.logins.invalid += 1;
                        if let Some(u) = line.split("nvalid user ").nth(1).and_then(|r| r.split_whitespace().next()) {
                            self.logins.users.insert(u.to_string());
                        }
                    }
                    "failed" => self.logins.failed += 1,
                    _ => self.logins.probes += 1,
                }
                if !first {
                    self.logins.last = now();
                    let status = if kind == "accepted" { "success" } else if kind == "probe" { "warn" } else { "fail" };
                    out.push(rec("login", false, now(), "sshd", "sshd", status, "", &line, ""));
                }
            }
        } else if name == "password" {
            // password-watch's records (modules/android/services/password-watch), already in
            // every machine's shape: a wrong PIN, or a fingerprint the phone did not know.
            for line in &lines {
                let Ok(mut r) = serde_json::from_str::<Value>(line) else { continue };
                let t = r["epoch"].as_str().and_then(|e| e.parse::<f64>().ok()).unwrap_or(0.0);
                if first && t < since {
                    continue;
                }
                r["host"] = json!("");
                out.push(Msg::Rec(Rec { kind: "password".into(), backlog: first, r }));
            }
        } else if name == "magisk" {
            // "12-28 14:02:11.123  1234  1240 W : su: request rejected (10355)":
            // an app (by its uid) that asked for root and did not get it.
            for line in &lines {
                let Some(uid) = line.split("su: request rejected (").nth(1).and_then(|r| r.split(')').next()).and_then(|u| u.parse::<u32>().ok()) else { continue };
                let mut f = line.split_whitespace();
                let (day, time) = (f.next().unwrap_or(""), f.next().unwrap_or("").split('.').next().unwrap_or(""));
                // It writes no year: this one, or the last for a day still to come.
                let year = chrono::Datelike::year(&chrono::Local::now());
                let Some(t) = [year, year - 1].iter().filter_map(|y| local_epoch(&format!("{y}-{day}"), time)).find(|t| *t < now() + 86400.0) else { continue };
                if !first || t >= since {
                    out.push(rec("root", first, t, "magisk", "su", "fail", &self.owner(uid), "asked for root, and Magisk refused", &format!("uid={uid}")));
                }
            }
        } else if let Some(unit) = name.strip_prefix("unit-") {
            if unit == "tailscaled" {
                // Without a date, only a line that just came has a time.
                self.knocks.extend(lines.iter().filter_map(|l| dropped(l)).filter_map(|(at, ip, to)| Some((at.or((!first).then(now))?, ip, to))));
                let week = now() - 7.0 * 86400.0;
                self.knocks.retain(|k| k.0 > week);
            }
            // "2026-11-02 16:29:01 sshd: starting" / "…: stopped (1)" from
            // Nixup's supervisor; "2026-11-02 20:17:05 tailscaled-up" when
            // a oneshot ran.
            for line in &lines {
                let f: Vec<&str> = line.splitn(3, ' ').collect();
                if f.len() < 3 {
                    continue;
                }
                let Some(t) = local_epoch(f[0], f[1]) else { continue };
                if first && t < since {
                    continue;
                }
                let msg = f[2];
                let what = msg.split_once(": ").map(|x| x.1).unwrap_or("");
                let (status, log) = if what == "starting" {
                    ("started", "starting".to_string())
                } else if let Some(code) = what.strip_prefix("stopped (").and_then(|c| c.strip_suffix(')')) {
                    (if code == "0" { "success" } else { "fail" }, format!("stopped (exit {code})"))
                } else if msg.trim() == unit {
                    ("success", "ran".to_string())
                } else {
                    continue;
                };
                out.push(rec("system", first, t, "seraph", unit, status, unit, &log, ""));
            }
        }
        out
    }

    // --- facts ------------------------------------------------------------------------

    fn facts(&mut self, secs: &[(String, String)]) -> Vec<Msg> {
        let mut out = Vec::new();
        let kv = |body: &str, sep: char| -> HashMap<String, String> {
            body.lines()
                .filter_map(|l| l.split_once(sep))
                .map(|(k, v)| (k.trim().to_string(), v.trim().to_string()))
                .collect()
        };
        let mut f = Facts { at: now(), ..Default::default() };
        for (h, body) in secs {
            match h.as_str() {
                // getprop's "[key]: [value]" (or key=value).
                "props" => {
                    f.props = body
                        .lines()
                        .filter_map(|l| {
                            let l = l.trim();
                            match l.strip_prefix('[').and_then(|r| r.split_once("]: [")) {
                                Some((k, v)) => Some((k.to_string(), v.trim_end_matches(']').to_string())),
                                None => l.split_once('=').map(|(k, v)| (k.trim().to_string(), v.trim().to_string())),
                            }
                        })
                        .collect()
                }
                "selinux" => f.selinux = body.trim().to_string(),
                "noroot" => f.noroot = Some(body.trim().to_string()),
                "magisk" => f.magisk = body.trim().split(':').next().unwrap_or("").to_string(),
                "policies" => {
                    f.policies = body
                        .lines()
                        .filter_map(|l| {
                            let m: HashMap<&str, &str> = l.split('|').filter_map(|p| p.split_once('=')).collect();
                            Some((m.get("uid")?.parse().ok()?, m.get("policy").copied() == Some("2")))
                        })
                        .collect()
                }
                "packages" => {
                    let mut m = HashMap::new();
                    for l in body.lines() {
                        let Some(rest) = l.strip_prefix("package:") else { continue };
                        let mut parts = rest.split_whitespace();
                        let pkg = parts.next().unwrap_or("").to_string();
                        if let Some(uid) = parts.find_map(|p| p.strip_prefix("uid:")).and_then(|u| u.split(',').next()).and_then(|u| u.parse::<u32>().ok()) {
                            // Apps that share a uid (com.termux, com.termux.api)
                            // are named for the main one.
                            let keep = m.get(&uid).map(|old: &String| old.len() <= pkg.len()).unwrap_or(false);
                            if !keep {
                                m.insert(uid, pkg);
                            }
                        }
                    }
                    if !m.is_empty() {
                        self.packages = m;
                    }
                }
                "sshd" => {
                    f.sshd = body
                        .lines()
                        .filter_map(|l| {
                            let mut w = l.split_whitespace();
                            Some((w.next()?.to_lowercase(), w.collect::<Vec<_>>().join(" ")))
                        })
                        .collect()
                }
                "keys" => {
                    f.keys = body
                        .lines()
                        .filter_map(|l| {
                            let p: Vec<&str> = l.splitn(3, '|').collect();
                            (p.len() == 3).then(|| KeyFile { path: p[2].to_string(), count: p[1].parse().unwrap_or(0), mtime: p[0].parse().unwrap_or(0.0) })
                        })
                        .collect()
                }
                // "seraph": an agent from before Nixup.
                "manager" | "seraph" => f.manager = kv(body, '='),
                "syncthing" => {
                    if let Some(s) = syncthing_config(body) {
                        out.push(Msg::Syncthing(s));
                    }
                }
                "wifi" => self.wifi = wifi(body),
                "battery" => f.battery = kv(body, ':'),
                "settings" => f.settings = kv(body, '='),
                _ => {}
            }
        }
        self.facts = f;
        out
    }

    /// What manages the phone: "Nixup", or "Seraph" before it.
    pub fn manager(&self) -> String {
        match self.facts.manager.get("name") {
            Some(n) if !n.is_empty() => n.clone(),
            _ if self.facts.manager.get("data").is_some_and(|d| d.ends_with("seraph")) => "Seraph".into(),
            _ => "Nixup".into(),
        }
    }

    /// Where the manager keeps its services and logs on the phone.
    fn data_dir(&self) -> String {
        self.facts.manager.get("data").cloned().unwrap_or_else(|| "/data/adb/nixup".into())
    }

    // --- answers ------------------------------------------------------------------------

    pub fn reply(&self, id: u64, cmd: &str) -> Reply {
        let t = Instant::now();
        let data = match cmd {
            "health" => Ok(self.health()),
            "shield" => Ok(self.shield()),
            // Every process comes with each round already.
            "procs" => Ok(Value::Null),
            // The Commands tab's: what the phone can do, and where its switches are.
            "actions" if self.switches_at > 0.0 => Ok(crate::actions::android_listing(&self.switches)),
            "actions" => Err("the phone did not say where its switches are".to_string()),
            _ => Err(format!("a phone has no `matrix {cmd}`: its pairs and backups run on the machines (Sync tab)")),
        };
        match data {
            Ok(data) => Reply { id, cmd: cmd.into(), ok: true, data, err: String::new(), secs: t.elapsed().as_secs_f64() },
            Err(err) => Reply { id, cmd: cmd.into(), ok: false, data: Value::Null, err, secs: 0.0 },
        }
    }

    fn patch_days(&self) -> Option<i64> {
        let p = self.facts.props.get("ro.build.version.security_patch")?;
        let d = chrono::NaiveDate::parse_from_str(p, "%Y-%m-%d").ok()?;
        Some((chrono::Local::now().date_naive() - d).num_days())
    }

    fn root_apps(&self) -> Vec<(String, bool)> {
        self.facts.policies.iter().map(|(uid, allowed)| (self.owner(*uid), *allowed)).collect()
    }

    /// Listening sockets as security-manager's port rows: what each is,
    /// and whether something off the phone can reach it.
    fn port_rows(&self) -> Vec<Value> {
        self.listen
            .iter()
            .filter(|l| !(l.proto == "udp" && l.port >= 32768 && l.scope != "local"))
            .map(|l| {
                let what = if !l.process.is_empty() { l.process.clone() } else { util::port_name(l.port).to_string() };
                let (open, verdict) = match l.scope.as_str() {
                    // Nixup's Tailscale (userspace) passes the tailnet's
                    // connections on to 127.0.0.1, so loopback is the tailnet too.
                    "local" => (false, "this phone and the tailnet (Tailscale passes them on)".to_string()),
                    // uid 1001 is Android's radio: the modem's own daemons.
                    "all" if l.uid == 1001 => (true, "every address: the modem's own daemon, usually on mobile data only".to_string()),
                    "all" => (true, "open to the network the phone is on — a phone has no firewall".to_string()),
                    "lan" => (true, match l.addr.split_once('%') {
                        Some((_, dev)) => format!("open on {dev} only"),
                        None => format!("open on {}", l.addr),
                    }),
                    other => (false, other.to_string()),
                };
                json!({ "proto": l.proto, "address": l.addr, "port": l.port, "process": what, "scope": l.scope, "open": open, "verdict": verdict, "client": false, "uid": l.uid })
            })
            .collect()
    }

    fn shield(&self) -> Value {
        let ports = self.port_rows();
        // One line per open port, but a program with many (Android's modem
        // daemon, netmgrd, keeps dozens) as one line.
        let mut per: Vec<(String, Vec<String>)> = Vec::new();
        for p in ports.iter().filter(|p| p.get("open").and_then(|o| o.as_bool()) == Some(true)) {
            let what = util::field(p, "process");
            let port = format!("{} {}", util::field(p, "proto"), util::field(p, "port"));
            match per.iter_mut().find(|(w, _)| *w == what) {
                Some(e) => e.1.push(port),
                None => per.push((what, vec![port])),
            }
        }
        let open: Vec<String> = per
            .iter()
            .flat_map(|(what, ports)| {
                if ports.len() > 3 {
                    vec![format!("{what} ({} ports)", ports.len())]
                } else {
                    ports.iter().map(|p| if what.is_empty() { p.clone() } else { format!("{p} {what}") }).collect()
                }
            })
            .collect();
        let sshd = self.units.iter().find(|u| u.unit == "sshd");
        let ssh_port: Vec<u16> = self.facts.sshd.get("port").and_then(|p| p.parse().ok()).into_iter().collect();
        let ts = self.tailscale.as_ref();
        let general = json!({
            "host": self.host,
            "platform": "android",
            "firewall": { "enabled": false, "state": "none", "android": true },
            "ports": { "listening": ports.len(), "open": open },
            "ssh": {
                "enabled": sshd.is_some(),
                "state": sshd.map(|u| if u.sub == "running" { "active" } else { u.active.as_str() }).unwrap_or("missing"),
                "ports": ssh_port,
                "passwordLogin": self.facts.sshd.get("passwordauthentication").map(|v| v.eq_ignore_ascii_case("yes")).unwrap_or(false),
                "rootLogin": self.facts.sshd.get("permitrootlogin").cloned().unwrap_or_else(|| "no".into()),
                "listen": self.facts.sshd.get("listenaddress").cloned().unwrap_or_default(),
            },
            "logins24h": {
                "outsideSources": 0,
                "outsideFailed": 0,
                "failed": self.logins.failed + self.logins.invalid,
                "accepted": self.logins.accepted,
            },
            "vpn": match self.vpn() { Some(card) => json!({ "mode": "app", "interface": card }), None => json!({ "mode": "none" }) },
            "tailscale": match ts {
                Some(t) => json!({ "state": t.state, "ip": t.ip, "exitNode": "" }),
                None => json!({ "state": "not answering" }),
            },
            "watchers": self.units.iter().map(|u| json!({ "unit": u.unit, "state": if u.sub == "running" || u.sub == "exited" { "active" } else { u.active.as_str() } })).collect::<Vec<_>>(),
            "fileWatch": { "auditd": "off", "fctWatch": "off" },
            "antivirus": "off",
            "docker": { "enabled": false, "published": [] },
            "android": {
                "release": self.facts.props.get("ro.build.version.release"),
                "builtAt": self.last_build.as_ref().filter(|b| b.2).map(|b| b.0),
                "patch": self.facts.props.get("ro.build.version.security_patch"),
                "patchDays": self.patch_days(),
                "selinux": self.facts.selinux,
                "verifiedBoot": self.facts.props.get("ro.boot.verifiedbootstate"),
                "bootloaderLocked": self.facts.props.get("ro.boot.flash.locked").map(|v| v == "1"),
                "encrypted": self.facts.props.get("ro.crypto.state").map(|v| v == "encrypted"),
                "magisk": self.facts.magisk,
                "rootApps": self.root_apps().iter().filter(|(_, a)| *a).map(|(n, _)| n.clone()).collect::<Vec<_>>(),
                "adb": self.listen.iter().find(|l| l.port == 5555 && l.proto == "tcp").map(|l| l.scope.clone()),
                "wifi": self.wifi,
            },
        });
        let logins = json!({ "sources": if self.logins.accepted + self.logins.failed + self.logins.invalid + self.logins.probes == 0 { json!([]) } else {
            json!([{
                "ip": "tailnet", "class": "tailnet",
                "accepted": self.logins.accepted, "failed": self.logins.failed,
                "invalid": self.logins.invalid, "probes": self.logins.probes,
                "users": self.logins.users.iter().collect::<Vec<_>>(),
                "first": 0, "last": self.logins.last,
            }])
        }});
        #[derive(Default)]
        struct Knocks {
            last: f64,
            ports: BTreeMap<u16, u64>,
            destinations: BTreeSet<std::net::IpAddr>,
        }
        let mut knocked: BTreeMap<&str, Knocks> = BTreeMap::new();
        for (t, ip, to) in &self.knocks {
            let k = knocked.entry(ip).or_default();
            k.last = k.last.max(*t);
            *k.ports.entry(to.port()).or_default() += 1;
            k.destinations.insert(to.ip());
        }
        let knocks: Vec<Value> = knocked
            .iter()
            .map(|(ip, k)| json!({
                "ip": ip, "last": k.last,
                "links": k.destinations.iter().map(|dst| json!({"via": "tailnet", "dst": dst})).collect::<Vec<_>>(),
                "ports": k.ports.iter().map(|(p, n)| json!({ "port": p, "count": n })).collect::<Vec<_>>()
            }))
            .collect();
        let devices: Vec<Value> = self
            .neigh
            .iter()
            .filter(|(_, mac, dev, _)| !mac.is_empty() && net::lan_iface(dev))
            .map(|(ip, mac, _, _)| json!({ "mac": mac, "name": "", "ip": ip, "wifi": self.wifi, "first_seen": "", "last_seen": chrono::Local::now().to_rfc3339(), "last_host": self.host }))
            .collect();
        let root: Vec<Value> = self.root_apps().iter().map(|(n, a)| json!({ "app": n, "allowed": a })).collect();
        json!({ "general": general, "ports": ports, "logins": logins, "knocks": { "logged": true, "sources": knocks }, "sudo": { "uses": [] }, "devices": devices, "root": root, "errors": {} })
    }

    fn health(&self) -> Value {
        let mut rows: Vec<Value> = Vec::new();
        let mut row = |outcome: &str, service: &str, check: &str, detail: String| {
            rows.push(json!({ "outcome": outcome, "service": service, "check": check, "detail": detail }));
        };
        let f = &self.facts;
        let manager = self.manager();
        let svc = manager.to_lowercase();
        let data = self.data_dir();

        // Without root nothing below that root reads came back: one row
        // that says why, not a failure for each answer it did not give.
        let rootless = f.noroot.is_some();
        if let Some(why) = &f.noroot {
            let why = if why.is_empty() { "su gave nothing".to_string() } else { why.lines().next().unwrap_or("").to_string() };
            row("fail", "android", "root (Magisk)", format!("su gave no root to the SSH user ({why}): allow {manager}'s app in Magisk's Superuser list"));
        }

        // Nixup: the module, its last build, its services.
        match f.manager.get("version") {
            Some(v) => row("pass", &svc, "module installed", format!("version {v}")),
            None if rootless => row("skip", &svc, "module installed", "needs root".into()),
            None => row("fail", &svc, "module installed", format!("no {manager} module in /data/adb/modules")),
        }
        match &self.last_build {
            Some((t, g, true, via)) => row("pass", &svc, "last build", format!("generation {g}, {} through {via}", util::ago(*t))),
            Some((t, _, false, msg)) => row("fail", &svc, "last build", format!("{}: {msg}", util::ago(*t))),
            None => match f.manager.get("generation").filter(|g| !g.is_empty()) {
                Some(g) => row("pass", &svc, "last build", format!("generation {g}")),
                None => row("skip", &svc, "last build", "no build in the log".into()),
            },
        }
        for u in &self.units {
            let (o, d) = match (u.active.as_str(), u.sub.as_str()) {
                ("active", "running") => ("pass", format!("running for {}", u.since.map(|s| util::dur(now() - s)).unwrap_or_default())),
                ("active", _) => ("pass", "done".to_string()),
                ("activating", _) => ("warn", "keeps stopping: being started again".to_string()),
                ("failed", _) => ("fail", format!("failed — see {data}/units/{}/log", u.unit)),
                _ => ("skip", "not running (not wanted at start)".to_string()),
            };
            row(o, &svc, &format!("service {}", u.unit), d);
        }

        // SSH and Tailscale: how the machines reach it.
        if self.listen.iter().any(|l| l.proto == "tcp" && Some(&l.port.to_string()) == f.sshd.get("port")) {
            let on = f.sshd.get("listenaddress").cloned().unwrap_or_else(|| "every address".into());
            let reach = if on.starts_with("127.") { ", reached through the tailnet" } else { "" };
            row("pass", "ssh", "sshd listens", format!("{on}{reach}"));
        } else if rootless {
            row("skip", "ssh", "sshd listens", "needs root to see the ports (this screen came in over SSH)".into());
        } else {
            row("fail", "ssh", "sshd listens", "nothing listens on the SSH port".into());
        }
        match f.sshd.get("passwordauthentication").map(|v| v.to_lowercase()) {
            Some(v) if v == "no" => row("pass", "ssh", "keys only", "password logins are off".into()),
            Some(_) => row("warn", "ssh", "keys only", "password logins are on".into()),
            None => row("skip", "ssh", "keys only", "sshd_config not readable".into()),
        }
        match self.tailscale.as_ref() {
            Some(t) if t.state == "Running" => {
                let online = t.peers.iter().filter(|p| p.online).count();
                row("pass", "tailscale", "connected", format!("{} · {online} peers online", t.ip));
            }
            Some(t) => row("fail", "tailscale", "connected", t.state.clone()),
            None => row("warn", "tailscale", "connected", "its status could not be read".into()),
        }

        // Android's own security.
        match f.selinux.as_str() {
            "Enforcing" => row("pass", "android", "SELinux", "enforcing".into()),
            "" => row("skip", "android", "SELinux", "not readable".into()),
            other => row("fail", "android", "SELinux", other.to_lowercase()),
        }
        match self.patch_days() {
            Some(d) if d <= 90 => row("pass", "android", "security patch", format!("{} ({d} days old)", f.props.get("ro.build.version.security_patch").cloned().unwrap_or_default())),
            Some(d) if d <= 180 => row("warn", "android", "security patch", format!("{} — {d} days old: look for an update", f.props.get("ro.build.version.security_patch").cloned().unwrap_or_default())),
            Some(d) => row("fail", "android", "security patch", format!("{} — {d} days old", f.props.get("ro.build.version.security_patch").cloned().unwrap_or_default())),
            None => row("skip", "android", "security patch", "not readable".into()),
        }
        match f.props.get("ro.boot.verifiedbootstate").map(|s| s.as_str()) {
            Some("green") => row("pass", "android", "verified boot", "green: the system is the one the vendor signed".into()),
            Some("yellow") | Some("orange") => row("warn", "android", "verified boot", format!("{}: the bootloader is unlocked or the system is custom", f.props.get("ro.boot.verifiedbootstate").cloned().unwrap_or_default())),
            Some(s) if !s.is_empty() => row("warn", "android", "verified boot", s.to_string()),
            _ => row("skip", "android", "verified boot", "not reported".into()),
        }
        match f.props.get("ro.crypto.state").map(|s| s.as_str()) {
            Some("encrypted") => row("pass", "android", "storage encrypted", f.props.get("ro.crypto.type").cloned().unwrap_or_default()),
            Some(s) if !s.is_empty() => row("fail", "android", "storage encrypted", s.to_string()),
            _ => row("skip", "android", "storage encrypted", "not reported".into()),
        }
        let allowed: Vec<String> = self.root_apps().into_iter().filter(|(_, a)| *a).map(|(n, _)| n).collect();
        if !f.magisk.is_empty() {
            row("pass", "android", "root (Magisk)", format!("Magisk {}; root allowed for {}: {}", f.magisk, allowed.len(), allowed.join(", ")));
        }
        match self.listen.iter().find(|l| l.port == 5555 && l.proto == "tcp").map(|l| l.scope.as_str()) {
            Some("all") => row("warn", "android", "adb on the network", "adbd answers on port 5555 on every network (keys only, but reachable from this Wi-Fi)".into()),
            Some(s) => row("pass", "android", "adb on the network", format!("port 5555, {s} only")),
            None => row("pass", "android", "adb on the network", "not listening".into()),
        }

        // Storage and battery.
        for d in &self.disks {
            let fr = d.used as f64 / d.total.max(1) as f64;
            let detail = format!("{:.0}% used, {} free", fr * 100.0, util::bytes(d.total.saturating_sub(d.used)));
            let o = if fr > 0.95 { "fail" } else if fr > 0.85 { "warn" } else { "pass" };
            row(o, "storage", &crate::state::disk_label(&d.mount), detail);
        }
        if let Some(h) = f.battery.get("health") {
            // BatteryManager's codes: 2 is good.
            let words = match h.as_str() {
                "2" => "good",
                "3" => "overheating",
                "4" => "dead",
                "5" => "over voltage",
                "7" => "cold",
                _ => "unknown",
            };
            row(if h == "2" { "pass" } else { "warn" }, "battery", "health", words.into());
        }
        if let Some(t) = f.battery.get("temperature").and_then(|t| t.parse::<f64>().ok()) {
            let c = t / 10.0;
            row(if c >= 45.0 { "warn" } else { "pass" }, "battery", "temperature", format!("{c:.1}°C"));
        }
        json!({ "host": self.host, "rows": rows })
    }
}

/// The hottest CPU and GPU sensors from "…/thermal_zoneN/type:cpu-0-0" and
/// "…/thermal_zoneN/temp:41200" lines.
fn thermal(body: &str) -> (Option<f32>, Option<f32>) {
    let mut types: HashMap<String, String> = HashMap::new();
    let mut temps: HashMap<String, f32> = HashMap::new();
    for l in body.lines() {
        let Some((path, value)) = l.split_once(':') else { continue };
        let Some((zone, file)) = path.rsplit_once('/') else { continue };
        match file {
            "type" => {
                types.insert(zone.to_string(), value.trim().to_lowercase());
            }
            "temp" => {
                if let Ok(v) = value.trim().parse::<f32>() {
                    temps.insert(zone.to_string(), if v > 1000.0 { v / 1000.0 } else { v });
                }
            }
            _ => {}
        }
    }
    let pick = |want: &dyn Fn(&str) -> bool| {
        temps
            .iter()
            .filter(|(z, t)| types.get(*z).map(|ty| want(ty)).unwrap_or(false) && **t > 0.0 && **t < 150.0)
            .map(|(_, t)| *t)
            .fold(None, |a: Option<f32>, t| Some(a.map_or(t, |a| a.max(t))))
    };
    let cpu = pick(&|t| t.contains("cpu")).or_else(|| {
        pick(&|t| !t.contains("gpu") && (t.contains("soc") || t.contains("tsens") || t.contains("apc")))
    });
    (cpu, pick(&|t| t.contains("gpu")))
}

/// The battery from "…/power_supply/battery/capacity:77" lines.
fn power(body: &str) -> Option<Battery> {
    let mut supplies: HashMap<String, HashMap<String, String>> = HashMap::new();
    for l in body.lines() {
        let Some((path, value)) = l.split_once(':') else { continue };
        let mut parts = path.rsplitn(3, '/');
        let (Some(file), Some(dev)) = (parts.next(), parts.next()) else { continue };
        supplies.entry(dev.to_string()).or_default().insert(file.to_string(), value.trim().to_string());
    }
    let ac = supplies.values().any(|s| matches!(s.get("type").map(|t| t.as_str()), Some("Mains" | "USB" | "USB_C" | "USB_PD")) && s.get("online").map(|o| o == "1").unwrap_or(false));
    let bat = supplies.values().find(|s| s.get("type").map(|t| t == "Battery").unwrap_or(false) && s.get("scope").map(|x| x != "Device").unwrap_or(true) && s.contains_key("capacity"))?;
    let status = bat.get("status").cloned().unwrap_or_default().to_lowercase();
    Some(Battery {
        pct: bat.get("capacity").and_then(|c| c.parse().ok()).unwrap_or(0.0),
        ac: ac || status == "charging" || status == "full",
        status,
    })
}

/// Each service's folder, read at once (units/<name>/<file>): from
/// spec.json "<path>:"type":"simple"", "wanted", "description"; "<path>:ok"
/// from status; "<path>:4421" from main.pid and supervisor.pid; and
/// "<path>|<mtime>" for main.pid. A process counts as running when it is
/// among `alive`. The services, and which service each of their living
/// main and supervisor processes is.
fn units(body: &str, alive: &HashSet<u32>) -> (Vec<Unit>, HashMap<u32, String>) {
    #[derive(Default)]
    struct U {
        spec: bool,
        ty: String,
        wanted: bool,
        desc: String,
        status: String,
        main: Option<u32>,
        sup: Option<u32>,
        mtime: Option<f64>,
    }
    let mut by: std::collections::BTreeMap<String, U> = Default::default();
    for l in body.lines() {
        let (path, value, is_mtime) = match l.split_once("/main.pid|") {
            Some((p, t)) => (format!("{p}/main.pid"), t.to_string(), true),
            None => match l.split_once(':') {
                Some((p, v)) => (p.to_string(), v.to_string(), false),
                None => continue,
            },
        };
        let mut parts = path.rsplit('/');
        let (Some(file), Some(name)) = (parts.next(), parts.next()) else { continue };
        let u = by.entry(name.to_string()).or_default();
        let unquote = |s: &str| s.trim().trim_matches('"').to_string();
        match file {
            "main.pid" if is_mtime => u.mtime = value.trim().parse().ok(),
            "main.pid" => u.main = value.trim().parse().ok(),
            "supervisor.pid" => u.sup = value.trim().parse().ok(),
            "status" => u.status = value.trim().to_string(),
            "spec.json" => {
                u.spec = true;
                if let Some((k, v)) = value.split_once(':') {
                    match unquote(k).as_str() {
                        "type" if u.ty.is_empty() => u.ty = unquote(v),
                        "wanted" => u.wanted = v.trim() == "true",
                        "description" if u.desc.is_empty() => u.desc = unquote(v),
                        _ => {}
                    }
                }
            }
            _ => {}
        }
    }
    let mut out = Vec::new();
    let mut pids = HashMap::new();
    for (name, u) in &by {
        if !u.spec {
            continue;
        }
        let main = u.main.is_some_and(|p| alive.contains(&p));
        let sup = u.sup.is_some_and(|p| alive.contains(&p));
        for (live, pid) in [(main, u.main), (sup, u.sup)] {
            if let Some(p) = pid.filter(|_| live) {
                pids.insert(p, name.clone());
            }
        }
        let (status, ty, wanted, desc) = (u.status.as_str(), u.ty.as_str(), u.wanted, u.desc.as_str());
        let (active, sub) = if ty == "oneshot" {
            match status {
                "ok" => ("active", "exited"),
                "failed" => ("failed", "failed"),
                _ => ("inactive", "dead"),
            }
        } else if sup && main {
            ("active", "running")
        } else if sup {
            ("activating", "auto-restart")
        } else if status == "failed" || wanted {
            ("failed", "failed")
        } else {
            ("inactive", "dead")
        };
        out.push(Unit {
            unit: name.to_string(),
            scope: "nixup".into(),
            active: active.into(),
            sub: sub.into(),
            desc: desc.to_string(),
            since: u.mtime.filter(|_| sub == "running"),
        });
    }
    out.sort_by(|a, b| a.unit.cmp(&b.unit));
    (out, pids)
}

/// Where root reads a storage folder, as the sync config names it:
/// /data/media/0 is the phone's shared storage (/storage/emulated/0), and
/// /mnt/media_rw/<id> an SD card (/storage/<id>).
fn storage_path(p: &str) -> String {
    if let Some(rest) = p.strip_prefix("/data/media/0") {
        format!("/storage/emulated/0{rest}")
    } else if let Some(rest) = p.strip_prefix("/mnt/media_rw/") {
        format!("/storage/{rest}")
    } else {
        p.to_string()
    }
}

/// `stat -f -c '%n|%T|%S|%b|%f'` of /data and each SD card: the phone's
/// storage (its shared storage is on /data) and the cards.
fn stat_disks(body: &str) -> Vec<Disk> {
    let mut out = Vec::new();
    for l in body.lines() {
        let f: Vec<&str> = l.split('|').collect();
        if f.len() < 5 {
            continue;
        }
        let bs: u64 = f[2].trim().parse().unwrap_or(0);
        let total = f[3].trim().parse::<u64>().unwrap_or(0) * bs;
        let free = f[4].trim().parse::<u64>().unwrap_or(0) * bs;
        if total == 0 {
            continue;
        }
        let mount = if f[0] == "/data" { "/storage/emulated".to_string() } else { storage_path(f[0]) };
        out.push(Disk { mount, fs: f[1].to_string(), total, used: total.saturating_sub(free) });
    }
    out
}

/// Lines under "#<folder>" headers, by the folder's storage path.
fn by_place(body: &str) -> Vec<(String, Vec<String>)> {
    let mut out: Vec<(String, Vec<String>)> = Vec::new();
    for l in body.lines() {
        if let Some(p) = l.strip_prefix('#') {
            out.push((storage_path(p.trim()), Vec::new()));
        } else if let Some(last) = out.last_mut() {
            if !l.trim().is_empty() {
                last.1.push(l.to_string());
            }
        }
    }
    out
}

/// "mtime|size|type|path" of every file in the download folders: the newest
/// of each folder, by the folder's storage path.
fn downloads(body: &str) -> Downloads {
    let mut dirs: Vec<DlDir> = Vec::new();
    for l in body.lines() {
        let f: Vec<&str> = l.splitn(4, '|').collect();
        if f.len() < 4 {
            continue;
        }
        let Some((dir, name)) = f[3].rsplit_once('/') else { continue };
        if name.starts_with('.') {
            continue;
        }
        let file = DlFile { mtime: f[0].parse().unwrap_or(0.0), size: f[1].parse().unwrap_or(0), dir: f[2] == "directory", name: name.to_string() };
        let dir = storage_path(dir);
        match dirs.iter_mut().find(|d| d.path == dir) {
            Some(d) => d.files.push(file),
            None => dirs.push(DlDir { path: dir, files: vec![file] }),
        }
    }
    for d in dirs.iter_mut() {
        d.files.sort_by(|a, b| b.mtime.partial_cmp(&a.mtime).unwrap_or(std::cmp::Ordering::Equal));
        d.files.truncate(40);
    }
    Downloads { dirs }
}

/// "default via 192.168.1.1 dev wlan0 table wlan0 …": each network's
/// router, and the interface it is on.
fn routes(body: &str) -> Vec<(String, String)> {
    body.lines()
        .filter_map(|l| {
            let f: Vec<&str> = l.split_whitespace().collect();
            let via = f.iter().position(|w| *w == "via").and_then(|i| f.get(i + 1))?;
            let dev = f.iter().position(|w| *w == "dev").and_then(|i| f.get(i + 1))?;
            Some((via.to_string(), dev.to_string()))
        })
        .collect()
}

/// Syncthing's config.xml, its folder and device lines only: each folder
/// with its path and the devices it is shared with, by name.
fn syncthing_config(body: &str) -> Option<Syncthing> {
    let attr = |line: &str, key: &str| -> String {
        let pat = format!(" {key}=\"");
        line.split(&pat).nth(1).and_then(|r| r.split('"').next()).unwrap_or("").to_string()
    };
    let mut names: HashMap<String, String> = HashMap::new();
    let mut folders: Vec<StFolder> = Vec::new();
    let mut inside: Option<StFolder> = None;
    let mut members: Vec<String> = Vec::new();
    for line in body.lines() {
        let l = line.trim();
        if l.starts_with("<folder ") {
            inside = Some(StFolder { id: attr(l, "id"), label: attr(l, "label"), path: attr(l, "path"), state: String::new(), ..Default::default() });
            members.clear();
        } else if l.starts_with("</folder>") {
            if let Some(mut f) = inside.take() {
                if !f.id.is_empty() {
                    f.devices = std::mem::take(&mut members);
                    folders.push(f);
                }
            }
        } else if l.starts_with("<device ") {
            let id = attr(l, "id");
            if inside.is_some() {
                members.push(id);
            } else if !id.is_empty() {
                names.insert(id, attr(l, "name"));
            }
        }
    }
    if folders.is_empty() {
        return None;
    }
    // A folder's devices by name (the phone's own among them: the config
    // does not say which one it is, the screen knows it by name).
    for f in folders.iter_mut() {
        f.devices = f.devices.iter().filter_map(|id| names.get(id).filter(|n| !n.is_empty()).cloned()).collect();
        if f.label.is_empty() {
            f.label = f.id.clone();
        }
    }
    let devices = names.iter().filter(|(_, n)| !n.is_empty()).map(|(id, n)| StDevice { id: id.clone(), name: n.clone(), ..Default::default() }).collect();
    Some(Syncthing { ok: true, err: String::new(), devices, folders, config_only: true })
}

/// `cmd wifi status`: the Wi-Fi the phone is on, by name.
fn wifi(body: &str) -> String {
    body.lines().find_map(|l| l.split_once("connected to \"")?.1.trim_end().strip_suffix('"')).unwrap_or("").to_string()
}

/// `dumpsys connectivity`'s networks: the DNS servers apps ask. A VPN's while
/// one is up, else the network in use's; a private DNS server goes by its name.
fn dns_servers(body: &str) -> Vec<String> {
    let network = |what: String| body.lines().find(|l| l.contains(&what));
    let used = body.lines().find_map(|l| l.trim().strip_prefix("Active default network:")).unwrap_or("").trim();
    let Some(net) = network("ni{VPN CONNECTED".into()).or_else(|| network(format!("network{{{used}}}"))) else { return Vec::new() };
    let after = |key: &str| net.split(key).nth(1).unwrap_or("");
    match after("PrivateDnsServerName: ").split_whitespace().next() {
        Some(name) => vec![name.to_string()],
        // Java writes an address without a name as "/192.168.1.1".
        None => after("DnsAddresses: [").split(']').next().unwrap_or("").split(',').map(|a| a.trim().trim_start_matches('/').to_string()).filter(|a| !a.is_empty()).collect(),
    }
}

/// `ip -o link`: each interface and whether it is up.
fn links(body: &str) -> Vec<(String, bool)> {
    body.lines()
        .filter_map(|l| {
            let name = l.split(':').nth(1)?.trim().split('@').next()?.to_string();
            Some((name, l.contains(",UP") || l.contains("<UP")))
        })
        .collect()
}

/// `ip neigh`: (address, mac, interface, state) of each device the phone
/// has talked to.
fn neigh(body: &str) -> Vec<(String, String, String, String)> {
    body.lines()
        .filter_map(|l| {
            let f: Vec<&str> = l.split_whitespace().collect();
            let ip = f.first()?.to_string();
            let mac = f.iter().position(|w| *w == "lladdr").and_then(|i| f.get(i + 1)).map(|m| m.to_string()).unwrap_or_default();
            let dev = f.iter().position(|w| *w == "dev").and_then(|i| f.get(i + 1)).map(|m| m.to_string()).unwrap_or_default();
            Some((ip, mac, dev, f.last()?.to_string()))
        })
        .filter(|(_, _, _, state)| state != "FAILED")
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn heat_readings_stay_with_their_component() {
        let gpu = "/zone1/type:gpu-tsens\n/zone1/temp:52000";
        assert_eq!(thermal(gpu), (None, Some(52.0)));
        let mut android = Android::new("test");
        android.facts.battery.insert("temperature".into(), "291".into());
        let s = android.fast(&[
            ("thermal".into(), format!("{gpu}\n/zone2/type:cpu-0\n/zone2/temp:41000")),
            ("power".into(), "/battery/type:Battery\n/battery/capacity:55".into()),
        ]);
        assert_eq!((s.temp, s.gpu_temp, s.battery_temp), (Some(41.0), Some(52.0), Some(29.1)));
    }

    #[test]
    fn toybox_clocks_read_as_seconds() {
        assert_eq!(clock_secs("1:48.53"), 108.53);
        assert_eq!(clock_secs("05:14:32"), 5.0 * 3600.0 + 14.0 * 60.0 + 32.0);
        assert_eq!(clock_secs("2-01:00:00"), 2.0 * 86400.0 + 3600.0);
    }

    #[test]
    fn package_names_read_as_apps() {
        assert_eq!(app_name("com.android.chrome"), "chrome");
        assert_eq!(app_name("org.thoughtcrime.securesms"), "signal");
        assert_eq!(app_name("software.indi.android.mpd"), "mpd");
        assert_eq!(app_name("com.example.app"), "example");
    }

    #[test]
    fn a_phone_says_which_network_it_is_on() {
        let net = |id: u32, kind: &str, lp: &str| format!("  NetworkAgentInfo{{network{{{id}}}  handle{{4{id}}}  ni{{{kind} CONNECTED extra: }}  lp{{{{InterfaceName: x0 LinkAddresses: [ 10.0.0.2/24 ] {lp} Domains: null MTU: 0 }}}}  nc{{[ Transports: {kind} ]}}}}\n");
        let wifi = net(103, "WIFI", "DnsAddresses: [ /192.168.1.1,/fe80::1 ]");
        let mobile = net(100, "MOBILE[LTE]", "DnsAddresses: [ /203.0.113.53 ]");
        let dump = |used: &str, nets: &[&String]| format!("Active default network: {used}\n{}", nets.iter().map(|n| n.as_str()).collect::<String>());
        assert_eq!(dns_servers(&dump("103", &[&mobile, &wifi])), ["192.168.1.1", "fe80::1"]);
        assert_eq!(dns_servers(&dump("100", &[&mobile, &wifi])), ["203.0.113.53"]);
        let private = net(103, "WIFI", "DnsAddresses: [ /192.168.1.1 ] UsePrivateDns: true PrivateDnsServerName: dns.example");
        assert_eq!(dns_servers(&dump("103", &[&private])), ["dns.example"]);
        let vpn = net(110, "VPN", "DnsAddresses: [ /10.2.0.1 ]");
        assert_eq!(dns_servers(&dump("103", &[&wifi, &vpn])), ["10.2.0.1"], "apps ask the VPN's");
        assert!(dns_servers(&dump("none", &[])).is_empty());

        // It all goes along with the counters.
        let mut a = Android::new("logos");
        let fast = "@@netdev\nInter-|\n face |\n wlan1: 0 0 0 0 0 0 0 0 0 0\n wlan0: 5 0 0 0 0 0 0 0 5 0\n";
        let round = |a: &mut Android, link: &str| {
            a.feed("slow", &format!("@@links\n9: tailnet0: <POINTOPOINT,UP> mtu 1500\n10: tun0: <POINTOPOINT{link}> mtu 1500\n@@wifi\nWifi is enabled\nWifi is connected to \"Cafe \"5G\"\"\n@@networks\n{}", dump("103", &[&wifi])));
            let Some(Msg::Sys(s)) = a.feed("fast", fast).pop() else { panic!("no counters") };
            s
        };
        let s = round(&mut a, "");
        assert_eq!(s.nets.iter().map(|n| (n.name.as_str(), n.ssid.as_str())).collect::<Vec<_>>(), [("wlan1", ""), ("wlan0", "Cafe \"5G\"")]);
        assert_eq!((s.dns[0].as_str(), s.privacy.is_none()), ("192.168.1.1", true), "the tailnet's own card is no VPN");
        assert_eq!(round(&mut a, ",UP").privacy.map(|p| p.vpn), Some("tun0".to_string()));
    }

    /// A units section as android.sh reads it: every service's files at once.
    fn unit_text(name: &str, ty: &str, wanted: bool, status: &str, main: Option<u32>, sup: Option<u32>, mtime: u64) -> String {
        let d = format!("/data/adb/nixup/units/{name}");
        let mut t = format!("{d}/spec.json:\"type\":\"{ty}\"\n{d}/spec.json:\"wanted\":{wanted}\n{d}/spec.json:\"description\":\"the {name}\"\n");
        if !status.is_empty() {
            t.push_str(&format!("{d}/status:{status}\n"));
        }
        if let Some(m) = main {
            t.push_str(&format!("{d}/main.pid:{m}\n{d}/main.pid|{mtime}\n"));
        }
        if let Some(s) = sup {
            t.push_str(&format!("{d}/supervisor.pid:{s}\n"));
        }
        t
    }

    #[test]
    fn nixup_units_read_as_systemd_ones() {
        let text = [
            unit_text("sshd", "simple", true, "", Some(4421), Some(4413), 1793623426),
            unit_text("tailscaled-up", "oneshot", true, "ok", None, None, 0),
            unit_text("web-share", "simple", true, "", Some(77), Some(70), 0),
            unit_text("old", "simple", false, "", None, None, 0),
        ]
        .concat();
        let alive: HashSet<u32> = [4421, 4413].into_iter().collect();
        let (u, pids) = units(&text, &alive);
        let by = |n: &str| u.iter().find(|x| x.unit == n).unwrap().clone();
        assert_eq!((by("sshd").active.as_str(), by("sshd").sub.as_str()), ("active", "running"));
        assert_eq!(by("sshd").since, Some(1793623426.0));
        assert_eq!(by("tailscaled-up").sub, "exited");
        assert_eq!(by("web-share").active, "failed", "a wanted service that is not running has failed");
        assert_eq!(by("old").active, "inactive");
        assert_eq!(pids.get(&4421).map(|s| s.as_str()), Some("sshd"));
        assert!(!pids.contains_key(&77), "a dead process is nobody's");
    }

    #[test]
    fn a_phone_reports_like_a_machine() {
        let mut a = Android::new("logos");
        let facts = a.feed("facts", "@@props\n[ro.build.version.security_patch]: [2026-08-01]\n[ro.crypto.state]: [encrypted]\n@@selinux\nEnforcing\n@@packages\npackage:com.android.chrome uid:10123\npackage:com.termux uid:10355\n@@sshd\nPort 2422\nPasswordAuthentication no\nListenAddress 127.0.0.1\n@@policies\nuid=10355|policy=2|until=0\n@@manager\nname=Nixup\nversion=0.1.6\ngeneration=66\ndata=/data/adb/nixup\n\
@@syncthing\n    <folder id=\"music\" label=\"music\" path=\"/storage/ABCD-1234/Music\" type=\"sendreceive\">\n        <device id=\"AAA\" introducedBy=\"\"></device>\n        <device id=\"BBB\" introducedBy=\"\"></device>\n    </folder>\n    <device id=\"AAA\" name=\"logos\" compression=\"metadata\">\n    <device id=\"BBB\" name=\"mjolnir\" compression=\"metadata\">\n    <defaults>\n        <folder id=\"\" label=\"\" path=\"\">\n        </folder>\n");
        let st = facts.iter().find_map(|m| if let Msg::Syncthing(s) = m { Some(s.clone()) } else { None }).expect("its Syncthing folders");
        assert!(st.config_only);
        assert_eq!(st.folders.len(), 1, "the defaults' empty folder is not one");
        assert_eq!((st.folders[0].path.as_str(), st.folders[0].devices.contains(&"mjolnir".to_string())), ("/storage/ABCD-1234/Music", true));
        assert_eq!(a.manager(), "Nixup");
        let slow = format!(
            "@@ps\n  PID  PPID   UID    RSS     TIME+     ELAPSED NAME\n 3330   900     0   2000   0:00.10    04:10:30 sh\n 3333  3330 10355  14688   0:06.48    04:10:29 .mpd-wrapped\n 3946  3944 10355   3000   0:00.10       10:00 sshd-session: casey@notty\n 5000   900 10123  90000   1:00.00    01:00:00 com.android.chrome:sandboxed_process0\n   44     2     0      0   0:00.00    05:00:00 [kworker/0:1]\n 21818    1     0   5000   0:00.30    05:00:00 sshd\n 21810    1     0   1000   0:00.01    05:00:00 sh\n\
@@args\n  PID ARGS\n 3330 sh /data/adb/nixup/units/mpd/supervisor.sh\n 3333 .mpd-wrapped --no-daemon\n 3946 sshd-session: casey@notty\n 5000 com.android.chrome:sandboxed_process0\n\
@@ss-listen\ntcp LISTEN 0 128 127.0.0.1:2422 0.0.0.0:* users:((\"sshd\",pid=21818,fd=6)) ino:1\ntcp LISTEN 0 4 *:5555 *:* users:((\"adbd\",pid=8024,fd=15)) uid:2000 ino:2\n\
@@ss-est\n0 0 192.168.1.5:40000 140.82.114.25:443 users:((\"droid.chrome\",pid=5000,fd=9)) uid:10123 ino:3\n\t bytes_acked:100 bytes_received:2000\n\
@@units\n{}{}\
@@neigh\n192.168.1.1 dev wlan0 lladdr 6c:11:ba:a1:1e:e7 REACHABLE\n192.168.1.24 dev wlan0  FAILED\n@@route\ndefault via 192.168.1.1 dev wlan0 table wlan0 proto static\n\
@@disks\n/data|f2fs|4096|27479011|10777859\n/mnt/media_rw/ABCD-1234|exfat|131072|1955759|650803\n\
@@downloads\n1794203647|148799488|regular file|/data/media/0/Download/app.apk\n1794220088|307618|regular file|/data/media/0/Download/File.pdf\n\
@@folders\n#/data/media/0\nDCIM\nDownload\n#/mnt/media_rw/ABCD-1234\nMusic\nLOST.DIR\n\
@@log apply 1\n2026-11-02 19:24:42 [ssh] == Apps\n2026-11-02 19:24:43 [ssh] Generation 65\n\
@@log sshd 1\nAccepted publickey for casey from 127.0.0.1 port 45838 ssh2: RSA SHA256:x\nInvalid user u0_a355 from 127.0.0.1 port 43040\n",
            unit_text("sshd", "simple", true, "", Some(21818), Some(21810), 1793623426),
            unit_text("mpd", "simple", true, "", Some(3333), Some(3330), 1793623426),
        );
        let msgs = a.feed("slow", &slow);
        let net = msgs.iter().find_map(|m| if let Msg::Net(n) = m { Some(n.clone()) } else { None }).unwrap();
        assert_eq!(net.conns[0].process, "chrome", "a socket is named for its app");
        assert_eq!(net.listen.iter().find(|l| l.port == 5555).unwrap().scope, "all");
        assert_eq!(net.neigh.len(), 1, "an address nobody answered is no device");
        assert!(net.neigh[0].router);
        let sessions = msgs.iter().find_map(|m| if let Msg::Sessions(s) = m { Some(s.clone()) } else { None }).unwrap();
        assert_eq!(sessions.items.len(), 1);
        assert_eq!(sessions.items[0].user, "casey");
        assert!(msgs.iter().any(|m| matches!(m, Msg::BacklogDone(_))));
        // Every process of the phone, each named for its app or its service.
        let procs = msgs.iter().find_map(|m| if let Msg::Procs(p) = m { Some(p.clone()) } else { None }).unwrap();
        assert_eq!(procs.all.len(), 6, "every process but the kernel's own");
        let units = msgs.iter().find_map(|m| if let Msg::Units(u) = m { Some(u.clone()) } else { None }).unwrap();
        assert!(units.units.iter().all(|u| u.sub == "running"), "both services' processes live");
        let by = |pid: u32| procs.all.iter().find(|p| p.pid == pid).unwrap().clone();
        assert_eq!((by(3333).name.as_str(), by(3333).unit.as_str()), ("mpd", "mpd"), "a service's process is named for it");
        assert_eq!(by(5000).name, "chrome");
        assert!(by(3333).cmd.contains("--no-daemon"));
        // Its storage, named as the sync config names it.
        let places = msgs.iter().find_map(|m| if let Msg::Places(p) = m { Some(p.clone()) } else { None }).unwrap();
        let sd = places.items.iter().find(|p| p.kind == "sd").unwrap();
        assert_eq!((sd.path.as_str(), sd.folders.clone()), ("/storage/ABCD-1234", vec!["Music".to_string()]));
        assert!(places.items.iter().any(|p| p.path == "/storage/emulated/0" && p.total > 0));
        let dl = msgs.iter().find_map(|m| if let Msg::Downloads(d) = m { Some(d.clone()) } else { None }).unwrap();
        assert_eq!(dl.dirs[0].path, "/storage/emulated/0/Download");
        assert_eq!(dl.dirs[0].files[0].name, "File.pdf", "newest first");
        // Later sshd lines are dated as they come.
        let later = a.feed("slow", "@@log sshd 0\nAccepted publickey for casey from 127.0.0.1 port 5 ssh2\n");
        let rec = later.iter().find_map(|m| if let Msg::Rec(r) = m { Some(r.clone()) } else { None }).unwrap();
        assert_eq!(rec.kind, "login");
        assert!(util::field(&rec.r, "log").contains("from tailnet"));
        // A wrong PIN from password-watch arrives as a record of its own kind.
        let pin = format!(
            "@@log password 0\n{{\"host\":\"logos\",\"service\":\"android\",\"command\":\"password\",\"status\":\"fail\",\"name\":\"the owner\",\"data\":\"via=lock-screen user=0 tries=1\",\"log\":\"A wrong PIN, password or pattern on the lock screen (1 wrong in a row)\",\"epoch\":\"{}\"}}\n",
            now() as i64
        );
        let pin = a.feed("slow", &pin);
        let rec = pin.iter().find_map(|m| if let Msg::Rec(r) = m { Some(r.clone()) } else { None }).unwrap();
        assert_eq!((rec.kind.as_str(), util::field(&rec.r, "status").as_str()), ("password", "fail"));

        // An app Magisk refused root, by its name and at its time.
        let at = chrono::Local::now() - chrono::Duration::minutes(5);
        let su = a.feed("slow", &format!("@@log magisk 0\n{0}.123  1234  1240 I : ** post-fs-data mode running\n{0}.456  1234  1240 W : su: request rejected (10123)\n", at.format("%m-%d %H:%M:%S")));
        let recs: Vec<_> = su.iter().filter_map(|m| if let Msg::Rec(r) = m { Some(r) } else { None }).collect();
        assert_eq!(recs.len(), 1);
        assert_eq!((recs[0].kind.as_str(), util::field(&recs[0].r, "name").as_str(), util::field(&recs[0].r, "epoch")), ("root", "chrome", at.timestamp().to_string()));

        // Who the tailnet's rules kept out, from tailscaled's own log.
        let line = |day: &str, from: &str, port: u16| format!("{day}Drop: TCP{{{from}:40000 > 100.64.0.13:{port}}} 60 no rules matched\n");
        let day = at.format("%Y/%m/%d %H:%M:%S ").to_string();
        a.feed("slow", &format!("@@log unit-tailscaled 1\n{}{}{}", line(&day, "100.64.0.14", 2422), line(&day, "100.64.0.14", 2422), line("", "100.64.0.15", 22)));
        let knocks = a.reply(9, "shield").data["knocks"]["sources"].clone();
        assert_eq!(knocks, json!([{"ip": "100.64.0.14", "last": at.timestamp() as f64,
            "links": [{"via": "tailnet", "dst": "100.64.0.13"}],
            "ports": [{"port": 2422, "count": 2}]}]), "one with no date in the backlog has no time");

        let shield = a.reply(1, "shield");
        assert!(shield.ok);
        let g = &shield.data["general"];
        assert_eq!(g["platform"], "android");
        assert!(g["ports"]["open"].as_array().unwrap().iter().any(|p| p == "tcp 5555 adbd"), "adb on every interface is open");
        assert_eq!(g["android"]["rootApps"][0], "termux");
        let health = a.reply(2, "health");
        let rows = health.data["rows"].as_array().unwrap();
        let find = |c: &str| rows.iter().find(|r| r["check"] == c).unwrap()["outcome"].as_str().unwrap().to_string();
        assert_eq!(find("SELinux"), "pass");
        assert_eq!(find("adb on the network"), "warn");
        assert_eq!(find("keys only"), "pass");
        assert_eq!(find("last build"), "pass");
        assert!(!a.reply(3, "sync").ok);
    }
}
