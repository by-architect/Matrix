// fct — what the picker does to files, told to fct (the file change tracker,
// matrix/home/fct). fct logs every cp, mv and rm, typed or run
// by a program; the picker copies and moves with its own code, so it writes
// the same records itself:
//   1. One record when a copy, move or delete starts and one when it ends
//      (a rename: one), into the journal under fct's tag and into fct's
//      history file, with the fields `fct log` and the bar read.
//   2. While a copy or move runs, the live file fct's wrappers keep in
//      $XDG_RUNTIME_DIR/matrix/fct, which `fct status` and the bar show.
// A path on another machine is written as that machine has it
// ("mjolnir:/home/riley/Music", "logos:/storage/emulated/0/DCIM"), so a
// copy from the phone to here reads as one. Nothing is written when fct is
// not imported (the config has no `fct`).

use std::io::Write;
use std::os::unix::net::UnixDatagram;
use std::path::{Path, PathBuf};
use std::time::Instant;

use serde::Serialize;

use crate::config::Config;
use crate::machines::{self, Machine};
use crate::util::file_name;

/// Where fct's records go, from the config.
#[derive(Clone, Debug)]
pub struct Fct {
    /// The journal's tag (matrix-fct); empty: the history file only.
    tag: String,
    log_path: Option<PathBuf>,
    host: String,
}

/// One record: the fields fct's wrappers write (log_output in
/// printer-helper-lib.nix).
#[derive(Clone, Debug, Default)]
pub struct Record {
    /// cp, mv or rm: what a shell would have run.
    pub command: String,
    /// started, success, warn or fail.
    pub status: String,
    pub name: String,
    pub source: String,
    pub target: String,
    /// Files done, and their size in bytes.
    pub total: Option<u64>,
    pub bytes: Option<u64>,
    pub log: String,
}

/// The history file's line: every key always there, null when empty, in
/// log_record_json's order.
#[derive(Serialize)]
struct Line<'a> {
    host: Option<&'a str>,
    date: Option<&'a str>,
    service: Option<&'a str>,
    command: Option<&'a str>,
    status: Option<&'a str>,
    name: Option<&'a str>,
    source: Option<&'a str>,
    target: Option<&'a str>,
    total: Option<&'a str>,
    size: Option<&'a str>,
    data: Option<&'a str>,
    log: Option<&'a str>,
    epoch: Option<&'a str>,
}

fn some(s: &str) -> Option<&str> {
    if s.is_empty() { None } else { Some(s) }
}

/// Bytes as the megabytes a record carries, one decimal (log_size_mb).
pub fn size_mb(b: u64) -> String {
    format!("{}.{}", b / 1_048_576, (b % 1_048_576) * 10 / 1_048_576)
}

/// The longest `log` written: a record stays one atomic append.
const LOG_MAX: usize = 1500;

impl Fct {
    pub fn new(cfg: &Config) -> Option<Fct> {
        let f = cfg.fct.as_ref()?;
        let host = if cfg.this_machine.is_empty() {
            std::fs::read_to_string("/proc/sys/kernel/hostname").map(|s| s.trim().to_string()).unwrap_or_default()
        } else {
            cfg.this_machine.clone()
        };
        Some(Fct {
            tag: f.tag.clone(),
            log_path: (!f.log_path.is_empty()).then(|| PathBuf::from(&f.log_path)),
            host,
        })
    }

    /// Writes `r` to the journal and to the history file. Never fails: a
    /// record that cannot be written must not stop a copy.
    pub fn write(&self, r: &Record) {
        let now = chrono::Local::now();
        let date = now.to_rfc3339_opts(chrono::SecondsFormat::Secs, false);
        let epoch = now.timestamp().to_string();
        let total = r.total.map(|n| n.to_string()).unwrap_or_default();
        let size = r.bytes.map(size_mb).unwrap_or_default();
        let data = format!("via=path-picker pid={}", std::process::id());
        let log: String = if r.log.len() > LOG_MAX {
            let mut end = LOG_MAX;
            while !r.log.is_char_boundary(end) {
                end -= 1;
            }
            format!("{}…", &r.log[..end])
        } else {
            r.log.clone()
        };

        if let Some(path) = &self.log_path {
            let line = Line {
                host: some(&self.host),
                date: some(&date),
                service: Some("fct"),
                command: some(&r.command),
                status: some(&r.status),
                name: some(&r.name),
                source: some(&r.source),
                target: some(&r.target),
                total: some(&total),
                size: some(&size),
                data: some(&data),
                log: some(&log),
                epoch: some(&epoch),
            };
            if let Ok(mut text) = serde_json::to_string(&line) {
                text.push('\n');
                if let Some(dir) = path.parent() {
                    let _ = std::fs::create_dir_all(dir);
                }
                // One write with O_APPEND: lines from fct's wrappers running
                // at the same time stay whole.
                if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
                    let _ = f.write_all(text.as_bytes());
                }
            }
        }

