// procs — every process, from /proc: the busiest ones, and the "jobs":
// processes that are doing something a person would call an activity —
// a copy, a backup, a build, a download — whether they were started
// through fct, a matrix unit, or by hand. While the screen shows this
// machine's processes it gets all of them, each with the service it runs
// under (its systemd unit, from its cgroup), to sort and search.

use std::collections::HashMap;
use std::os::unix::fs::MetadataExt;
use std::time::Instant;

use crate::proto::{Job, Proc, Procs};

pub struct ProcCollector {
    prev: HashMap<u32, u64>,
    prev_t: Option<Instant>,
    users: HashMap<u32, String>,
    clk: f64,
    page: u64,
    me: u32,
    /// How many samples in a row a process has been busy; one spike is not
    /// a job.
    busy: HashMap<u32, u32>,
}

/// uid -> user name, from /etc/passwd.
pub fn passwd() -> HashMap<u32, String> {
    let mut m = HashMap::new();
    for line in std::fs::read_to_string("/etc/passwd").unwrap_or_default().lines() {
        let f: Vec<&str> = line.split(':').collect();
        if f.len() > 2 {
            if let Ok(uid) = f[2].parse() {
                m.insert(uid, f[0].to_string());
            }
        }
    }
    m
}

/// NixOS wraps programs as `.name-wrapped`, and the kernel keeps 15
/// characters of that: `.zen-beta-wrapp` is zen-beta.
pub fn clean_name(comm: &str) -> String {
    if let Some(s) = comm.strip_prefix('.') {
        for suf in ["-wrapped", "-wrappe", "-wrapp", "-wrap", "-wra", "-wr"] {
            if let Some(n) = s.strip_suffix(suf) {
                return n.to_string();
            }
        }
        return s.to_string();
    }
    comm.to_string()
}

fn cmdline(pid: u32) -> Vec<String> {
    std::fs::read(format!("/proc/{pid}/cmdline"))
        .map(|b| {
            b.split(|c| *c == 0)
                .filter(|s| !s.is_empty())
                .map(|s| String::from_utf8_lossy(s).into_owned())
                .collect()
        })
        .unwrap_or_default()
}

struct Raw {
    pid: u32,
    ppid: u32,
    name: String,
    uid: u32,
    ticks: u64,
    start: u64,
    rss: u64,
}

