// sys — the machine itself: CPU, memory, disks, disk and network traffic,
// temperature and battery, from /proc and /sys. Rates are worked out here,
// between two samples, so every screen gets the same numbers.

use std::collections::HashMap;
use std::ffi::CString;
use std::path::PathBuf;
use std::time::Instant;

use crate::proto::{Battery, Disk, DiskIo, Iface, Sys};

/// The /proc files a sample is made of, as text: read here by the NixOS
/// agent, or sent by a phone's (android.rs), so both are parsed the same.
#[derive(Default)]
pub struct SysTexts {
    pub uptime: String,
    pub loadavg: String,
    pub stat: String,
    pub meminfo: String,
    pub diskstats: String,
    pub netdev: String,
}

pub struct SysCollector {
    prev_cpu: Vec<(u64, u64)>,
    prev_net: HashMap<String, (u64, u64)>,
    prev_io: HashMap<String, (u64, u64, u64)>,
    prev_t: Option<Instant>,
    temps: Option<Sensors>,
}

fn read(p: &str) -> String {
    std::fs::read_to_string(p).unwrap_or_default()
}

impl SysCollector {
    pub fn new() -> Self {
        SysCollector { prev_cpu: Vec::new(), prev_net: HashMap::new(), prev_io: HashMap::new(), prev_t: None, temps: None }
    }

    pub fn sample(&mut self) -> Sys {
        let texts = SysTexts {
            uptime: read("/proc/uptime"),
            loadavg: read("/proc/loadavg"),
            stat: read("/proc/stat"),
            meminfo: read("/proc/meminfo"),
            diskstats: read("/proc/diskstats"),
            netdev: read("/proc/net/dev"),
        };
        let mut s = self.parse(&texts);
        self.temps.get_or_insert_with(Sensors::discover).sample(&mut s);
        s.battery = battery();
        let addrs = crate::util::if_addrs();
        for n in s.nets.iter_mut() {
            n.addrs = addrs.iter().filter(|(card, _)| card == &n.name).map(|(_, a)| a.clone()).collect();
        }
        // A VPN that is still connecting has no address, and carries nothing.
        s.privacy = privacy().map(|mut p| {
            if !addrs.iter().any(|(card, _)| *card == p.vpn_iface) {
                p.vpn.clear();
            }
            p
        });
        s.dns = nameservers(&read("/etc/resolv.conf"));
        // systemd-resolved answers here itself; who it asks is in its own file.
        if s.dns == ["127.0.0.53"] {
            let asked = nameservers(&read("/run/systemd/resolve/resolv.conf"));
            s.dns = if asked.is_empty() { s.dns } else { asked };
        }
        s
    }

    /// A sample from the files' text. Rates are from the previous call.
    pub fn parse(&mut self, t: &SysTexts) -> Sys {
        let now = Instant::now();
        let dt = self.prev_t.map(|t| now.duration_since(t).as_secs_f64()).unwrap_or(0.0);
        self.prev_t = Some(now);

        let mut s = Sys { ts: crate::util::now(), ..Default::default() };

        s.uptime = t.uptime.split_whitespace().next().and_then(|v| v.parse().ok()).unwrap_or(0.0);
        let load = &t.loadavg;
        let parts: Vec<&str> = load.split_whitespace().collect();
        s.load = parts.iter().take(3).filter_map(|v| v.parse().ok()).collect();
        if let Some(total) = parts.get(3).and_then(|v| v.split('/').nth(1)).and_then(|v| v.parse().ok()) {
            s.procs = total;
        }

        // CPU: the first line is every core together, then one per core.
        let mut cur: Vec<(u64, u64)> = Vec::new();
        for line in t.stat.lines().filter(|l| l.starts_with("cpu")) {
            let f: Vec<u64> = line.split_whitespace().skip(1).filter_map(|v| v.parse().ok()).collect();
            if f.len() < 4 {
                continue;
            }
            let total: u64 = f.iter().take(8).sum();
            let idle = f[3] + f.get(4).copied().unwrap_or(0);
            cur.push((total, idle));
        }
        if cur.len() == self.prev_cpu.len() && !cur.is_empty() {
            let pct = |(t, i): (u64, u64), (pt, pi): (u64, u64)| {
                let dt = t.saturating_sub(pt) as f32;
                let di = i.saturating_sub(pi) as f32;
                if dt <= 0.0 { 0.0 } else { ((dt - di) / dt * 100.0).clamp(0.0, 100.0) }
            };
            s.cpu = Some(pct(cur[0], self.prev_cpu[0]));
            s.cores = cur.iter().zip(self.prev_cpu.iter()).skip(1).map(|(c, p)| pct(*c, *p)).collect();
        }
        s.ncpu = cur.len().saturating_sub(1) as u32;
        self.prev_cpu = cur;

        // Memory: used is what is not available, the way free(1) counts it.
        let mem = &t.meminfo;
        let kb = |key: &str| -> u64 {
            mem.lines()
                .find(|l| l.starts_with(key))
                .and_then(|l| l.split_whitespace().nth(1))
                .and_then(|v| v.parse::<u64>().ok())
                .unwrap_or(0)
                * 1024
        };
        s.mem_total = kb("MemTotal:");
        s.mem_used = s.mem_total.saturating_sub(kb("MemAvailable:"));
        s.swap_total = kb("SwapTotal:");
        s.swap_used = s.swap_total.saturating_sub(kb("SwapFree:"));

        s.io = self.disk_io(&t.diskstats, dt);
        s.nets = self.nets(&t.netdev, dt);
        s
    }