        // The readable line, as log_output writes it.
        let mut message = String::new();
        for (label, value) in [
            ("host", self.host.as_str()),
            ("date", "just now"),
            ("service", "fct"),
            ("command", &r.command),
            ("status", &r.status),
            ("name", &r.name),
            ("source", &r.source),
            ("target", &r.target),
            ("total", &total),
            ("size", &if size.is_empty() { String::new() } else { format!("{size} MB") }),
            ("data", &data),
            ("log", &log),
        ] {
            if !value.is_empty() {
                if !message.is_empty() {
                    message.push(' ');
                }
                message.push_str(&format!("[{label}: {value}]"));
            }
        }
        let priority = match r.status.as_str() {
            "fail" => "3",
            "warn" => "4",
            _ => "6",
        };
        let mut fields: Vec<(&str, &str)> = vec![
            ("MESSAGE", &message),
            ("PRIORITY", priority),
            ("SYSLOG_IDENTIFIER", &self.tag),
            ("MATRIX_HOST", &self.host),
            ("MATRIX_DATE", &date),
            ("MATRIX_SERVICE", "fct"),
            ("MATRIX_STATUS", &r.status),
        ];
        for (k, v) in [
            ("MATRIX_COMMAND", r.command.as_str()),
            ("MATRIX_NAME", &r.name),
            ("MATRIX_SOURCE", &r.source),
            ("MATRIX_TARGET", &r.target),
            ("MATRIX_TOTAL", &total),
            ("MATRIX_SIZE", &size),
            ("MATRIX_DATA", &data),
            ("MATRIX_LOG", &log),
        ] {
            if !v.is_empty() {
                fields.push((k, v));
            }
        }
        if !self.tag.is_empty() {
            journal(&fields);
        }
    }
}

/// One entry in the journal, in its native protocol (what `logger
/// --journald` sends). A value with a line break goes with its length.
fn journal(fields: &[(&str, &str)]) {
    let mut buf: Vec<u8> = Vec::new();
    for (k, v) in fields {
        buf.extend_from_slice(k.as_bytes());
        if v.contains('\n') {
            buf.push(b'\n');
            buf.extend_from_slice(&(v.len() as u64).to_le_bytes());
        } else {
            buf.push(b'=');
        }
        buf.extend_from_slice(v.as_bytes());
        buf.push(b'\n');
    }
    if let Ok(sock) = UnixDatagram::unbound() {
        let _ = sock.send_to(&buf, "/run/systemd/journal/socket");
    }
}

// ------------------------------------------------------------- paths

/// A path as the record has it: "machine:/path" on another machine, the
/// device's name for a phone or drive the picker mounted, else the path.
pub fn place(machines: &[Machine], p: &Path) -> String {
    if p.as_os_str().is_empty() {
        return String::new();
    }
    let devices = machines::mount_dir().join("devices");
    if let Ok(rest) = p.strip_prefix(&devices) {
        let mut parts = rest.components();
        if let Some(name) = parts.next() {
            let name = name.as_os_str().to_string_lossy();
            return format!("{name}:/{}", parts.as_path().display());
        }
    }
    machines::place_of(machines, p)
}

