// demo — `matrix monitor --demo`: made-up machines that send everything a
// real agent sends (copies that progress, syncs that run and fail, logins,
// ports that open, health and security answers, the commands they have), so
// the screen can be tried, shown or worked on without touching any machine.
// Their commands run nothing.

use std::collections::HashMap;
use std::sync::mpsc::{Sender, channel};
use std::time::Duration;

use serde_json::{Value, json};

use crate::config::{Device, Fleet};
use crate::hub::{CmdSlot, Event, LinkState};
use crate::proto::*;
use crate::util::now;

/// Three machines like the real ones, when there is no fleet to borrow.
pub fn fleet() -> Fleet {
    let d = |name: &str, ip: &str, user: &str, nixos: bool, local: bool| Device {
        name: name.into(),
        ip: ip.into(),
        port: 2422,
        user: user.into(),
        nixos,
        local,
        platform: if nixos { "linux".into() } else { "android".into() },
        reaches: Some(["nebuchadnezzar", "mjolnir", "logos"].iter().filter(|n| **n != name).map(|n| n.to_string()).collect()),
    };
    Fleet {
        devices: vec![
            d("nebuchadnezzar", "100.64.0.11", "sam", true, true),
            d("mjolnir", "100.64.0.12", "riley", true, false),
            d("logos", "100.64.0.13", "casey", false, false),
        ],
    }
}

/// Scheduled security checks can be paused while a manual update runs.
pub fn bar() -> Value {
    json!({
        "host": "mjolnir", "temperatures": {"cpu": 58, "gpu": 47, "battery": null},
        "paused": false, "build": {"action": "security-update", "target": "mjolnir"},
        "securityUpdates": {"paused": true, "until": now() as u64 + 3600},
        "processes": [], "vpn": [], "wifi": [], "voice": null, "disks": []
    })
}

/// The laptop's and the server's address at home.
fn home_ip(server: bool) -> &'static str {
    if server { "192.168.1.150" } else { "192.168.1.149" }
}

/// How Tailscale links two of the made-up machines: the laptop reaches the
/// phone through a relay, the others go straight.
fn demo_path(a: usize, b: usize) -> String {
    if a + b == 2 { "relay fra".into() } else { "direct 203.0.113.109:41641".into() }
}

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> f64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % 1_000_000) as f64 / 1_000_000.0
    }
    fn walk(&mut self, v: f64, lo: f64, hi: f64, step: f64) -> f64 {
        (v + (self.next() - 0.5) * step).clamp(lo, hi)
    }
    fn pick<'a>(&mut self, xs: &'a [&'a str]) -> &'a str {
        xs[(self.next() * xs.len() as f64) as usize % xs.len()]
    }
}

fn rec(host: &str, epoch: f64, service: &str, command: &str, status: &str, name: &str, source: &str, target: &str, log: &str, data: &str) -> Value {
    json!({
        "host": host, "date": "", "service": service, "command": command, "status": status,
        "name": if name.is_empty() { Value::Null } else { json!(name) },
        "source": if source.is_empty() { Value::Null } else { json!(source) },
        "target": if target.is_empty() { Value::Null } else { json!(target) },
        "total": null, "size": null,
        "data": if data.is_empty() { Value::Null } else { json!(data) },
        "log": if log.is_empty() { Value::Null } else { json!(log) },
        "epoch": format!("{}", epoch as i64),
    })
}

pub fn start(i: usize, dev: Device, fleet: Fleet, tx: Sender<Event>, slot: CmdSlot) {
    std::thread::spawn(move || run(i, dev, fleet, tx, slot));
}