    /// Whole disks only (sda, nvme0n1, mmcblk0), never their partitions,
    /// so a busy disk is counted once.
    fn disk_io(&mut self, text: &str, dt: f64) -> Vec<DiskIo> {
        let mut out = Vec::new();
        let mut seen = HashMap::new();
        for line in text.lines() {
            let f: Vec<&str> = line.split_whitespace().collect();
            if f.len() < 14 {
                continue;
            }
            let dev = f[2];
            if !whole_disk(dev) {
                continue;
            }
            let rd: u64 = f[5].parse().unwrap_or(0);
            let wr: u64 = f[9].parse().unwrap_or(0);
            let busy: u64 = f[12].parse().unwrap_or(0);
            if let Some((prd, pwr, pbusy)) = self.prev_io.get(dev) {
                if dt > 0.0 {
                    out.push(DiskIo {
                        dev: dev.to_string(),
                        read_bps: rd.saturating_sub(*prd) as f64 * 512.0 / dt,
                        write_bps: wr.saturating_sub(*pwr) as f64 * 512.0 / dt,
                        busy: ((busy.saturating_sub(*pbusy)) as f64 / (dt * 1000.0) * 100.0).clamp(0.0, 100.0) as f32,
                    });
                }
            }
            seen.insert(dev.to_string(), (rd, wr, busy));
        }
        self.prev_io = seen;
        out
    }

    fn nets(&mut self, text: &str, dt: f64) -> Vec<Iface> {
        let mut out = Vec::new();
        let mut seen = HashMap::new();
        for line in text.lines().skip(2) {
            let Some((name, rest)) = line.split_once(':') else { continue };
            let name = name.trim();
            if name == "lo" || name.starts_with("veth") || name.starts_with("br-") {
                continue;
            }
            let f: Vec<u64> = rest.split_whitespace().filter_map(|v| v.parse().ok()).collect();
            if f.len() < 9 {
                continue;
            }
            let (rx, tx) = (f[0], f[8]);
            let (mut rx_bps, mut tx_bps) = (0.0, 0.0);
            if let Some((prx, ptx)) = self.prev_net.get(name) {
                if dt > 0.0 {
                    rx_bps = rx.saturating_sub(*prx) as f64 / dt;
                    tx_bps = tx.saturating_sub(*ptx) as f64 / dt;
                }
            }
            seen.insert(name.to_string(), (rx, tx));
            out.push(Iface { name: name.to_string(), kind: iface_kind(name).into(), rx, tx, rx_bps, tx_bps, ..Default::default() });
        }
        self.prev_net = seen;
        out
    }
}

#[derive(Default)]
pub struct Sensors {
    cpu: Vec<PathBuf>,
    gpu: Vec<PathBuf>,
    battery: Vec<PathBuf>,
}

impl Sensors {
    pub fn discover() -> Self {
        find_temps(std::path::Path::new("/sys/class"))
    }