impl ProcCollector {
    pub fn new() -> Self {
        let clk = unsafe { libc::sysconf(libc::_SC_CLK_TCK) } as f64;
        let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) } as u64;
        ProcCollector {
            prev: HashMap::new(),
            prev_t: None,
            users: passwd(),
            clk: if clk > 0.0 { clk } else { 100.0 },
            page: if page > 0 { page } else { 4096 },
            me: std::process::id(),
            busy: HashMap::new(),
        }
    }

    fn user(&self, uid: u32) -> String {
        self.users.get(&uid).cloned().unwrap_or_else(|| uid.to_string())
    }

    /// A sample; with `all`, every process too (busiest first).
    pub fn sample(&mut self, uptime: f64, all: bool) -> Procs {
        let now = Instant::now();
        let dt = self.prev_t.map(|t| now.duration_since(t).as_secs_f64()).unwrap_or(0.0);
        self.prev_t = Some(now);

        let mut raws: Vec<Raw> = Vec::new();
        if let Ok(dir) = std::fs::read_dir("/proc") {
            for e in dir.flatten() {
                let Some(pid) = e.file_name().to_str().and_then(|s| s.parse::<u32>().ok()) else { continue };
                let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) else { continue };
                let (Some(open), Some(close)) = (stat.find('('), stat.rfind(')')) else { continue };
                let name = stat[open + 1..close].to_string();
                let f: Vec<&str> = stat[close + 1..].split_whitespace().collect();
                if f.len() < 22 {
                    continue;
                }
                let ppid: u32 = f[1].parse().unwrap_or(0);
                // Kernel threads: no program, nothing a person started.
                if ppid == 2 || pid == 2 {
                    continue;
                }
                let ticks = f[11].parse::<u64>().unwrap_or(0) + f[12].parse::<u64>().unwrap_or(0);
                let uid = e.metadata().map(|m| m.uid()).unwrap_or(0);
                raws.push(Raw {
                    pid,
                    ppid,
                    name,
                    uid,
                    ticks,
                    start: f[19].parse().unwrap_or(0),
                    rss: f[21].parse::<u64>().unwrap_or(0) * self.page,
                });
            }
        }

        let mut cpu: HashMap<u32, f32> = HashMap::new();
        let mut next = HashMap::new();
        for r in &raws {
            if let Some(p) = self.prev.get(&r.pid) {
                if dt > 0.0 {
                    cpu.insert(r.pid, (r.ticks.saturating_sub(*p) as f64 / self.clk / dt * 100.0) as f32);
                }
            }
            next.insert(r.pid, r.ticks);
        }
        self.prev = next;

        let age = |r: &Raw| (uptime - r.start as f64 / self.clk).max(0.0);
        let mine = |r: &Raw| r.pid == self.me || r.ppid == self.me;

        // The busiest dozen.
        let mut order: Vec<&Raw> = raws.iter().filter(|r| !mine(r)).collect();
        order.sort_by(|a, b| {
            let (ca, cb) = (cpu.get(&a.pid).copied().unwrap_or(0.0), cpu.get(&b.pid).copied().unwrap_or(0.0));
            cb.partial_cmp(&ca).unwrap_or(std::cmp::Ordering::Equal).then(b.rss.cmp(&a.rss))
        });
        let proc_of = |r: &Raw| Proc {
            pid: r.pid,
            user: self.user(r.uid),
            name: clean_name(&r.name),
            cmd: crate::util::trunc(&short_cmd(&cmdline(r.pid)), 160),
            cpu: cpu.get(&r.pid).copied().unwrap_or(0.0),
            rss: r.rss,
            age: age(r),
            unit: unit_of(r.pid),
        };
        let top: Vec<Proc> = order.iter().take(14).map(|r| proc_of(r)).collect();
        let every: Vec<Proc> = if all { order.iter().map(|r| proc_of(r)).collect() } else { Vec::new() };

        // Jobs.
        let mut busy_next = HashMap::new();
        let mut jobs: Vec<Job> = Vec::new();
        let mut nix_builders = (0u32, 0f32, f64::MAX);
        for r in &raws {
            if mine(r) {
                continue;
            }
            let c = cpu.get(&r.pid).copied().unwrap_or(0.0);
            let user = self.user(r.uid);
            let a = age(r);
            if user.starts_with("nixbld") {
                nix_builders.0 += 1;
                nix_builders.1 += c;
                nix_builders.2 = nix_builders.2.min(a);
                continue;
            }
            let name = clean_name(&r.name);
            let streak = if c > 60.0 { self.busy.get(&r.pid).copied().unwrap_or(0) + 1 } else { 0 };
            if streak > 0 {
                busy_next.insert(r.pid, streak);
            }
            let pid = r.pid;
            if let Some((kind, label, cmd)) = classify(&name, &|| cmdline(pid), a, c, streak) {
                jobs.push(Job { pid: r.pid, kind: kind.into(), label, cmd, user, cpu: c, age: a });
            }
        }
        self.busy = busy_next;
        if nix_builders.0 > 0 {
            jobs.push(Job {
                pid: 0,
                kind: "build".into(),
                label: format!("nix is building ({} processes)", nix_builders.0),
                cmd: String::new(),
                user: "nixbld".into(),
                cpu: nix_builders.1,
                age: if nix_builders.2 == f64::MAX { 0.0 } else { nix_builders.2 },
            });
        }
        // rsync and borg run as several processes with one command line:
        // one job each.
        let mut seen = std::collections::HashSet::new();
        jobs.retain(|j| seen.insert((j.kind.clone(), j.label.clone())));
        jobs.sort_by(|a, b| b.cpu.partial_cmp(&a.cpu).unwrap_or(std::cmp::Ordering::Equal));
        jobs.truncate(24);

        Procs { top, jobs, all: every }
    }
}