fn run(i: usize, dev: Device, fleet: Fleet, tx: Sender<Event>, slot: CmdSlot) {
    if dev.platform == "android" {
        return phone(i, dev, fleet, tx, slot);
    }
    let send = |m: Msg| {
        let _ = tx.send(Event::Msg(i, m));
    };
    let server = i == 1;
    let phone = !dev.nixos;
    let mut r = Rng(0x9E37_79B9_7F4A_7C15 ^ (i as u64 + 1) * 0x1234_5678);
    std::thread::sleep(Duration::from_millis(300 + i as u64 * 500));
    let _ = tx.send(Event::Link(i, LinkState::Online {
        agent: if phone { "basic".into() } else { "full".into() },
        note: if phone { "not a NixOS host: the basic view (CPU, memory, disks, network, battery)".into() } else { String::new() },
    }));
    send(Msg::Hello(Hello {
        v: PROTO,
        host: dev.name.clone(),
        agent: "demo".into(),
        kind: if phone { "basic".into() } else { "full".into() },
        user: dev.user.clone(),
        os: if phone { "Android 16 · M2007J20CG".into() } else if server { "NixOS 26.05 (Yarara)".into() } else { "NixOS 26.11 (Zokor)".into() },
        kernel: if phone { "4.14.357".into() } else { "6.18.56".into() },
        boot: now() - 86400.0 * (1.5 + i as f64),
        generation: if phone { String::new() } else { format!("{}", 640 + i * 7) },
    }));

    // Commands get canned answers after a believable wait.
    if !phone {
        let (ctx, crx) = channel::<Cmd>();
        slot(ctx);
        let (tx2, name, fl) = (tx.clone(), dev.name.clone(), fleet.clone());
        std::thread::spawn(move || {
            while let Ok(cmd) = crx.recv() {
                let wait = match cmd.cmd.as_str() {
                    "health" => 6.0,
                    "shield" => 3.0,
                    "actions" => 0.5,
                    _ => 1.0,
                };
                std::thread::sleep(Duration::from_secs_f64(wait));
                let data = answer(&cmd.cmd, &name, &fl, server);
                let _ = tx2.send(Event::Msg(i, Msg::Reply(Reply { id: cmd.id, cmd: cmd.cmd, ok: true, data, err: String::new(), secs: wait })));
            }
        });
    }

    // The last two days of records.
    if !phone {
        let t0 = now();
        let mut backlog: Vec<(String, Value)> = Vec::new();
        let host = dev.name.as_str();
        let pairs: &[&str] = if server {
            &["nebuchadnezzar-logs-to-storage", "mjolnir-logs-to-storage", "nebuchadnezzar-backup-to-storage", "logos-camera-to-storage", "logos-call-recordings-to-mjolnir", "logos-sd-pictures-to-mjolnir", "mjolnir-rom-to-logos", "pictures-to-storage"]
        } else {
            &["logos-sd-download-to-nebuchadnezzar", "logos-emulated-download-to-nebuchadnezzar", "nebuchadnezzar-music-to-mjolnir", "nebuchadnezzar-pictures-to-mjolnir", "nebuchadnezzar-videos-to-mjolnir"]
        };
        for p in pairs {
            let mut t = t0 - 2.0 * 86400.0 + r.next() * 3600.0;
            while t < t0 - 600.0 {
                backlog.push(("sync-backup".into(), rec(host, t, "sync-backup-manager", "rsync", "started", p, "", "", "", "")));
                let fail = p.starts_with("logos") && r.next() < 0.35;
                let warn = !fail && r.next() < 0.05;
                let (status, log) = if fail {
                    ("fail", "Connection to the remote host timed out — it may be offline, asleep, or unreachable on the network right now.")
                } else if warn {
                    ("warn", "some files vanished before they could be copied")
                } else {
                    ("success", "")
                };
                backlog.push(("sync-backup".into(), rec(host, t + 20.0 + r.next() * 200.0, "sync-backup-manager", "rsync", status, p, "", "", log, "")));
                t += if server { 1800.0 } else { 7200.0 } * (0.8 + r.next() * 0.4);
            }
        }
        let backups: &[&str] = if server { &["mjolnir-documents", "mjolnir-pictures", "mjolnir-videos", "mjolnir-voice", "mjolnir-appdata"] } else { &["nebuchadnezzar-projects"] };
        {
            for b in backups {
                let mut t = t0 - 2.0 * 86400.0 + r.next() * 7200.0;
                while t < t0 - 300.0 {
                    backlog.push(("sync-backup".into(), rec(host, t, "sync-backup-manager", "borg", "started", b, "", "", "", "")));
                    backlog.push(("sync-backup".into(), rec(host, t + 60.0 + r.next() * 600.0, "sync-backup-manager", "borg", "success", b, "", "", "", "")));
                    t += 6.0 * 3600.0;
                }
            }
        }
        for _ in 0..260 {
            let t = t0 - r.next() * 86400.0 * 1.5;
            let k = r.next();
            if k < 0.45 {
                let cmd = r.pick(&["cp", "mv", "rm", "curl", "git-clone", "rsync"]);
                let file = r.pick(&["report.pdf", "photo-0412.jpg", "notes.md", "build.zip", "song.flac", "dump.sql"]);
                backlog.push(("file-changes".into(), rec(host, t, "fct", cmd, "success", file, &format!("/home/{}/Downloads/{file}", dev.user), &format!("/home/{}/Documents/{file}", dev.user), &format!("Run by zsh. Command: {cmd} {file}"), "via=shell caller=zsh")));
            } else if k < 0.75 {
                let prog = r.pick(&["firefox", "code", "claude", "syncthing", "nix", "gradle"]);
                let act = r.pick(&["created", "modified", "deleted", "moved"]);
                backlog.push(("file-watch".into(), rec(host, t, "fct-watch", prog, "success", "Projects", &format!("/home/{}/Projects/app/src", dev.user), "", &format!("{act} 3 files in ~/Projects/app/src. Command: {prog}"), &format!("action={act} pid=1234 user={} unit=\"app.scope (user)\"", dev.user))));
            } else if k < 0.88 {
                let from = if server { "100.64.0.11" } else { "100.64.0.12" };
                backlog.push(("login".into(), rec(host, t, "systemd", "sshd-session", "success", "", "", "", &format!("Accepted publickey for {} from {from} port 51234 ssh2: ED25519 SHA256:abc", dev.user), "")));
            } else if k < 0.93 {
                backlog.push(("login".into(), rec(host, t, "systemd", "sshd-session", "fail", "", "", "", "Invalid user admin from 45.135.232.19 port 40122", "")));
            } else if k < 0.97 {
                backlog.push(("git-sync".into(), rec(host, t, "git-sync", "pull", "success", "Matrix", "", "/home/sam/Projects/MatrixProject/branches/main", "", "")));
            } else {
                backlog.push(("system".into(), rec(host, t, "systemd", "kernel", "warn", "", "", "", "usb 3-2: device descriptor read/64, error -71", "")));
            }
        }
        backlog.push(("build".into(), rec(host, t0 - 5000.0, "security-manager", "build", "success", "", "", "", "", "generation=651 version=26.05.20261013.a033e66")));
        for (ago, via, at) in [(4000.0, "sudo", "at a sudo prompt"), (30_000.0, "dankshell", "at the lock screen")] {
            backlog.push(("password".into(), rec(host, t0 - ago, "security-manager", "password", "fail", &dev.user, "", "", &format!("Wrong password for {} {at}", dev.user), &format!("via={via} program={via}"))));
        }
        backlog.push(("login".into(), rec(host, t0 - 9000.0, "systemd", "sudo", "success", "", "", "", &format!("{} : 3 incorrect password attempts ; TTY=pts/3 ; PWD=/ ; USER=root ; COMMAND=/run/current-system/sw/bin/nixos-rebuild switch", dev.user), "")));
        for (kind, v) in backlog {
            send(Msg::Rec(Rec { kind, backlog: true, r: v }));
        }
        send(Msg::BacklogDone(BacklogDone { kinds: vec!["sync-backup".into(), "file-changes".into(), "file-watch".into(), "login".into(), "git-sync".into(), "system".into(), "build".into()] }));
    }

    // Live.
    let mut cpu: f64 = if server { 55.0 } else { 20.0 };
    let mut mem: f64 = if server { 0.72 } else { 0.58 };
    let mut rx: f64 = 200_000.0;
    let mut tx_: f64 = 40_000.0;
    let mut bat: f64 = if phone { 64.0 } else { 71.0 };
    let mut counters: Vec<(u64, u64)> = vec![(1_000_000, 500_000); fleet.devices.len()];
    let mut conn_bytes: Vec<(u64, u64)> = vec![(10_000, 3_000); 8];
    let mut op_pct = 0.0;
    let mut sync_on = 0u64;
    let mut tick: u64 = 0;
    let mut extra_port = false;
    let ncores = if phone { 8 } else if server { 8 } else { 16 };
    loop {
        let t = now();
        cpu = r.walk(cpu, 3.0, 99.0, if server { 18.0 } else { 12.0 });
        mem = r.walk(mem, 0.3, 0.93, 0.01);
        rx = r.walk(rx, 2_000.0, 6_000_000.0, 400_000.0);
        tx_ = r.walk(tx_, 1_000.0, 1_500_000.0, 120_000.0);
        let syncing = sync_on > 0;
        let cores: Vec<f32> = (0..ncores).map(|_| (cpu * (0.4 + r.next() * 1.2)).clamp(0.0, 100.0) as f32).collect();
        let disks = if phone {
            vec![Disk { mount: "/data".into(), fs: String::new(), total: 112_554_029_056, used: 45_638_737_920 }, Disk { mount: "/storage/ABCD-1234".into(), fs: String::new(), total: 256_345_243_648, used: 240_017_473_536 }]
        } else if server {
            vec![Disk { mount: "/".into(), fs: "ext4".into(), total: 480_756_822_016, used: 399_636_967_424 }, Disk { mount: "/mnt/local-storage".into(), fs: "exfat".into(), total: 999_960_870_912, used: 885_763_735_552 }]
        } else {
            vec![Disk { mount: "/".into(), fs: "ext4".into(), total: 988_368_269_312, used: 856_591_355_904 }, Disk { mount: "/boot".into(), fs: "vfat".into(), total: 1_071_628_288, used: 77_754_368 }]
        };
        let tsr = if syncing { 2_500_000.0 } else { 20_000.0 };
        // The laptop is on the home's Wi-Fi, the server on its cable.
        let (card, kind, ssid) = if phone { ("wlan0", "wifi", "") } else if server { ("enp3s0", "ethernet", "") } else { ("wlp0s20f3", "wifi", "Home") };
        let nets = vec![
            Iface { name: card.into(), kind: kind.into(), rx_bps: rx + tsr, tx_bps: tx_ + tsr * 0.2, addrs: vec![home_ip(server).into()], ssid: ssid.into(), ..Default::default() },
            Iface { name: "tailscale0".into(), kind: "tailnet".into(), rx_bps: tsr, tx_bps: tsr * 0.2, ..Default::default() },
        ];
        if phone {
            bat = (bat - 0.01).max(5.0);
        } else if !server {
            bat = (bat + 0.02).min(100.0);
        }
        send(Msg::Sys(Sys {
            ts: t,
            uptime: 86400.0 * (1.5 + i as f64) + tick as f64,
            load: vec![(cpu / 100.0 * ncores as f64 * 0.8) as f32, 2.1, 1.9],
            ncpu: ncores,
            cpu: Some(cpu as f32),
            cores,
            mem_total: if phone { 5_827_633_152 } else { 16_190_365_696 },
            mem_used: ((if phone { 5_827_633_152.0 } else { 16_190_365_696.0 }) * mem) as u64,
            swap_total: 8_000_000_000,
            swap_used: 1_200_000_000,
            disks,
            io: vec![DiskIo { dev: "nvme0n1".into(), read_bps: r.next() * 40_000_000.0, write_bps: r.next() * 9_000_000.0, busy: (r.next() * 30.0) as f32 }],
            nets,
            temp: Some(if phone { 39.0 } else { 48.0 + cpu as f32 * 0.4 }),
            gpu_temp: (!server).then_some(51.0 + cpu as f32 * 0.35),
            battery_temp: (!server).then_some(32.5),
            battery: if server { None } else { Some(Battery { pct: bat as f32, status: if phone { "discharging".into() } else { "charging".into() }, ac: !phone }) },
            procs: 412,
            privacy: if i == 0 { Some(Privacy { tor: "on".into(), tor_order: "first".into(), vpn: "work".into(), vpn_iface: "tunvpn0".into(), vpn_via: "tor".into() }) } else { None },
            dns: vec!["100.100.100.100".into()],
        }));

        if !phone {
            // fct: a copy that goes 0 → 100 and starts again.
            if !server {
                op_pct += 2.5 + r.next() * 3.0;
                if op_pct > 100.0 {
                    op_pct = -20.0;
                }
                let items = if op_pct >= 0.0 {
                    vec![FctOp {
                        id: "demo-1".into(),
                        pid: 4242,
                        command: "cp".into(),
                        status: "running".into(),
                        percent: op_pct,
                        bytes_done: (op_pct * 42_000_000.0) as u64,
                        bytes_total: 4_200_000_000,
                        rate: format!("{:.1}MB/s", 80.0 + r.next() * 40.0),
                        eta: format!("0:{:02}", ((100.0 - op_pct) / 3.0) as u64),
                        current_file: format!("/home/sam/Videos/holiday-{:02}.mkv", (op_pct / 10.0) as u64 + 1),
                        source: "/home/sam/Videos".into(),
                        target: "/mnt/ssh-mjolnir/Storage/Videos".into(),
                        started: String::new(),
                    }]
                } else {
                    vec![]
                };
                send(Msg::Ops(Ops { items }));
            } else if tick % 30 < 20 {
                // A job owned by another host, copying between two endpoints.
                send(Msg::Ops(Ops { items: vec![FctOp {
                    id: "demo-relay".into(), pid: 4243, command: "scp".into(), status: "running".into(),
                    source: "logos:/Music/mix.flac".into(), target: "nebuchadnezzar:/Music/".into(),
                    percent: (tick % 30) as f64 * 5.0, bytes_total: 64_000_000, rate: "3.2 MB/s".into(),
                    ..Default::default()
                }] }));
            } else {
                send(Msg::Ops(Ops::default()));
            }

            if tick % 2 == 0 {
                let mut jobs = vec![];
                if server && (tick / 40) % 3 == 0 {
                    jobs.push(Job { pid: 9001, kind: "backup".into(), label: "borg create /mnt/local-storage/Backups/Pictures".into(), cmd: "borg create …".into(), user: "riley".into(), cpu: 70.0 + r.next() as f32 * 20.0, age: (tick % 40) as f64 });
                }
                if !server && (tick / 30) % 4 == 1 {
                    jobs.push(Job { pid: 0, kind: "build".into(), label: "nix is building (14 processes)".into(), cmd: String::new(), user: "nixbld".into(), cpu: 380.0, age: (tick % 30) as f64 });
                }
                if syncing {
                    jobs.push(Job { pid: 7777, kind: "sync".into(), label: "rsync casey@100.64.0.13:/storage/ABCD-1234/Download → ~/Downloads".into(), cmd: String::new(), user: dev.user.clone(), cpu: 12.0, age: sync_on as f64 });
                }
                // Every process, as an agent sends them while the screen
                // shows them: the busy ones and a long quiet tail.
                const PROGS: [(&str, &str, &str); 24] = [
                    ("firefox", "firefox", "sam"), ("syncthing", "syncthing", "sam"), ("Xwayland", "session 2", "sam"), ("rust-analyzer", "code", "sam"),
                    ("kitty", "Hyprland-kitty", "sam"), ("pipewire", "pipewire", "sam"), ("dockerd", "docker", "root"), ("jellyfin", "jellyfin", "jellyfin"),
                    ("sshd", "sshd", "root"), ("tailscaled", "tailscaled", "root"), ("systemd-journald", "systemd-journald", "root"), ("NetworkManager", "NetworkManager", "root"),
                    ("waybar", "waybar", "sam"), ("dunst", "dunst", "sam"), ("zsh", "Hyprland-kitty", "sam"), ("nvim", "Hyprland-kitty", "sam"),
                    ("matrix-logger", "logger", "root"), ("fct-watch", "fct-watch", "root"), ("nix-daemon", "nix-daemon", "root"), ("polkitd", "polkit", "polkituser"),
                    ("wireplumber", "wireplumber", "sam"), ("dbus-daemon", "dbus", "messagebus"), ("chromium", "chromium", "sam"), ("signal-desktop", "signal", "sam"),
                ];
                let mut all: Vec<Proc> = (0..60)
                    .map(|k| {
                        let (n, unit, user) = PROGS[k % PROGS.len()];
                        let user = if user == "sam" { dev.user.clone() } else { user.to_string() };
                        let busy = if k < 8 { (cpu as f32 / (k as f32 + 1.5)) * (0.5 + r.next() as f32) } else { (r.next() as f32 * 0.6).max(0.0) };
                        Proc { pid: 1000 + k as u32 * 37, user, name: n.to_string(), cmd: format!("{n} --some-flag {}", k / PROGS.len()), cpu: busy, rss: 900_000_000 / (k as u64 % 13 + 1) + (k as u64 * 1_300_000), age: 3600.0 * (k as f64 + 1.0), unit: unit.to_string() }
                    })
                    .collect();
                all.sort_by(|a, b| b.cpu.partial_cmp(&a.cpu).unwrap_or(std::cmp::Ordering::Equal));
                let top = all.iter().take(8).cloned().collect();
                send(Msg::Procs(Procs { top, jobs, all }));

                // Connections: bytes grow at their own pace.
                let ends: [(&str, &str, u16, &str); 6] = [
                    ("firefox", "140.82.114.25", 443, "lb-140-82-114-25-iad.github.com"),
                    ("firefox", "142.250.184.142", 443, "fra16s56-in-f14.1e100.net"),
                    ("claude", "34.149.66.165", 443, "165.66.149.34.bc.googleusercontent.com"),
                    ("syncthing", "100.64.0.12", 22000, ""),
                    ("ssh", "100.64.0.12", 2422, ""),
                    ("spotify", "35.186.224.25", 4070, "25.224.186.35.bc.googleusercontent.com"),
                ];
                let mut conns = Vec::new();
                for (k, (p, ip, port, name)) in ends.iter().enumerate() {
                    let busy = match k {
                        0 => 400_000.0 * r.next(),
                        2 => 60_000.0 * r.next(),
                        3 if syncing => 2_000_000.0,
                        5 => 160_000.0,
                        _ => 200.0 * r.next(),
                    };
                    conn_bytes[k].1 += (busy * 2.0) as u64;
                    conn_bytes[k].0 += (busy * 0.1) as u64;
                    conns.push(Conn { lip: home_ip(server).into(), lport: 40000 + k as u16, rip: ip.to_string(), rport: *port, rname: name.to_string(), process: p.to_string(), pid: 100 + k as u32, sent: conn_bytes[k].0, recv: conn_bytes[k].1, dir: "out".into(), uid: 0 });
                }
                if server {
                    conns.push(Conn { lip: "100.64.0.12".into(), lport: 2422, rip: "100.64.0.11".into(), rport: 51234, rname: String::new(), process: String::new(), pid: 0, sent: 1000 + tick * 300, recv: 900 + tick * 100, dir: "in".into(), uid: 0 });
                }
                let mut listen = vec![
                    Listen { proto: "tcp".into(), addr: "0.0.0.0".into(), port: 2422, process: String::new(), scope: "all".into(), uid: 0, iface: String::new() },
                    Listen { proto: "tcp".into(), addr: "0.0.0.0".into(), port: 22000, process: "syncthing".into(), scope: "all".into(), uid: 0, iface: String::new() },
                    Listen { proto: "udp".into(), addr: "0.0.0.0".into(), port: 41641, process: String::new(), scope: "all".into(), uid: 0, iface: String::new() },
                    Listen { proto: "tcp".into(), addr: "127.0.0.1".into(), port: 8384, process: "syncthing".into(), scope: "local".into(), uid: 0, iface: "lo".into() },
                ];
                if server {
                    listen.push(Listen { proto: "tcp".into(), addr: "100.64.0.12".into(), port: 8080, process: String::new(), scope: "tailnet".into(), uid: 0, iface: "tailscale0".into() });
                    listen.push(Listen { proto: "tcp".into(), addr: "100.64.0.12".into(), port: 8008, process: String::new(), scope: "tailnet".into(), uid: 0, iface: "tailscale0".into() });
                }
                if (tick / 50) % 2 == 1 && !server {
                    if !extra_port {
                        extra_port = true;
                    }
                    listen.push(Listen { proto: "tcp".into(), addr: "0.0.0.0".into(), port: 8000, process: "python3".into(), scope: "all".into(), uid: 0, iface: String::new() });
                } else {
                    extra_port = false;
                }
                // The home network's devices, as each machine's neighbour table has them.
                let n = |ip: &str, mac: &str, router: bool| Neigh { ip: ip.into(), mac: mac.into(), dev: card.into(), state: "reachable".into(), router };
                let mut neigh = vec![n("192.168.1.1", "6c:11:ba:a1:1e:e7", true), n("192.168.1.89", "4a:5f:f4:32:6b:10", false)];
                neigh.push(n(home_ip(!server), if server { "a4:c3:f0:00:33:44" } else { "3c:a9:f4:00:11:22" }, false));
                if server || (tick / 40) % 2 == 0 {
                    neigh.push(n("192.168.1.148", "fa:81:2d:e8:f8:c4", false));
                }
                if server {
                    neigh.push(n("192.168.1.50", "b8:27:eb:10:22:33", false));
                }
                send(Msg::Net(Net { conns, listen, neigh }));

                // Tailscale: the machines' counters, busier while a sync runs.
                let mut peers = Vec::new();
                for (k, d) in fleet.devices.iter().enumerate() {
                    if k == i {
                        continue;
                    }
                    let busy = if syncing && (k == 2 || i == 2) { 2_400_000.0 } else if (k == 1 || i == 1) && (tick / 40) % 3 == 0 { 900_000.0 } else { 2_000.0 * r.next() };
                    counters[k].0 += (busy * 2.0) as u64;
                    counters[k].1 += (busy * 0.15 * 2.0) as u64;
                    peers.push(Peer { name: d.name.clone(), ip: d.ip.clone(), ips: vec![d.ip.clone()], os: "linux".into(), online: true, active: busy > 5000.0 || i == 0 || k == 0, rx: counters[k].0, tx: counters[k].1, rx_bps: busy, tx_bps: busy * 0.15, path: demo_path(i, k), last_seen: String::new(), exit: false });
                }
                send(Msg::Tailscale(Tailscale { state: "Running".into(), ip: dev.ip.clone(), ips: vec![dev.ip.clone()], peers }));
            }

            // Units: a sync runs for a while every couple of minutes.
            if tick % 3 == 0 {
                let pair = if server { "logos-camera-to-storage" } else { "logos-sd-download-to-nebuchadnezzar" };
                if sync_on == 0 && tick % 90 == 30 {
                    sync_on = 1;
                    send(Msg::Rec(Rec { kind: "sync-backup".into(), backlog: false, r: rec(&dev.name, t, "sync-backup-manager", "rsync", "started", pair, "", "", "", "") }));
                }
                let mut units = vec![
                    Unit { unit: "matrix-logger.service".into(), scope: "system".into(), active: "active".into(), sub: "running".into(), desc: String::new(), since: None },
                    Unit { unit: "matrix-fct-watch.service".into(), scope: "system".into(), active: "active".into(), sub: "running".into(), desc: String::new(), since: None },
                    Unit { unit: "matrix-security-manager-network-device-watch.service".into(), scope: "system".into(), active: "active".into(), sub: "running".into(), desc: String::new(), since: None },
                    Unit { unit: "matrix-syncthing-log-tailer.service".into(), scope: "user".into(), active: "active".into(), sub: "running".into(), desc: String::new(), since: None },
                ];
                units.push(Unit {
                    unit: format!("matrix-sync-backup-manager-sync-{pair}.service"),
                    scope: "user".into(),
                    active: if sync_on > 0 { "activating".into() } else { "inactive".into() },
                    sub: if sync_on > 0 { "start".into() } else { "dead".into() },
                    desc: String::new(),
                    since: if sync_on > 0 { Some(t - sync_on as f64) } else { None },
                });
                let failed = if server { vec![] } else { vec![Unit { unit: "vdirsyncer-sync.service".into(), scope: "user".into(), active: "failed".into(), sub: "failed".into(), desc: String::new(), since: None }] };
                let timers = vec![Timer { unit: format!("matrix-sync-backup-manager-sync-{pair}.timer"), activates: format!("matrix-sync-backup-manager-sync-{pair}.service"), scope: "user".into(), next: Some(t + 1800.0 - (tick % 1800) as f64), last: Some(t - 600.0) }];
                send(Msg::Units(Units { units, failed, timers }));
            }
            if sync_on > 0 {
                sync_on += 1;
                if sync_on > 45 {
                    sync_on = 0;
                    let pair = if server { "logos-camera-to-storage" } else { "logos-sd-download-to-nebuchadnezzar" };
                    let ok = r.next() > 0.3;
                    send(Msg::Rec(Rec {
                        kind: "sync-backup".into(),
                        backlog: false,
                        r: rec(&dev.name, t, "sync-backup-manager", "rsync", if ok { "success" } else { "fail" }, pair, "", "", if ok { "" } else { "Connection to the remote host timed out — it may be offline, asleep, or unreachable on the network right now." }, ""),
                    }));
                }
            }

            // Syncthing.
            if tick % 2 == 1 {
                let phase = (tick % 60) as f64 / 60.0;
                let devices = fleet.devices.iter().enumerate().filter(|(k, _)| *k != i).map(|(k, d)| StDevice { id: format!("ID{k}"), name: d.name.clone(), connected: k != 2 || tick % 100 < 70, paused: false, address: format!("tcp://{}:22000", d.ip), in_total: 0, out_total: 0, in_bps: if phase < 0.5 { 300_000.0 } else { 0.0 }, out_bps: 2000.0 }).collect();
                // Each machine's paths: the server keeps its under ~/Storage.
                let docs = if server { "/home/riley/Storage/Documents".to_string() } else { format!("/home/{}/Documents", dev.user) };
                let others: Vec<String> = fleet.devices.iter().filter(|d| d.name != dev.name && d.nixos).map(|d| d.name.clone()).collect();
                let folders = vec![
                    StFolder { id: "docs".into(), label: "Documents".into(), path: docs, state: "idle".into(), global_bytes: 12_000_000_000, in_sync_bytes: 12_000_000_000, need_bytes: 0, need_files: 0, errors: 0, devices: others.clone() },
                    StFolder { id: "projects".into(), label: "Projects".into(), path: format!("/home/{}/Projects", dev.user), state: "idle".into(), global_bytes: 30_000_000_000, in_sync_bytes: 30_000_000_000, need_bytes: 0, need_files: 0, errors: 0, devices: others.clone() },
                    StFolder { id: "music".into(), label: "music".into(), path: if server { "/home/riley/Storage/Voice/Music".into() } else { format!("/home/{}/Voice/Music", dev.user) }, state: "idle".into(), global_bytes: 90_000_000_000, in_sync_bytes: 90_000_000_000, need_bytes: 0, need_files: 0, errors: 0, devices: vec!["logos".into()] },
                    StFolder {
                        id: "sec".into(),
                        label: "matrix-security-manager".into(),
                        path: format!("/home/{}/.local/share/matrix/security-manager", dev.user),
                        state: if phase < 0.5 { "syncing".into() } else { "idle".into() },
                        global_bytes: 80_000_000,
                        in_sync_bytes: if phase < 0.5 { (80_000_000.0 * (0.3 + phase)) as u64 } else { 80_000_000 },
                        need_bytes: if phase < 0.5 { (80_000_000.0 * (0.7 - phase)) as u64 } else { 0 },
                        need_files: if phase < 0.5 { 3 } else { 0 },
                        errors: 0,
                        devices: vec!["mjolnir".into(), "nebuchadnezzar".into()].into_iter().filter(|d: &String| *d != dev.name).collect(),
                    },
                ];
                send(Msg::Syncthing(Syncthing { ok: true, err: String::new(), devices, folders, config_only: false }));
                if phase < 0.5 && r.next() < 0.5 {
                    let item = format!("{}-network_devices.json", r.pick(&["mjolnir", "nebuchadnezzar"]));
                    send(Msg::StItem(StItem { folder: "matrix-security-manager".into(), item, action: "update".into(), phase: "finished".into(), error: String::new(), ts: t }));
                }
            }

            if tick % 5 == 0 {
                let mut items = vec![Session { id: "2".into(), user: dev.user.clone(), remote: false, from: String::new(), service: "login".into(), tty: "tty1".into(), seat: "seat0".into(), class: "user".into(), state: "active".into(), since: Some(t - 50_000.0) }];
                if server || (tick / 60) % 2 == 1 {
                    items.push(Session { id: "55".into(), user: dev.user.clone(), remote: true, from: if server { "100.64.0.11".into() } else { "100.64.0.12".into() }, service: "sshd".into(), tty: String::new(), seat: String::new(), class: "user".into(), state: "active".into(), since: Some(t - 600.0) });
                }
                send(Msg::Sessions(Sessions { items, keys: vec![KeyFile { path: format!("/home/{}/.ssh/authorized_keys", dev.user), count: 3, mtime: t - 86400.0 * 9.0 }] }));
            }
            if server && tick % 10 == 0 {
                let containers = ["nextcloud", "synapse", "anythingllm", "karakeep", "freshrss", "n8n"].iter().map(|n| Container { name: n.to_string(), image: format!("{n}:pinned"), state: "running".into(), status: "Up 2 days".into(), ports: String::new() }).collect();
                send(Msg::Docker(Docker { ok: true, err: String::new(), containers }));
            }

            // Its disks and the folders at their tops.
            if tick % 20 == 0 {
                let home = format!("/home/{}", dev.user);
                let folders = |names: &[&str]| names.iter().map(|s| s.to_string()).collect::<Vec<_>>();
                let mut items = vec![Place {
                    path: home,
                    kind: "home".into(),
                    label: "home".into(),
                    mounted: true,
                    total: 988_368_269_312,
                    used: 856_591_355_904,
                    folders: if server { folders(&["Projects", "Storage"]) } else { folders(&["Backups", "Documents", "Downloads", "Music", "Pictures", "Projects", "Videos", "Voice"]) },
                }];
                if server {
                    items.push(Place { path: "/mnt/local-storage".into(), kind: "drive".into(), label: "local-storage".into(), mounted: true, total: 999_960_870_912, used: 885_763_735_552, folders: folders(&["Backups", "Data", "Logs", "Pictures"]) });
                } else {
                    items.push(Place { path: "/mnt/cloud-mega".into(), kind: "cloud".into(), label: "mega".into(), mounted: true, total: 107_374_182_400, used: 41_000_000_000, folders: folders(&["Archive", "Shared"]) });
                    items.push(Place { path: "/mnt/cloud-drive".into(), kind: "cloud".into(), label: "drive".into(), mounted: false, ..Default::default() });
                }
                send(Msg::Places(Places { items }));
            }

            // Downloads: a file that grows, then lands under its own name.
            if !server {
                let dl = format!("/home/{}/Downloads", dev.user);
                let f = |name: &str, size: u64, ago: f64| DlFile { name: name.into(), size, mtime: t - ago, dir: false };
                let mut files = vec![
                    f("invoice-2026-11.pdf", 182_044, 3_400.0),
                    f("IMG_2041.jpg", 3_120_455, 9_000.0),
                    f("dejavu-3.1.1-debug-arm64-v8a.apk", 148_799_488, 20_000.0),
                    f("notes.md", 4_180, 60_000.0),
                    f("song.flac", 31_550_000, 90_000.0),
                    f("report.pdf", 307_618, 150_000.0),
                ];
                let cycle = tick % 60;
                if cycle < 40 {
                    files.insert(0, f("nixos-26.05-x86_64.iso.part", cycle * 28_000_000, 0.0));
                } else {
                    files.insert(0, f("nixos-26.05-x86_64.iso", 1_120_000_000, (cycle - 40) as f64));
                }
                send(Msg::Downloads(Downloads { dirs: vec![DlDir { path: dl, files }] }));
            }

            // Things happening.
            if r.next() < 0.12 {
                let file = r.pick(&["invoice.pdf", "IMG_2041.jpg", "todo.md", "track01.flac"]);
                let cmd = r.pick(&["cp", "mv", "rm"]);
                send(Msg::Rec(Rec { kind: "file-changes".into(), backlog: false, r: rec(&dev.name, t, "fct", cmd, "success", file, &format!("/home/{}/Downloads/{file}", dev.user), if cmd == "rm" { "" } else { "/home/x/Documents" }, &format!("Command: {cmd} {file}"), "via=shell caller=zsh") }));
            }
            if r.next() < 0.08 {
                let prog = r.pick(&["code", "firefox", "gradle", "nix"]);
                send(Msg::Rec(Rec { kind: "file-watch".into(), backlog: false, r: rec(&dev.name, t, "fct-watch", prog, "success", "src", &format!("/home/{}/Projects/app/src", dev.user), "", &format!("modified 2 files. Command: {prog}"), "action=modified") }));
            }
            if r.next() < 0.03 {
                let bad = r.next() < 0.4;
                let line = if bad { "Invalid user oracle from 185.220.101.4 port 52200".to_string() } else { format!("Accepted publickey for {} from 100.70.50.{} port 50022 ssh2", dev.user, if server { 2 } else { 1 }) };
                send(Msg::Rec(Rec { kind: "login".into(), backlog: false, r: rec(&dev.name, t, "systemd", "sshd-session", if bad { "fail" } else { "success" }, "", "", "", &line, "") }));
            }
        }
        tick += 1;
        std::thread::sleep(Duration::from_millis(1000));
    }
}