    pub fn sample(&self, s: &mut Sys) {
        let hottest = |files: &[PathBuf], gpu: bool| {
            files.iter().filter_map(|p| {
                // Reading a sleeping discrete GPU can wake it on every poll.
                if gpu && std::fs::read_to_string(p.parent()?.join("device/power/runtime_status"))
                    .is_ok_and(|status| status.trim() == "suspended") {
                    return None;
                }
                let m = std::fs::read_to_string(p).ok()?.trim().parse::<f32>().ok()?;
                let t = if m > 1000.0 { m / 1000.0 } else { m };
                (t > 0.0 && t < 150.0).then_some(t)
            }).reduce(f32::max)
        };
        s.temp = hottest(&self.cpu, false);
        s.gpu_temp = hottest(&self.gpu, true);
        s.battery_temp = self.battery.iter()
            .filter_map(|p| battery_celsius(&std::fs::read_to_string(p).ok()?))
            .reduce(f32::max);
    }
}

/// Linux power_supply and Android dumpsys battery use tenths of a degree.
pub fn battery_celsius(value: &str) -> Option<f32> {
    let c = value.trim().parse::<f32>().ok()? / 10.0;
    (-50.0..100.0).contains(&c).then_some(c)
}

/// Tor and the VPN, from the state files their switches leave in /run/matrix
/// (matrix/system/tor, matrix/system/openvpn); None when the machine has neither.
pub fn privacy() -> Option<crate::proto::Privacy> {
    let read = |p: &str| std::fs::read_to_string(p).ok().and_then(|t| serde_json::from_str::<serde_json::Value>(&t).ok());
    let tor = read("/run/matrix/tor.json");
    let path = std::path::Path::new("/run/matrix/proton.json");
    let proton = read("/run/matrix/proton.json").filter(|v| {
        v["state"] == "on" && std::path::Path::new("/sys/class/net/wg-proton").exists()
            && path.metadata().and_then(|m| m.modified()).ok().and_then(|t| t.elapsed().ok()).is_some_and(|d| d.as_secs() <= 30)
    });
    let vpn = proton.or_else(|| read("/run/matrix/vpn.json"));
    let has = std::path::Path::new("/var/lib/matrix/tor").exists() || std::path::Path::new("/var/lib/matrix/openvpn").exists();
    if tor.is_none() && vpn.is_none() && !has {
        return None;
    }
    let f = |v: &Option<serde_json::Value>, k: &str| v.as_ref().and_then(|v| v.get(k)).and_then(|x| x.as_str()).unwrap_or("").to_string();
    Some(crate::proto::Privacy {
        tor: if tor.is_some() { "on".into() } else { String::new() },
        tor_order: f(&tor, "order"),
        vpn: f(&vpn, "name"),
        vpn_iface: f(&vpn, "interface"),
        vpn_via: f(&vpn, "via"),
    })
}

/// The servers a resolv.conf names, in its order.
fn nameservers(text: &str) -> Vec<String> {
    text.lines().filter_map(|l| l.trim().strip_prefix("nameserver")?.split_whitespace().next().map(String::from)).collect()
}

pub fn whole_disk(dev: &str) -> bool {
    let digits_tail = dev.trim_end_matches(|c: char| c.is_ascii_digit());
    if let Some(rest) = dev.strip_prefix("nvme") {
        return rest.contains('n') && !rest.contains('p');
    }
    if let Some(rest) = dev.strip_prefix("mmcblk") {
        return !rest.contains('p');
    }
    for p in ["sd", "vd", "xvd", "hd"] {
        if dev.starts_with(p) {
            return digits_tail == dev;
        }
    }
    false
}

pub fn iface_kind(name: &str) -> &'static str {
    if name.starts_with("tailscale") {
        "tailnet"
    } else if name.starts_with("wl") {
        "wifi"
    } else if name.starts_with("en") || name.starts_with("eth") {
        "ethernet"
    } else if name.starts_with("wg") || name.starts_with("tun") || name.starts_with("tap") || name.starts_with("ppp") {
        "vpn"
    } else if name.starts_with("docker") || name.starts_with("virbr") || name.starts_with("vnet") || name.starts_with("waydroid") || name.starts_with("lxc") {
        "virtual"
    } else if name.starts_with("rmnet") || name.starts_with("ccmni") || name.starts_with("wwan") {
        "mobile"
    } else {
        "other"
    }
}