/// The service a process runs under, from its cgroup: "syncthing",
/// "sync docs", "session 3", "qutebrowser". Empty for the kernel's own.
fn unit_of(pid: u32) -> String {
    let text = std::fs::read_to_string(format!("/proc/{pid}/cgroup")).unwrap_or_default();
    // cgroup v2 is "0::/path"; v1 has a line per controller, systemd's
    // "name=systemd" one names the unit.
    let path = text
        .lines()
        .find_map(|l| l.strip_prefix("0::"))
        .or_else(|| text.lines().find(|l| l.contains(":name=systemd:")).and_then(|l| l.splitn(3, ':').nth(2)))
        .unwrap_or("");
    unit_label(path)
}

/// A cgroup path as a service a person knows.
pub fn unit_label(cgroup: &str) -> String {
    let parts: Vec<&str> = cgroup.split('/').filter(|s| !s.is_empty()).collect();
    let Some(last) = parts.iter().rev().find(|p| p.ends_with(".service") || p.ends_with(".scope")).copied() else {
        return String::new();
    };
    if last == "init.scope" {
        return if parts.iter().any(|p| p.starts_with("user@")) { "user manager".into() } else { "systemd".into() };
    }
    if let Some(n) = last.strip_prefix("session-").and_then(|s| s.strip_suffix(".scope")) {
        return format!("session {n}");
    }
    let mut n = last.trim_end_matches(".service").trim_end_matches(".scope").to_string();
    if let Some(app) = n.strip_prefix("app-") {
        // app-org.qutebrowser.qutebrowser@ab12.service, app-Hyprland-kitty-4242.scope:
        // the app, without the instance it was started as.
        let mut a = app.split('@').next().unwrap_or(app).to_string();
        if let Some((head, tail)) = a.rsplit_once('-') {
            if !tail.is_empty() && tail.chars().all(|c| c.is_ascii_hexdigit()) {
                a = head.to_string();
            }
        }
        if a.contains('.') {
            a = a.rsplit('.').next().unwrap_or(&a).to_string();
        }
        return a;
    }
    if let Some((head, _)) = n.split_once('@') {
        if head == "user" {
            return "user manager".into();
        }
        n = head.to_string();
    }
    crate::state::unit_words(&n)
}

/// The program and its first arguments, without store paths.
fn short_cmd(argv: &[String]) -> String {
    let mut parts: Vec<String> = Vec::new();
    for (i, a) in argv.iter().enumerate() {
        let a = if i == 0 || a.starts_with("/nix/store/") { crate::util::base(a).to_string() } else { a.clone() };
        parts.push(clean_name(&a));
        if parts.join(" ").len() > 200 {
            break;
        }
    }
    // A script passed inline (jq '…', bash -c '…') brings its newlines.
    let joined = parts.join(" ");
    let flat: String = joined.split_whitespace().collect::<Vec<_>>().join(" ");
    crate::util::trunc(&flat, 200)
}

/// Non-option arguments, which for rsync, scp and friends are the places.
fn places(argv: &[String]) -> Vec<String> {
    argv.iter().skip(1).filter(|a| !a.starts_with('-') && !a.is_empty()).cloned().collect()
}

fn from_to(argv: &[String]) -> String {
    let p = places(argv);
    match p.len() {
        0 => String::new(),
        1 => crate::util::tilde(&p[0]),
        n => format!("{} → {}", crate::util::tilde(&p[n - 2]), crate::util::tilde(&p[n - 1])),
    }
}

fn has_any(argv: &[String], words: &[&str]) -> Option<String> {
    argv.iter().skip(1).find(|a| words.contains(&a.as_str())).cloned()
}