fn answer(cmd: &str, host: &str, fleet: &Fleet, server: bool) -> Value {
    match cmd {
        "health" => {
            let mut rows = vec![];
            let row = |o: &str, s: &str, c: &str, d: &str| json!({"outcome": o, "service": s, "check": c, "detail": d});
            rows.push(row("pass", "matrix", "--help renders", ""));
            rows.push(row("pass", "matrix", "journal readable", ""));
            rows.push(row("pass", "logger", "matrix-logger.service", ""));
            rows.push(row("pass", "logger", "log files are being written", "newest: login, just now"));
            rows.push(row("pass", "fct", "cp copies contents", ""));
            rows.push(row("pass", "fct", "rm trashes rather than deletes", ""));
            rows.push(row("pass", "syncthing", "syncthing.service", ""));
            rows.push(row(if server { "fail" } else { "pass" }, "sync-backup-manager", "repo mjolnir-videos", if server { "no repository at /mnt/local-storage/Backups/Videos" } else { "" }));
            rows.push(row("pass", "system", "no failed system units", ""));
            if !server {
                rows.push(row("fail", "system", "vdirsyncer-sync.service", "failed (exit-code) — see journalctl --user -u <unit>"));
            }
            rows.push(row("warn", "system", "boot 31 Oct 09:12", "ran 2d 3h, ended without a clean shutdown (crash, power cut or reset)"));
            rows.push(row("pass", "flake", "nixpkgs", "NixOS/nixpkgs a033e66b21, 20 days old"));
            rows.push(row("warn", "flake", "home-manager", "nix-community/home-manager locked 41 days ago (5ac3d2)"));
            rows.push(row("pass", "secret", "tailscale key expiry", "142 days left, until 2027-03-24"));
            rows.push(row("warn", "secret", "github.token", "23 days left, until 2026-11-25"));
            rows.push(row("pass", "secret", "openai.key", "201 days left, until 2027-05-22"));
            rows.push(row("fail", "secret", "deezer.arl", "6 days left — rotate before 2026-11-08"));
            rows.push(row("pass", "secret", "matrix.token", "never expires"));
            rows.push(row("skip", "dpi-proxy", "enabled on this host", ""));
            rows.push(row("pass", "secret", "never expire", "212 items of the vault (passwords, SSH keys, …)"));
            rows.push(row("pass", "system", if server { "generation 647" } else { "generation 640" }, "built 2h ago · running"));
            rows.push(row("pass", "system", "disk /", "86% used, 132 GB free of 988 GB"));
            for dir in ["/var/lib/matrix", "/run/matrix", "/var/lib/matrix-vault"] {
                rows.push(row("pass", "path", dir, "root:root 755"));
            }
            if server {
                rows.push(row("fail", "path", "/home/riley/Storage/Data", "belongs to root, the config says riley"));
            }
            // What this machine sees of the phone.
            for (o, area, c, d) in [
                ("pass", "tailnet", "online", "100.64.0.13"),
                ("fail", "tailnet", "key expiry", "EXPIRED — log the phone in to Tailscale again"),
                ("pass", "tailnet", "tailscale ping", "direct, 12ms"),
                ("pass", "ssh", "login", "casey@100.64.0.13:2422"),
                ("pass", "network", "internet", "connectivitycheck.gstatic.com answers"),
                ("pass", "apps", "installed", "all 61 apps of the config"),
                ("warn", "settings", "Screen timeout", "30000 here, the config says 60000"),
            ] {
                rows.push(row(o, &format!("logos/{area}"), c, d));
            }
            json!({"host": host, "rows": rows})
        }
        "shield" => {
            let general = json!({
                "host": host,
                "firewall": {"enabled": true, "unit": "firewall.service", "state": "active", "allowedTCP": [], "allowedUDP": [41641], "trusted": ["tailscale0"]},
                "ports": {"listening": 9, "open": if server { json!(["tcp 8080"]) } else { json!([]) }},
                "ssh": {"enabled": true, "state": "active", "ports": [2422], "passwordLogin": false, "rootLogin": "no"},
                "logins24h": {"outsideSources": if server { 2 } else { 0 }, "outsideFailed": if server { 7 } else { 0 }, "failed": 1, "accepted": 12},
                "vpn": if server { json!({"state": "off", "mode": "off"}) } else { json!({"state": "on", "mode": "on", "name": "work", "chain": "this machine → Tor → VPN → internet"}) },
                "tor": if server { json!({"state": "off", "order": "first"}) } else { json!({"state": "on", "order": "first", "chain": "this machine → Tor → VPN → internet"}) },
                "tailscale": {"state": "Running", "ip": "100.70.50.x", "exitNode": ""},
                "watchers": [{"unit": "matrix-security-manager-boot-watch", "state": "active"}, {"unit": "matrix-security-manager-build-watch", "state": "active"}, {"unit": "matrix-security-manager-network-device-watch", "state": "active"}],
                "fileWatch": {"auditd": "active", "fctWatch": "active"},
                "antivirus": if server { "off" } else { "active" },
                "docker": {"enabled": true, "published": if server { json!(["tcp 8080"]) } else { json!([]) }}
            });
            let ports = json!([
                {"proto": "tcp", "address": "0.0.0.0, [::]", "port": 2422, "process": "", "scope": "all", "open": false, "verdict": "blocked: only tailscale0 gets through", "client": false, "reach": ["tailscale0"]},
                {"proto": "tcp", "address": "0.0.0.0", "port": 8080, "process": "", "scope": "all", "open": server, "verdict": if server { "open: published by Docker (nextcloud), past the firewall" } else { "blocked by the firewall" }, "client": false},
                {"proto": "udp", "address": "0.0.0.0", "port": 41641, "process": "", "scope": "all", "open": true, "verdict": "open: the firewall allows it", "client": false, "reach": ["every card"]},
                {"proto": "tcp", "address": "127.0.0.1", "port": 8384, "process": "syncthing", "scope": "local", "open": false, "verdict": "this machine only", "client": false}
            ]);
            let other = if server { "100.64.0.11" } else { "100.64.0.12" };
            let logins = json!({"sources": [
                {"ip": other, "class": "tailnet", "accepted": 77, "failed": 1, "invalid": 0, "probes": 3, "users": ["sam"], "first": now() - 600000.0, "last": now() - 3000.0},
                {"ip": "185.220.101.4", "class": "outside", "accepted": 0, "failed": 0, "invalid": if server { 7 } else { 0 }, "probes": 12, "users": ["oracle", "admin"], "first": now() - 90000.0, "last": now() - 8000.0}
            ]});
            let knocks = json!({"logged": true, "sources": if server { json!([
                {"ip": "192.168.1.89", "class": "lan", "via": ["enp3s0"], "count": 4,
                 "links": [{"via": "enp3s0", "dst": home_ip(server), "srcMac": "4a:5f:f4:32:6b:10", "dstMac": "3c:a9:f4:00:11:22"}],
                 "ports": [{"proto": "tcp", "port": 22000, "count": 4}], "first": now() - 9000.0, "last": now() - 1200.0},
                {"ip": "185.220.101.4", "class": "outside", "via": ["enp3s0"], "count": 3,
                 "links": [{"via": "enp3s0", "dst": home_ip(server), "srcMac": "6c:11:ba:a1:1e:e7", "dstMac": "3c:a9:f4:00:11:22"}],
                 "ports": [{"proto": "tcp", "port": 22, "count": 2}, {"proto": "tcp", "port": 23, "count": 1}], "first": now() - 9000.0, "last": now() - 8000.0}
            ]) } else { json!([]) }});
            let sudo = json!({"uses": [
                {"t": now() - 3600.0, "user": "sam", "as": "root", "command": "/run/current-system/sw/bin/nixos-rebuild switch --flake .#nebuchadnezzar --impure", "ok": true, "problem": ""},
                {"t": now() - 86400.0, "user": "sam", "as": "root", "command": "", "ok": false, "problem": "wrong password"}
            ]});
            // Each device, first seen that long ago, and which machine saw it when.
            // The phone left home 40 minutes ago; a new device came and went.
            let (laptop, srv) = (fleet.devices[0].name.as_str(), fleet.devices.get(1).map(|d| d.name.as_str()).unwrap_or(host));
            let device = |mac: &str, name: &str, ip: &str, first: i64, seen: &[(&str, i64)]| {
                let seen_by: Vec<Value> = seen.iter().map(|(h, ago)| json!({"host": h, "last_seen": time_ago(*ago), "wifi": if *h == laptop { "Home" } else { "unknown" }})).collect();
                json!({"mac": mac, "name": name, "ip": ip, "first_seen": time_ago(first), "last_seen": time_ago(seen[0].1), "last_host": seen[0].0, "wifi": seen_by[0]["wifi"], "seen_by": seen_by})
            };
            let devices = json!([
                device("6c:11:ba:a1:1e:e7", "", "192.168.1.1", 90_000 * 90, &[(srv, 1), (laptop, 4)]),
                device("fa:81:2d:e8:f8:c4", "", "192.168.1.148", 90_000 * 9, &[(srv, 1), (laptop, 4)]),
                device("4a:5f:f4:32:6b:10", "printer", "192.168.1.89", 90_000 * 40, &[(laptop, 2), (srv, 3)]),
                device("d8:3a:dd:55:66:77", "", "192.168.1.61", 1_500, &[(srv, 1_500)]),
                device("a2:41:c4:a8:62:d8", "logos", "192.168.1.20", 90_000 * 60, &[(laptop, 2_400), (srv, 2_600)]),
            ]);
            let wifi = json!([
                {"wifi": "Home", "trusted": true, "devices": 9, "hosts": [laptop], "last_seen": time_ago(2)},
                {"wifi": "Cafe-5G", "trusted": false, "devices": 3, "hosts": [laptop], "last_seen": time_ago(400_000)}
            ]);
            let system = json!({
                "diskEncrypted": !server, "secureBoot": "off", "rebootNeeded": server, "version": "26.05.20261115.94c3211",
                "packagesDate": now() - 17.0 * 86400.0, "generation": "796", "generationTime": now() - 7200.0, "kernel": "6.18.64",
                "passwordlessSudo": if server { json!([]) } else { json!(["/run/current-system/sw/bin/nixos-rebuild", "/run/current-system/sw/bin/nix-collect-garbage"]) },
                "accounts": ["sam"], "antivirus": {"state": if server { "off" } else { "active" }, "databaseTime": now() - 40000.0, "found7d": 0},
                "failedUnits": if server { json!(["docker-nocodb.service"]) } else { json!([]) }
            });
            let day = 86400.0;
            let packages = json!({"checked": now() - 1500.0, "current": true,
                "updated": [
                    {"name": "libpng", "previous": "1.6.50", "version": "1.6.51", "at": now() - 7200.0},
                    {"name": "zlib", "previous": "1.3", "version": "1.3.1", "at": now() - 3.0 * day}
                ],
                "run": {"ok": !server, "at": now() - 1500.0, "why": if server { "The Nixpkgs sources changed. NixOS release upgrades are manual." } else { "" }},
                "packages": [
                    {"name": "openssl", "version": "3.6.0", "score": 9.8, "held": false, "since": now() - 12.0 * day, "problems": [
                        {"cve": "CVE-2026-31111", "score": 9.8, "text": "A made-up overflow lets a server run code in a client that connects to it."},
                        {"cve": "CVE-2026-31112", "score": 7.5, "text": "A made-up loop lets anyone keep a server busy."}]},
                    {"name": "libtiff", "version": "4.7.1", "score": 5.5, "held": false, "since": now() - 40.0 * day, "problems": [{"cve": "CVE-2026-20202", "score": 5.5, "text": "A made-up picture stops the program that opens it."}]},
                    {"name": "jq", "version": "1.8.1", "score": 0, "held": false, "since": now() - 2.0 * day, "problems": [{"cve": "CVE-2026-40404", "score": null, "text": ""}]},
                    {"name": "curl", "version": "8.17.0", "score": 6.1, "held": true, "since": now() - 3.0 * day, "problems": [{"cve": "CVE-2026-30303", "score": 6.1, "text": "A made-up redirect sends a password to another host."}]}
                ]});
            json!({"general": general, "ports": ports, "logins": logins, "knocks": knocks, "sudo": sudo, "devices": devices, "wifi": wifi, "system": system, "packages": packages,
                "version": {"releases": {"25.11": "unmaintained", "26.05": "deprecated", "26.11": "stable", "unstable": "rolling"}}, "errors": {}})
        }
        "sync" => {
            let names: Vec<String> = fleet.devices.iter().map(|d| d.name.clone()).collect();
            let (laptop, srv, phone) = (names[0].clone(), names.get(1).cloned().unwrap_or_default(), names.get(2).cloned().unwrap_or_default());
            let mut hosts = serde_json::Map::new();
            hosts.insert(laptop.clone(), json!({
                "pairs": [
                    {"name": "logos-sd-download-to-nebuchadnezzar", "interval": "2h", "source": {"host": phone, "path": "/storage/ABCD-1234/Download"}, "target": {"path": "/home/sam/Downloads"}, "move": "15d"},
                    {"name": "logos-emulated-download-to-nebuchadnezzar", "interval": "2h", "source": {"host": phone, "path": "/storage/emulated/0/Download"}, "target": {"path": "/home/sam/Downloads"}, "move": "15d"},
                    {"name": "nebuchadnezzar-music-to-mjolnir", "interval": "1h", "source": {"host": laptop, "path": "/home/sam/Voice"}, "target": {"host": srv, "path": "/home/riley/Storage/Voice"}, "move": false},
                    {"name": "nebuchadnezzar-pictures-to-mjolnir", "interval": "1h", "source": {"path": "/home/sam/Pictures"}, "target": {"host": srv, "path": "/home/riley/Storage/Pictures"}},
                    {"name": "nebuchadnezzar-videos-to-mjolnir", "interval": "1h", "source": {"path": "/home/sam/Videos"}, "target": {"host": srv, "path": "/home/riley/Storage/Videos"}}
                ],
                "backups": [
                    {"name": "nebuchadnezzar-projects", "interval": "1d", "source": "/home/sam/Projects", "repository": "/home/sam/Backups/projects", "keep": {"daily": 7}}
                ]
            }));
            hosts.insert(srv.clone(), json!({
                "pairs": [
                    {"name": "nebuchadnezzar-logs-to-storage", "interval": "30min", "source": {"host": laptop, "path": "/home/sam/.local/share/matrix"}, "target": {"path": "/mnt/local-storage/Logs"}, "requireMount": "/mnt/local-storage"},
                    {"name": "mjolnir-logs-to-storage", "interval": "30min", "source": {"path": "/home/riley/.local/share/matrix"}, "target": {"path": "/mnt/local-storage/Logs"}, "requireMount": "/mnt/local-storage"},
                    {"name": "nebuchadnezzar-backup-to-storage", "interval": "6h", "source": {"host": laptop, "path": "/home/sam/Backups"}, "target": {"path": "/mnt/local-storage/Data/AppData/nebuchadnezzar"}, "requireMount": "/mnt/local-storage"},
                    {"name": "logos-camera-to-storage", "interval": "30min", "source": {"host": phone, "path": "/storage/emulated/0/DCIM/Camera"}, "target": {"path": "/home/riley/Storage/Pictures/Camera"}},
                    {"name": "logos-call-recordings-to-mjolnir", "interval": "30min", "source": {"host": phone, "path": "/storage/emulated/0/Recordings/Call recordings"}, "target": {"path": "/home/riley/Storage/Voice/Sound/Call recordings"}, "move": "20d"},
                    {"name": "logos-sd-pictures-to-mjolnir", "interval": "30min", "source": {"host": phone, "path": "/storage/ABCD-1234/Pictures"}, "target": {"path": "/home/riley/Storage/Pictures"}},
                    {"name": "mjolnir-rom-to-logos", "interval": "1d", "source": {"path": "/home/riley/Storage/Programs/Android/Rom"}, "target": {"host": phone, "path": "/storage/ABCD-1234/Programs/Rom"}},
                    {"name": "pictures-to-storage", "interval": "30min", "source": {"path": "/home/riley/Storage/Pictures"}, "target": {"path": "/mnt/local-storage/Pictures"}}
                ],
                "backups": [
                    {"name": "mjolnir-documents", "interval": "6h", "source": "/home/riley/Storage/Documents", "repository": "/mnt/local-storage/Backups/Documents", "keep": {"daily": 7, "weekly": 4, "monthly": 12}},
                    {"name": "mjolnir-pictures", "interval": "6h", "source": "/home/riley/Storage/Pictures", "repository": "/mnt/local-storage/Backups/Pictures", "keep": {"daily": 7, "weekly": 4, "monthly": 12}},
                    {"name": "mjolnir-videos", "interval": "6h", "source": "/home/riley/Storage/Videos", "repository": "/mnt/local-storage/Backups/Videos", "keep": {"daily": 7, "weekly": 4, "monthly": 12}},
                    {"name": "mjolnir-voice", "interval": "6h", "source": "/home/riley/Storage/Voice", "repository": "/mnt/local-storage/Backups/Voice", "keep": {"daily": 7, "weekly": 4, "monthly": 12}},
                    {"name": "mjolnir-appdata", "interval": "1h", "source": "/home/riley/Storage/Data/AppData", "repository": "/mnt/local-storage/Backups/AppData", "keep": {"daily": 10, "weekly": 6, "monthly": 14}}
                ]
            }));
            json!({"config": {"hosts": hosts}, "drives": []})
        }
        "actions" => linux_actions(server),
        c if c.starts_with("act ") => act_answer(&c["act ".len()..]),
        _ => Value::Null,
    }
}