fn find_temps(class: &std::path::Path) -> Sensors {
    let mut out = Sensors::default();
    const CPU: [&str; 8] = ["coretemp", "k10temp", "zenpower", "cpu_thermal", "soc_thermal", "x86_pkg_temp", "thinkpad", "acpitz"];
    if let Ok(dir) = std::fs::read_dir(class.join("hwmon")) {
        for e in dir.flatten() {
            let p = e.path();
            let name = std::fs::read_to_string(p.join("name")).unwrap_or_default();
            let target = if CPU.contains(&name.trim()) {
                &mut out.cpu
            } else if matches!(name.trim(), "amdgpu" | "radeon" | "nouveau" | "nvidia" | "i915" | "xe") {
                &mut out.gpu
            } else {
                continue;
            };
            if let Ok(files) = std::fs::read_dir(&p) {
                for f in files.flatten() {
                    let n = f.file_name().to_string_lossy().into_owned();
                    if n.starts_with("temp") && n.ends_with("_input") {
                        target.push(f.path());
                    }
                }
            }
        }
    }
    let (need_cpu, need_gpu) = (out.cpu.is_empty(), out.gpu.is_empty());
    if let Ok(dir) = std::fs::read_dir(class.join("thermal")) {
        for e in dir.flatten() {
            let p = e.path();
            let kind = std::fs::read_to_string(p.join("type")).unwrap_or_default().to_ascii_lowercase();
            if kind.contains("gpu") {
                if need_gpu {
                    out.gpu.push(p.join("temp"));
                }
            } else if need_cpu && ["cpu", "x86_pkg", "soc", "tsens"].iter().any(|ty| kind.contains(ty)) {
                out.cpu.push(p.join("temp"));
            }
        }
    }
    if let Ok(dir) = std::fs::read_dir(class.join("power_supply")) {
        for e in dir.flatten() {
            let p = e.path();
            let field = |key| std::fs::read_to_string(p.join(key)).unwrap_or_default();
            if field("type").trim() == "Battery" && field("scope").trim() != "Device" && field("present").trim() != "0" {
                out.battery.push(p.join("temp"));
            }
        }
    }
    out
}

fn battery() -> Option<Battery> {
    let dir = std::fs::read_dir("/sys/class/power_supply").ok()?;
    let mut bat: Option<Battery> = None;
    let mut ac = false;
    for e in dir.flatten() {
        let p = e.path();
        let get = |f: &str| std::fs::read_to_string(p.join(f)).unwrap_or_default().trim().to_string();
        match get("type").as_str() {
            // A mouse's battery says scope=Device; only the machine's own counts.
            "Battery" if get("scope") != "Device" => {
                if let Ok(pct) = get("capacity").parse::<f32>() {
                    if bat.is_none() {
                        bat = Some(Battery { pct, status: get("status").to_lowercase(), ac: false });
                    }
                }
            }
            "Mains" | "USB" | "USB_C" | "USB_PD" if get("online") == "1" => ac = true,
            _ => {}
        }
    }
    bat.map(|mut b| {
        b.ac = ac || b.status == "charging" || b.status == "full";
        b
    })
}

/// Filesystems on real disks, one row per disk: a btrfs disk with ten
/// subvolumes mounted is still one disk. Network and FUSE mounts are left
/// out — asking an sshfs mount whose host is asleep would hang right here.
pub fn disks() -> Vec<Disk> {
    const LOCAL: [&str; 14] = [
        "ext2", "ext3", "ext4", "btrfs", "xfs", "vfat", "exfat", "ntfs", "ntfs3", "f2fs", "zfs", "fuseblk", "bcachefs", "jfs",
    ];
    let text = read("/proc/self/mounts");
    let mut by_source: HashMap<String, (String, String)> = HashMap::new();
    for line in text.lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.len() < 3 || !LOCAL.contains(&f[2]) {
            continue;
        }
        let mount = unescape(f[1]);
        if ["/nix/store", "/proc", "/sys", "/var/lib/docker", "/var/lib/containers", "/snap"]
            .iter()
            .any(|p| mount.starts_with(p))
            || (mount.starts_with("/run") && !mount.starts_with("/run/media"))
        {
            continue;
        }
        let entry = by_source.entry(f[0].to_string()).or_insert_with(|| (mount.clone(), f[2].to_string()));
        if mount.len() < entry.0.len() {
            *entry = (mount, f[2].to_string());
        }
    }
    let mut out: Vec<Disk> = by_source
        .into_values()
        .filter_map(|(mount, fs)| {
            let c = CString::new(mount.clone()).ok()?;
            let mut st: libc::statvfs = unsafe { std::mem::zeroed() };
            if unsafe { libc::statvfs(c.as_ptr(), &mut st) } != 0 {
                return None;
            }
            let frsize = st.f_frsize as u64;
            let total = st.f_blocks as u64 * frsize;
            let free = st.f_bfree as u64 * frsize;
            (total > 0).then(|| Disk { mount, fs, total, used: total.saturating_sub(free) })
        })
        .collect();
    out.sort_by(|a, b| a.mount.cmp(&b.mount));
    out
}