/// What a record says a job works on: its name, where from, where to.
pub fn subject(machines: &[Machine], sources: &[PathBuf], dest: &Path) -> (String, String, String) {
    let (name, source) = match sources {
        [one] => (file_name(one), place(machines, one)),
        many => {
            // Several from one folder: that folder; else the first one.
            let first = many.first().map(|p| p.parent().unwrap_or(p)).unwrap_or(Path::new(""));
            let from = if many.iter().all(|p| p.parent() == Some(first)) {
                place(machines, first)
            } else {
                many.first().map(|p| place(machines, p)).unwrap_or_default()
            };
            (format!("{} items", many.len()), from)
        }
    };
    (name, source, place(machines, dest))
}

/// "a.jpg, b.jpg and 3 more": what a record names, kept short.
pub fn names(paths: &[String]) -> String {
    const SHOWN: usize = 12;
    let mut out = paths.iter().take(SHOWN).cloned().collect::<Vec<_>>().join(", ");
    if paths.len() > SHOWN {
        out.push_str(&format!(" and {} more", paths.len() - SHOWN));
    }
    out
}

// ------------------------------------------------------------- live

/// The live progress file fct's wrappers keep (fct_state_write in
/// lib-script.nix): written while a copy or move runs, gone when it ends.
pub struct Live {
    path: PathBuf,
    id: String,
    command: String,
    source: String,
    target: String,
    started: String,
    /// The last few (when, bytes done): the rate is taken over them.
    samples: Vec<(Instant, u64)>,
}

/// fct's live folder.
pub fn live_dir() -> PathBuf {
    let base = std::env::var_os("XDG_RUNTIME_DIR")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .unwrap_or_else(|| PathBuf::from("/tmp"));
    base.join("matrix/fct")
}

/// The live file of the `command` that process `pid` runs.
pub fn live_path(command: &str, pid: u32) -> PathBuf {
    live_dir().join(format!("{command}-{pid}.json"))
}

#[derive(Serialize)]
struct LiveState<'a> {
    id: &'a str,
    pid: u32,
    command: &'a str,
    status: &'a str,
    percent: u64,
    bytes_done: u64,
    bytes_total: u64,
    rate: &'a str,
    eta: &'a str,
    current_file: &'a str,
    source: &'a str,
    target: &'a str,
    started: &'a str,
}

/// "12.34MB/s", the way rsync shows a rate.
fn rate_text(per_sec: f64) -> String {
    let units = ["B/s", "kB/s", "MB/s", "GB/s"];
    let mut v = per_sec.max(0.0);
    let mut u = 0;
    while v >= 1000.0 && u + 1 < units.len() {
        v /= 1024.0;
        u += 1;
    }
    format!("{v:.2}{}", units[u])
}

/// "0:01:05", the way rsync shows how long is left.
fn eta_text(secs: u64) -> String {
    format!("{}:{:02}:{:02}", secs / 3600, secs / 60 % 60, secs % 60)
}

impl Live {
    pub fn new(command: &str, source: &str, target: &str) -> Live {
        let pid = std::process::id();
        Live {
            path: live_path(command, pid),
            id: format!("{command}-{pid}"),
            command: command.into(),
            source: source.into(),
            target: target.into(),
            started: chrono::Local::now().to_rfc3339_opts(chrono::SecondsFormat::Secs, false),
            samples: Vec::new(),
        }
    }

    /// Written to a temporary file, then renamed: a reader never sees half.
    pub fn write(&mut self, done: u64, total: u64, current: &str) {
        let now = Instant::now();
        self.samples.push((now, done));
        self.samples.retain(|(t, _)| now.duration_since(*t).as_secs_f64() <= 3.0);
        let (rate, eta) = match (self.samples.first(), self.samples.last()) {
            (Some((t0, d0)), Some((t1, d1))) if t1 > t0 && d1 > d0 => {
                let per_sec = (d1 - d0) as f64 / t1.duration_since(*t0).as_secs_f64();
                let left = total.saturating_sub(done);
                (rate_text(per_sec), if total > 0 { eta_text((left as f64 / per_sec) as u64) } else { String::new() })
            }
            _ => (String::new(), String::new()),
        };
        let state = LiveState {
            id: &self.id,
            pid: std::process::id(),
            command: &self.command,
            status: "running",
            percent: (done * 100).checked_div(total).unwrap_or(0).min(100),
            bytes_done: done,
            bytes_total: total,
            rate: &rate,
            eta: &eta,
            current_file: current,
            source: &self.source,
            target: &self.target,
            started: &self.started,
        };
        let Ok(text) = serde_json::to_string(&state) else { return };
        let _ = std::fs::create_dir_all(live_dir());
        let tmp = self.path.with_extension("json.tmp");
        if std::fs::write(&tmp, text).is_ok() {
            let _ = std::fs::rename(&tmp, &self.path);
        }
    }