/// What a made-up NixOS machine can do: the laptop has a desktop, the
/// server only power, Bluetooth and its speakers.
pub fn linux_actions(server: bool) -> Value {
    let has: &[&str] = if server {
        &["logind:CanReboot", "logind:CanPowerOff", "logind:CanSuspend", "bluetooth", "audio", "player", "curl"]
    } else {
        &["logind:CanReboot", "logind:CanPowerOff", "logind:CanSuspend", "logind:CanHibernate", "wifi", "bluetooth", "dms", "screencatcher", "niri", "audio", "mic", "player", "backlight", "profiles", "vpn", "proton", "vpn-auto", "curl"]
    };
    let now: HashMap<String, String> = [
        ("wifi", "on"), ("hotspot", "off"), ("airplane", "off"), ("bluetooth", "off"), ("dark", "on"), ("nightlight", "off"), ("caffeine", "off"), ("dnd", "off"),
        ("record", "off"), ("screen", "on"), ("sound", "on"), ("volume", "55%"), ("mic", "off"), ("profile", "balanced"), ("brightness", "60%"), ("vpn", "off"), ("vpn-auto", "on"),
    ]
    .iter()
    .map(|(k, v)| (k.to_string(), v.to_string()))
    .collect();
    crate::actions::listing(crate::actions::LINUX, &|n| has.contains(&n), &now, &HashMap::new(), if server { "riley" } else { "sam" })
}