/// /proc/mounts writes a space as \040.
fn unescape(s: &str) -> String {
    let b = s.as_bytes();
    let mut out: Vec<u8> = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'\\' && i + 3 < b.len() {
            if let Some(v) = std::str::from_utf8(&b[i + 1..i + 4]).ok().and_then(|o| u8::from_str_radix(o, 8).ok()) {
                out.push(v);
                i += 4;
                continue;
            }
        }
        out.push(b[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn temperatures_follow_available_sensors() {
        use std::fs;
        let root = std::env::temp_dir().join(format!("matrix-temperatures-{}-{}", std::process::id(), crate::util::now()));
        fs::create_dir(&root).unwrap();
        let write = |file: &str, data: &str| {
            let p = root.join(file);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(p, data).unwrap();
        };
        write("thermal/zone1/type", "gpu-tsens");
        write("thermal/zone1/temp", "56000");
        let mut s = Sys::default();
        find_temps(&root).sample(&mut s);
        assert_eq!((s.temp, s.gpu_temp), (None, Some(56.0)));
        write("hwmon/a/name", "coretemp\n");
        write("hwmon/a/temp1_input", "53250");
        write("hwmon/a/temp2_input", "67500");
        write("hwmon/a/temp3_input", "255000");
        write("hwmon/b/name", "amdgpu");
        write("hwmon/b/temp1_input", "71000");
        write("power_supply/BAT0/type", "Battery");
        write("power_supply/BAT0/temp", "312");
        write("power_supply/mouse/type", "Battery");
        write("power_supply/mouse/scope", "Device");
        write("power_supply/mouse/temp", "888");
        let sensors = find_temps(&root);
        sensors.sample(&mut s);
        assert_eq!((s.temp, s.gpu_temp, s.battery_temp), (Some(67.5), Some(71.0), Some(31.2)));
        write("hwmon/b/device/power/runtime_status", "suspended");
        write("power_supply/BAT0/temp", "unavailable");
        sensors.sample(&mut s);
        assert_eq!((s.gpu_temp, s.battery_temp), (None, None));
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn only_whole_disks_count() {
        for d in ["sda", "nvme0n1", "mmcblk0", "vdb"] {
            assert!(whole_disk(d), "{d}");
        }
        for d in ["sda1", "nvme0n1p2", "mmcblk0p1", "loop0", "dm-0", "zram0"] {
            assert!(!whole_disk(d), "{d}");
        }
    }

    #[test]
    fn interfaces_are_named_for_what_they_are() {
        assert_eq!(iface_kind("wlp0s20f3"), "wifi");
        assert_eq!(iface_kind("tailscale0"), "tailnet");
        assert_eq!(iface_kind("tunvpn0"), "vpn");
        assert_eq!(iface_kind("rmnet_data2"), "mobile");
        assert_eq!(iface_kind("enp3s0"), "ethernet");
        assert_eq!(iface_kind("docker0"), "virtual");
    }

    #[test]
    fn dns_servers_come_from_resolv_conf() {
        let text = "# Generated by resolvconf\nsearch example.ts.net\noptions edns0\nnameserver 100.100.100.100\nnameserver\t192.168.1.1 # the router\n";
        assert_eq!(nameservers(text), ["100.100.100.100", "192.168.1.1"]);
        assert!(nameservers("").is_empty());
    }

    #[test]
    fn mount_points_with_spaces_are_unescaped() {
        assert_eq!(unescape("/run/media/sam/My\\040Disk"), "/run/media/sam/My Disk");
    }
}