    pub fn clear(&self) {
        let _ = std::fs::remove_file(&self.path);
        let _ = std::fs::remove_file(self.path.with_extension("json.tmp"));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sizes_and_rates() {
        assert_eq!(size_mb(0), "0.0");
        assert_eq!(size_mb(1_572_864), "1.5");
        assert_eq!(rate_text(512.0), "512.00B/s");
        assert_eq!(rate_text(12.5 * 1024.0 * 1024.0), "12.50MB/s");
        assert_eq!(eta_text(3725), "1:02:05");
    }

    #[test]
    fn names_are_kept_short() {
        let many: Vec<String> = (1..=15).map(|i| format!("{i}.jpg")).collect();
        let s = names(&many);
        assert!(s.starts_with("1.jpg, 2.jpg"));
        assert!(s.ends_with(" and 3 more"));
    }

    #[test]
    fn places_on_other_machines() {
        let m = |name: &str, user: &str| crate::config::MachineConfig {
            name: name.into(),
            user: user.into(),
            address: "100.1.1.1".into(),
            home: format!("/home/{user}"),
            ..Default::default()
        };
        let cfg = Config { machines: vec![m("here", "sam"), m("mjolnir", "riley")], this_machine: "here".into(), ..Config::default() };
        let list = machines::load(&cfg);
        let mj = list.iter().find(|m| m.name == "mjolnir").unwrap();
        // A copy from mjolnir to here names both sides as they are.
        let (name, source, target) = subject(&list, &[mj.root.join("home/riley/Music/a.mp3")], Path::new("/home/sam/Music"));
        assert_eq!((name.as_str(), source.as_str(), target.as_str()), ("a.mp3", "mjolnir:/home/riley/Music/a.mp3", "/home/sam/Music"));
        // Several from one folder: that folder.
        let two = [mj.root.join("home/riley/x"), mj.root.join("home/riley/y")];
        assert_eq!(subject(&list, &two, &mj.root.join("tmp")), ("2 items".into(), "mjolnir:/home/riley".into(), "mjolnir:/tmp".into()));
        // A phone the picker mounted itself: by its name.
        let phone = machines::mount_dir().join("devices/Pixel/storage/emulated/0/DCIM");
        assert_eq!(place(&list, &phone), "Pixel:/storage/emulated/0/DCIM");
    }

    #[test]
    fn record_lines() {
        let dir = std::env::temp_dir().join(format!("mpp-fct-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let log = dir.join("fct.json");
        let cfg = Config {
            this_machine: "here".into(),
            fct: Some(crate::config::FctConfig { tag: String::new(), log_path: log.display().to_string() }),
            ..Config::default()
        };
        let f = Fct::new(&cfg).unwrap();
        f.write(&Record {
            command: "cp".into(),
            status: "success".into(),
            name: "a.txt".into(),
            source: "mjolnir:/home/riley/a.txt".into(),
            target: "/home/sam".into(),
            total: Some(1),
            bytes: Some(2_097_152),
            log: String::new(),
        });
        let text = std::fs::read_to_string(&log).unwrap();
        let v: serde_json::Value = serde_json::from_str(text.trim()).unwrap();
        assert_eq!(v["host"], "here");
        assert_eq!(v["service"], "fct");
        assert_eq!(v["command"], "cp");
        assert_eq!(v["source"], "mjolnir:/home/riley/a.txt");
        assert_eq!(v["total"], "1");
        assert_eq!(v["size"], "2.0");
        assert!(v["log"].is_null());
        // The keys in log_record_json's order.
        let keys: Vec<&str> = text.split("\":").filter_map(|s| s.rsplit('"').next()).collect();
        assert_eq!(&keys[..4], &["host", "date", "service", "command"]);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