/// What a process is doing, if it is a job: (kind, label, command). `args`
/// gives its command line when a rule needs it (read from /proc here, or
/// taken from a phone's process list).
pub fn classify(name: &str, args: &dyn Fn() -> Vec<String>, age: f64, cpu: f32, streak: u32) -> Option<(&'static str, String, String)> {
    let job = |kind: &'static str, label: String, argv: &[String]| Some((kind, label, short_cmd(argv)));
    match name {
        "rsync" => {
            let a = args();
            // rsync's remote half runs as `rsync --server …`: the other
            // machine is copying with this one, and says so on its own screen.
            if a.iter().any(|x| x == "--server") {
                return job("sync", "rsync: another machine is copying with this one".into(), &a);
            }
            job("sync", format!("rsync {}", from_to(&a)), &a)
        }
        "borg" | "borgmatic" => {
            let a = args();
            if a.iter().any(|x| x == "serve") {
                return job("backup", "borg serve (a backup over ssh)".into(), &a);
            }
            let sub = places(&a).first().cloned().unwrap_or_default();
            let repo = places(&a).get(1).cloned().unwrap_or_default();
            job("backup", format!("borg {sub} {}", crate::util::tilde(&repo)).trim().to_string(), &a)
        }
        "scp" | "sftp" | "rclone" | "pv" => {
            let a = args();
            // A mounted cloud drive or a served folder runs for days: it is
            // not something happening, it is how things are.
            if has_any(&a, &["mount", "serve", "nfsmount", "rcd"]).is_some() {
                return None;
            }
            job("copy", format!("{name} {}", from_to(&a)), &a)
        }
        "cp" | "mv" | "dd" | "install" if age > 2.0 => {
            let a = args();
            job("copy", format!("{name} {}", from_to(&a)), &a)
        }
        "nixos-rebuild" | "nixos-rebuild-ng" => {
            let a = args();
            let what = has_any(&a, &["switch", "boot", "test", "build", "dry-activate", "dry-build"]).unwrap_or_default();
            job("build", format!("nixos-rebuild {what}").trim().to_string(), &a)
        }
        "nix" | "nix-build" | "nix-store" | "nix-env" | "nix-collect-garbage" | "nix-shell" => {
            let a = args();
            let sub = has_any(&a, &["build", "copy", "develop", "shell", "run", "profile", "flake", "store", "eval", "--realise", "--gc"]);
            if name == "nix" && sub.is_none() {
                return None;
            }
            let label = match sub.as_deref() {
                Some("--gc") => "nix collects garbage".to_string(),
                Some(s) => format!("{name} {s}"),
                None if name == "nix-collect-garbage" => "nix collects garbage".into(),
                None => name.to_string(),
            };
            job("build", label, &a)
        }
        "cargo" | "make" | "ninja" | "meson" | "cmake" | "gradle" | "flutter" | "mach" | "zig" | "go" => {
            let a = args();
            if name == "go" && has_any(&a, &["build", "test", "install", "run"]).is_none() {
                return None;
            }
            let sub = places(&a).first().cloned().unwrap_or_default();
            job("build", format!("{name} {sub}").trim().to_string(), &a)
        }
        "java" => {
            let a = args();
            let joined = a.join(" ");
            if joined.contains("GradleDaemon") || joined.contains("GradleWrapperMain") || joined.contains("gradle-launcher") {
                return job("build", "gradle".into(), &a);
            }
            None
        }
        "npm" | "pnpm" | "yarn" | "bun" => {
            let a = args();
            let sub = has_any(&a, &["install", "i", "ci", "build", "run", "add", "update"])?;
            job("build", format!("{name} {sub}"), &a)
        }
        "git" => {
            let a = args();
            let sub = has_any(&a, &["clone", "fetch", "pull", "push", "gc", "repack", "lfs"])?;
            let place = places(&a).last().cloned().unwrap_or_default();
            job("git", format!("git {sub} {}", crate::util::tilde(&place)).trim().to_string(), &a)
        }
        "ffmpeg" | "HandBrakeCLI" => {
            let a = args();
            let out = places(&a).last().map(|p| crate::util::base(p).to_string()).unwrap_or_default();
            job("media", format!("{name} → {out}"), &a)
        }
        "yt-dlp" | "aria2c" | "deemix" | "spotdl" | "gallery-dl" => {
            let a = args();
            let what = places(&a).last().cloned().unwrap_or_default();
            job("download", format!("{name} {}", crate::util::trunc(&what, 60)), &a)
        }
        "wget" | "curl" if age > 3.0 => {
            let a = args();
            let what = places(&a).iter().find(|p| p.contains("://")).cloned().unwrap_or_default();
            job("download", format!("{name} {}", crate::util::trunc(&what, 60)), &a)
        }
        "tar" | "zstd" | "xz" | "gzip" | "pigz" | "bzip2" | "7z" | "7za" | "unzip" | "zip" | "squashfs" | "mksquashfs" if age > 2.0 => {
            let a = args();
            let what = places(&a).last().map(|p| crate::util::base(p).to_string()).unwrap_or_default();
            job("archive", format!("{name} {what}").trim().to_string(), &a)
        }
        "adb" => {
            let a = args();
            let sub = has_any(&a, &["push", "pull", "install", "install-multiple", "sync", "backup", "restore", "sideload"])?;
            job("phone", format!("adb {sub} {}", from_to(&a)).trim().to_string(), &a)
        }
        "docker" | "podman" => {
            let a = args();
            let sub = has_any(&a, &["pull", "push", "build", "compose", "load", "save"])?;
            let what = places(&a).last().cloned().unwrap_or_default();
            job("docker", format!("{name} {sub} {what}").trim().to_string(), &a)
        }
        "clamscan" | "clamdscan" | "freshclam" => {
            let a = args();
            job("scan", name.to_string(), &a)
        }
        "syncthing" if cpu > 15.0 => {
            let a = args();
            job("sync", "syncthing is working".into(), &a)
        }
        _ if streak >= 2 => {
            let a = args();
            job("busy", format!("{name} is using {:.0}% CPU", cpu), &a)
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wrapped_names_are_cleaned() {
        assert_eq!(clean_name(".zen-beta-wrapp"), "zen-beta");
        assert_eq!(clean_name(".kdeconnectd-wr"), "kdeconnectd");
        assert_eq!(clean_name("rsync"), "rsync");
    }

    #[test]
    fn cgroups_read_as_services() {
        assert_eq!(unit_label("/system.slice/syncthing.service"), "syncthing");
        assert_eq!(unit_label("/user.slice/user-1000.slice/user@1000.service/app.slice/app-org.qutebrowser.qutebrowser@6ae4b0.service"), "qutebrowser");
        assert_eq!(unit_label("/user.slice/user-1000.slice/user@1000.service/app.slice/app-Hyprland-kitty-4242.scope"), "Hyprland-kitty");
        assert_eq!(unit_label("/user.slice/user-1000.slice/session-3.scope"), "session 3");
        assert_eq!(unit_label("/user.slice/user-1000.slice/user@1000.service/init.scope"), "user manager");
        assert_eq!(unit_label("/user.slice/user-1000.slice/user@1000.service/app.slice/matrix-sync-backup-manager-sync-docs.service"), "sync docs");
        assert_eq!(unit_label("/"), "");
    }

    #[test]
    fn copies_show_where_from_and_where_to() {
        let a: Vec<String> = ["rsync", "-a", "--delete", "casey@100.64.0.13:/storage/x", "/home/sam/Downloads"].iter().map(|s| s.to_string()).collect();
        assert_eq!(from_to(&a), "casey@100.64.0.13:/storage/x → ~/Downloads");
    }
}