/// A made-up machine runs nothing: it says so, and its "location" is a
/// made-up place.
fn act_answer(name: &str) -> Value {
    if name == "location" {
        let (lat, lon) = (41.0255, 28.9744);
        return json!({ "text": format!("{lat:.6}, {lon:.6} · ±15 m · fused fix from 2m 10s ago (made up)"), "lat": lat, "lon": lon, "source": "fused", "map": crate::actions::map_url(lat, lon, 16) });
    }
    json!({ "text": format!("done — the demo runs nothing, so `{name}` changed nothing") })
}

/// The demo's security answer, for a test's state.
#[cfg(test)]
pub fn shield_answer(fleet: &Fleet, server: bool) -> Value {
    answer("shield", "", fleet, server)
}

/// The demo's `matrix sync config` answer, for a test's state.
#[cfg(test)]
pub fn sync_answer(fleet: &Fleet) -> Value {
    answer("sync", "", fleet, false)
}

fn time_ago(secs: i64) -> String {
    (chrono::Local::now() - chrono::Duration::seconds(secs)).to_rfc3339()
}

/// A made-up phone, through the real Android path: the output Android's
/// commands would print, fed to android.rs as a phone's agent sends it.
fn phone(i: usize, dev: Device, fleet: Fleet, tx: Sender<Event>, slot: CmdSlot) {
    use std::sync::{Arc, Mutex};
    let send = |m: Msg| {
        let _ = tx.send(Event::Msg(i, m));
    };
    let parser = Arc::new(Mutex::new(crate::android::Android::new(&dev.name)));
    std::thread::sleep(Duration::from_millis(300 + i as u64 * 500));
    let _ = tx.send(Event::Link(i, LinkState::Online { agent: "android".into(), note: String::new() }));
    send(Msg::Hello(Hello {
        v: PROTO,
        host: dev.name.clone(),
        agent: "android".into(),
        kind: "android".into(),
        user: dev.user.clone(),
        os: "Android 16 · M2007J20CG".into(),
        kernel: "4.14.357".into(),
        boot: now() - 5.0 * 3600.0,
        generation: "68".into(),
    }));
    let facts = "@@props\nro.build.version.release=16\nro.build.version.security_patch=2026-08-01\nro.boot.verifiedbootstate=green\nro.boot.flash.locked=1\nro.crypto.state=encrypted\nro.crypto.type=file\n\
@@selinux\nEnforcing\n@@magisk\n31.1:MAGISK:R\n@@policies\nuid=10355|policy=2|until=0\nuid=10343|policy=2|until=0\nuid=10362|policy=1|until=0\n\
@@packages\npackage:com.termux uid:10355\npackage:com.machiav3lli.backup uid:10343\npackage:org.adaway uid:10362\npackage:org.mozilla.fennec_fdroid uid:10170\npackage:org.thoughtcrime.securesms uid:10201\npackage:com.zorinos.zorin_connect uid:10399\n\
@@sshd\nPort 2422\nListenAddress 127.0.0.1:2422\nPasswordAuthentication no\nPermitRootLogin no\n\
@@keys\n1793600000|1|/data/adb/nixup/etc/ssh/authorized_keys.d/casey\n@@manager\nname=Nixup\nversion=0.1.6\ngeneration=68\ndata=/data/adb/nixup\n\
@@syncthing\n<folder id=\"music\" label=\"music\" path=\"/storage/ABCD-1234/Music\" type=\"sendreceive\">\n<device id=\"AAA\" introducedBy=\"\">\n<device id=\"BBB\" introducedBy=\"\">\n</folder>\n\
<folder id=\"obsidian\" label=\"obsidian\" path=\"/storage/ABCD-1234/Documents/Obsidian\" type=\"sendreceive\">\n<device id=\"AAA\" introducedBy=\"\">\n</folder>\n\
<device id=\"AAA\" name=\"logos\" compression=\"metadata\">\n<device id=\"BBB\" name=\"nebuchadnezzar\" compression=\"metadata\">\n\
@@wifi\nWifi is connected to \"Cafe-5G\"\n\
@@battery\n  level: 74\n  health: 2\n  temperature: 291\n@@settings\nadb_enabled=1\n";
    // Where its switches are, as android.sh's "state" says it.
    let state = "@@settings\nwifi_on=0\nbluetooth_on=0\nmobile_data=0\nmobile_data1=1\nairplane_mode_on=0\nzen_mode=0\nadb_enabled=1\nadb_wifi_enabled=0\nlow_power=1\n\
location_mode=1\nui_night_mode=2\nnight_display_activated=1\naccelerometer_rotation=0\nscreen_brightness_mode=1\nscreen_off_timeout=30000\n\
adb_tcp_port=5555\nhotspot=0\ndata_saver=Restrict background status: disabled\nscreen=  mWakefulness=Awake\nrecording=\ntorch=0\n";
    if let Ok(mut p) = parser.lock() {
        for m in p.feed("facts", facts) {
            send(m);
        }
        p.feed("state", state);
    }
    {
        let (ctx, crx) = channel::<Cmd>();
        slot(ctx);
        let (parser, tx2) = (parser.clone(), tx.clone());
        std::thread::spawn(move || {
            while let Ok(cmd) = crx.recv() {
                std::thread::sleep(Duration::from_secs(2));
                let reply = match cmd.cmd.strip_prefix("act ") {
                    Some(name) => Some(Reply { id: cmd.id, cmd: cmd.cmd.clone(), ok: true, data: act_answer(name), err: String::new(), secs: 2.0 }),
                    None => parser.lock().ok().map(|p| p.reply(cmd.id, &cmd.cmd)),
                };
                if let Some(r) = reply {
                    let _ = tx2.send(Event::Msg(i, Msg::Reply(r)));
                }
            }
        });
    }
    let mut r = Rng(0x5eed ^ i as u64);
    let mut cpu_time = [0.0f64; 4];
    let mut net = (100_000_000u64, 40_000_000u64);
    let mut cpu_total = (1_000_000u64, 900_000u64);
    let mut sshd_lines = 0;
    let mut tick: u64 = 0;
    loop {
        let busy = 0.03 + r.next() * 0.1;
        cpu_total.0 += 800;
        cpu_total.1 += (800.0 * (1.0 - busy)) as u64;
        net.0 += (r.next() * 400_000.0) as u64;
        net.1 += (r.next() * 60_000.0) as u64;
        let fast = format!(
            "@@uptime\n{} 0\n@@loadavg\n0.42 0.51 0.58 1/4600 1\n@@stat\ncpu {} 0 0 {} 0 0 0 0\n@@meminfo\nMemTotal: 5690000 kB\nMemAvailable: 1250000 kB\nSwapTotal: 3980000 kB\nSwapFree: 3120000 kB\n@@diskstats\n@@netdev\nInter-|\n face |\n wlan0: {} 0 0 0 0 0 0 0 {} 0 0 0 0 0 0 0\n@@thermal\n/sys/class/thermal/thermal_zone1/type:cpu-0-0-usr\n/sys/class/thermal/thermal_zone1/temp:{}\n@@power\n/sys/class/power_supply/battery/type:Battery\n/sys/class/power_supply/battery/capacity:74\n/sys/class/power_supply/battery/status:Discharging\n",
            18000 + tick,
            cpu_total.0 - cpu_total.1,
            cpu_total.1,
            net.0,
            net.1,
            36000 + (r.next() * 4000.0) as u64,
        );
        if let Ok(mut p) = parser.lock() {
            for m in p.feed("fast", &fast) {
                send(m);
            }
        }
        if tick % 3 == 0 {
            for (k, add) in [0.3, 0.05, 0.02, 0.01].iter().enumerate() {
                cpu_time[k] += add * 3.0 * (0.5 + r.next());
            }
            let clock = |s: f64| format!("{}:{:05.2}", (s / 60.0) as u64, s % 60.0);
            let mut slow = format!(
                "@@ps\n  PID  PPID   UID    RSS     TIME+     ELAPSED NAME\n 1667  1000  1000 600000 {} 05:01:00 system_server\n 1080   900     0   3000 0:00.20 04:30:00 sh\n 1087  1080     0  40000 {} 04:30:00 tailscaled\n 3330   900     0   2000 0:00.10 04:10:30 sh\n 3333  3330     0  14688 {} 04:10:29 mpd\n 7000  1000 10170 300000 {} 01:00:00 org.mozilla.fennec_fdroid\n 7100  1000 10201 120000 0:12.00 03:00:00 org.thoughtcrime.securesms\n 7200  1000 10355  30000 0:02.00 02:00:00 com.termux\n 3946  3944 10355   3000 0:00.10 10:00 sshd-session: casey@notty\n 8024     1  2000   9000 0:01.00 05:01:00 /apex/com.android.adbd/bin/adbd\n 21818    1     0   5000 0:00.30 05:00:00 sshd\n 21810    1     0   1000 0:00.01 05:00:00 sh\n 4694  4684     0   2000 0:00.40 04:00:00 tun2socks\n 4684     1     0   1000 0:00.01 04:00:00 sh\n\
@@args\n  PID ARGS\n 1080 sh /data/adb/nixup/units/tailscaled/supervisor.sh\n 1087 tailscaled --tun=userspace-networking --statedir=/var/lib/tailscale\n 3330 sh /data/adb/nixup/units/mpd/supervisor.sh\n 3333 mpd --no-daemon /var/lib/mpd/mpd.conf\n 8024 adbd --root_seclabel=u:r:su:s0\n 4694 tun2socks -device tun://tailnet0 -proxy socks5://127.0.0.1:1055\n\
@@ss-listen\ntcp LISTEN 0 128 127.0.0.1:2422 0.0.0.0:* users:((\"sshd\",pid=21818,fd=6)) ino:1\ntcp LISTEN 0 4 *:5555 *:* users:((\"adbd\",pid=8024,fd=15)) uid:2000 ino:2\ntcp LISTEN 0 5 0.0.0.0:6600 0.0.0.0:* users:((\"mpd\",pid=3333,fd=9)) uid:10355 ino:3\ntcp LISTEN 0 50 *:1716 *:* users:((\"com.zorinos.zor\",pid=5571,fd=80)) uid:10399 ino:4\n\
@@ss-est\n0 0 10.20.0.5:40000 142.250.184.142:443 users:((\"fennec_fdroid\",pid=7000,fd=9)) uid:10170 ino:5\n\t bytes_acked:{} bytes_received:{}\n0 0 127.0.0.1:2422 127.0.0.1:48828 users:((\"sshd-session\",pid=3946,fd=7)) ino:6\n\t bytes_acked:100 bytes_received:200\n\
@@units\n/data/adb/nixup/units/sshd/spec.json:\"type\":\"simple\"\n/data/adb/nixup/units/sshd/spec.json:\"wanted\":true\n/data/adb/nixup/units/sshd/spec.json:\"description\":\"SSH daemon\"\n/data/adb/nixup/units/sshd/main.pid:21818\n/data/adb/nixup/units/sshd/main.pid|1793600000\n/data/adb/nixup/units/sshd/supervisor.pid:21810\n/data/adb/nixup/units/tailscaled/spec.json:\"type\":\"simple\"\n/data/adb/nixup/units/tailscaled/spec.json:\"wanted\":true\n/data/adb/nixup/units/tailscaled/spec.json:\"description\":\"Tailscale\"\n/data/adb/nixup/units/tailscaled/main.pid:1087\n/data/adb/nixup/units/tailscaled/main.pid|1793601000\n/data/adb/nixup/units/tailscaled/supervisor.pid:1080\n\
/data/adb/nixup/units/tailscaled-up/spec.json:\"type\":\"oneshot\"\n/data/adb/nixup/units/tailscaled-up/spec.json:\"wanted\":true\n/data/adb/nixup/units/tailscaled-up/spec.json:\"description\":\"Logs in\"\n/data/adb/nixup/units/tailscaled-up/status:ok\n/data/adb/nixup/units/tailnet-routes/spec.json:\"type\":\"simple\"\n/data/adb/nixup/units/tailnet-routes/spec.json:\"wanted\":true\n/data/adb/nixup/units/tailnet-routes/spec.json:\"description\":\"tailnet routes\"\n/data/adb/nixup/units/tailnet-routes/main.pid:4694\n/data/adb/nixup/units/tailnet-routes/main.pid|1793620000\n/data/adb/nixup/units/tailnet-routes/supervisor.pid:4684\n\
/data/adb/nixup/units/mpd/spec.json:\"type\":\"simple\"\n/data/adb/nixup/units/mpd/spec.json:\"wanted\":true\n/data/adb/nixup/units/mpd/spec.json:\"description\":\"Music Player Daemon\"\n/data/adb/nixup/units/mpd/main.pid:3333\n/data/adb/nixup/units/mpd/main.pid|1793605000\n/data/adb/nixup/units/mpd/supervisor.pid:3330\n\
@@disks\n/data|f2fs|4096|27479011|16303971\n/mnt/media_rw/ABCD-1234|exfat|131072|1955759|124575\n\
@@downloads\n{}|307618|regular file|/data/media/0/Download/File.pdf\n{}|148799488|regular file|/data/media/0/Download/dejavu-3.1.1-debug-arm64-v8a.apk\n{}|5120000|regular file|/mnt/media_rw/ABCD-1234/Download/book.epub\n\
@@neigh\n10.20.0.1 dev wlan0 lladdr 02:11:32:aa:bb:cc REACHABLE\n10.20.0.37 dev wlan0 lladdr 9e:21:55:01:02:03 STALE\n@@route\ndefault via 10.20.0.1 dev wlan0 table wlan0 proto static\n\
@@networks\nActive default network: 103\n  NetworkAgentInfo{{network{{103}}  ni{{WIFI CONNECTED extra: }}  lp{{{{InterfaceName: wlan0 DnsAddresses: [ /10.20.0.1 ] }}}}}}\n",
                clock(60.0 + cpu_time[0]),
                clock(30.0 + cpu_time[1]),
                clock(6.0 + cpu_time[2]),
                clock(20.0 + cpu_time[3]),
                1000 + tick * 3000,
                5000 + tick * 90_000,
                now() as i64 - 7200,
                now() as i64 - 30_000,
                now() as i64 - 90_000,
            );
            if tick % 30 == 0 {
                slow.push_str("@@folders\n#/data/media/0\nAlarms\nAndroid\nDCIM\nDocuments\nDownload\nMovies\nMusic\nNixup\nPictures\nRecordings\n#/mnt/media_rw/ABCD-1234\nAndroid\nBackup\nDocuments\nDownload\nGames\nMusic\nPictures\nPrograms\nVideo\n");
            }
            if tick == 0 {
                let t = chrono::Local::now() - chrono::Duration::minutes(40);
                slow.push_str(&format!("@@log apply 1\n{} [ssh] Generation 68\n@@log sshd 1\nAccepted publickey for casey from 127.0.0.1 port 45838 ssh2\n@@log magisk 1\n{}.123  1234  1240 W : su: request rejected (10362)\n", t.format("%Y-%m-%d %H:%M:%S"), t.format("%m-%d %H:%M:%S")));
            } else if r.next() < 0.15 {
                sshd_lines += 1;
                slow.push_str(&format!("@@log sshd 0\nAccepted publickey for casey from 127.0.0.1 port {} ssh2\n", 40000 + sshd_lines));
            }
            if tick % 6 == 0 {
                let peers: Vec<Value> = fleet.devices.iter().enumerate().filter(|(_, d)| d.name != dev.name).map(|(k, d)| json!({
                    "HostName": d.name, "TailscaleIPs": [d.ip], "Online": true, "Active": k == 0, "RxBytes": tick * 20_000, "TxBytes": tick * 4_000,
                    "CurAddr": demo_path(i, k).strip_prefix("direct ").unwrap_or(""), "Relay": "fra"
                })).collect();
                let ts = json!({ "BackendState": "Running", "Self": { "TailscaleIPs": [dev.ip] }, "Peer": peers.into_iter().enumerate().map(|(k, p)| (format!("k{k}"), p)).collect::<serde_json::Map<String, Value>>() });
                slow.push_str(&format!("@@tailscale\n{}\n", ts));
            }
            if let Ok(mut p) = parser.lock() {
                for m in p.feed("slow", &slow) {
                    send(m);
                }
            }
        }
        tick += 1;
        std::thread::sleep(Duration::from_secs(2));
    }
}
