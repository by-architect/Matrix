// jobs — copies, moves and deletes that go on after the window closes. Each
// runs in a process of its own (this program with --job), started apart
// from the picker, so closing the window, or the terminal going, leaves it
// running. Only cancelling it (ctrl+c on its task) stops it.
//
// How it works:
//   1. The picker writes the job (what, from where, to where) into
//      $XDG_RUNTIME_DIR/matrix-path-picker/jobs/<id>.json and starts the
//      worker on it: a user service of its own (systemd-run), so nothing
//      that ends the window or the portal ends it; where there is none, a
//      process cut loose with setsid.
//   2. The worker rewrites the file as it goes (its pid, how far it is) and
//      once more at the end (how it went). It tells fct too (fct.rs), so
//      `fct status`, `fct log` and the bar show it like a cp or an mv.
//   3. Every open picker reads the folder a few times a second: a job still
//      running is a task in its Tasks panel, one that ended is said in the
//      message line, and its file goes. A picker opened later finds what
//      ran while none was open, and what is still running.
//   4. ctrl+c leaves <id>.cancel next to it: the worker stops, takes back
//      the item it was half way through, and says so. SIGTERM (systemctl
//      stop, logging out) stops it the same way.
//   5. A job that ends while no picker is open also says so in a desktop
//      notification.

use std::ffi::OsString;
use std::fs;
use std::os::fd::AsRawFd;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU64, Ordering};
use std::time::Duration;

use serde::{Deserialize, Serialize};

use crate::app::Level;
use crate::config::Config;
use crate::fct::{self, Fct, Live, Record};
use crate::machines::{self, Machine};
use crate::ops::{self, OpKind, Outcome};
use crate::util::{file_name, have, now_secs, tilde};

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq, Default)]
#[serde(rename_all = "lowercase")]
pub enum JobKind {
    #[default]
    Copy,
    Move,
    /// To the trash.
    Trash,
    /// For good (when the trash would not take it).
    Delete,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Job {
    pub id: String,
    pub kind: JobKind,
    pub sources: Vec<PathBuf>,
    /// Where a copy or move goes.
    pub dest: PathBuf,
    /// What the Tasks panel says: "Copying 3 items → mjolnir:~/Music".
    pub label: String,
    /// When the picker asked for it (seconds since 1970).
    pub asked: i64,
    /// The worker; 0 until it starts.
    pub pid: u32,
    /// Bytes done, and in all.
    pub done: u64,
    pub total: u64,
    pub ended: bool,
    pub outcome: Outcome,
}

/// How long a job may wait for its worker to start before it counts as
/// lost.
const START_LIMIT: i64 = 60;

/// What a worker is started with, when systemd starts it: the user's
/// systemd has its own environment, without what the picker was given.
const PASS_ENV: [&str; 11] = [
    "PATH",
    "HOME",
    "XDG_RUNTIME_DIR",
    "XDG_STATE_HOME",
    "XDG_CACHE_HOME",
    "XDG_DATA_HOME",
    "DBUS_SESSION_BUS_ADDRESS",
    "WAYLAND_DISPLAY",
    "MATRIX_PICKER_STATE_DIR",
    "LANG",
    "LC_ALL",
];

// ------------------------------------------------------------- the files

pub fn dir() -> PathBuf {
    machines::mount_dir().join("jobs")
}

fn file(id: &str) -> PathBuf {
    dir().join(format!("{id}.json"))
}

fn cancel_file(id: &str) -> PathBuf {
    dir().join(format!("{id}.cancel"))
}

fn lock_file(id: &str) -> PathBuf {
    dir().join(format!(".{id}.lock"))
}

static NEXT: AtomicU64 = AtomicU64::new(1);

/// A name no other job has: when, which picker, which of its jobs.
pub fn new_id() -> String {
    let ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    format!("{ms}-{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed))
}

/// Written to a temporary file, then renamed: a reader never sees half.
pub fn save(job: &Job) -> std::io::Result<()> {
    let d = dir();
    fs::create_dir_all(&d)?;
    let tmp = d.join(format!(".{}.tmp", job.id));
    fs::write(&tmp, serde_json::to_vec(job).map_err(std::io::Error::other)?)?;
    fs::rename(&tmp, file(&job.id))
}

pub fn load(id: &str) -> Option<Job> {
    fs::read(file(id)).ok().and_then(|b| serde_json::from_slice(&b).ok())
}

/// Every job, the oldest first.
pub fn scan() -> Vec<Job> {
    let mut out: Vec<Job> = fs::read_dir(dir())
        .map(|rd| {
            rd.flatten()
                .filter(|e| {
                    let n = e.file_name();
                    let n = n.to_string_lossy();
                    !n.starts_with('.') && n.ends_with(".json")
                })
                .filter_map(|e| fs::read(e.path()).ok())
                .filter_map(|b| serde_json::from_slice::<Job>(&b).ok())
                .collect()
        })
        .unwrap_or_default();
    out.sort_by(|a, b| (a.asked, &a.id).cmp(&(b.asked, &b.id)));
    out
}

/// Is a job running that copies from or to a place below `root` (a
/// machine's mount, which must stay while it does)?
pub fn uses(root: &Path) -> bool {
    scan().iter().any(|j| !j.ended && (j.dest.starts_with(root) || j.sources.iter().any(|s| s.starts_with(root))))
}

/// A picker said how it ended: its files go.
pub fn forget(id: &str) {
    for p in [file(id), cancel_file(id), lock_file(id)] {
        let _ = fs::remove_file(p);
    }
}

/// Asks its worker to stop.
pub fn cancel(id: &str) {
    let _ = fs::create_dir_all(dir());
    let _ = fs::write(cancel_file(id), b"");
}

/// Is its worker still at it? A pid used again by another program does
/// not count: the worker's command line names the job.
pub fn alive(job: &Job) -> bool {
    job.pid != 0
        && fs::read(format!("/proc/{}/cmdline", job.pid))
            .map(|c| c.split(|&b| b == 0).any(|a| a == job.id.as_bytes()))
            .unwrap_or(false)
}

/// A job that ended without saying so: its worker was killed (or never
/// started). Marked ended here, with why; fct gets the ending it missed.
pub fn lost(cfg: &Config, machines: &[Machine], job: &mut Job) -> bool {
    if job.ended || alive(job) || (job.pid == 0 && now_secs().saturating_sub(job.asked) < START_LIMIT) {
        return false;
    }
    let why = if job.pid == 0 {
        "it never started".to_string()
    } else {
        match job.kind {
            JobKind::Copy | JobKind::Move => {
                format!("it was stopped from outside before it finished; a half-copied item may be left in {}", tilde(&job.dest))
            }
            _ => "it was stopped from outside before it finished".to_string(),
        }
    };
    job.ended = true;
    job.outcome.errors.push(why.clone());
    if job.pid != 0
        && let Some(command) = command_of(job.kind)
    {
        let _ = fs::remove_file(fct::live_path(command, job.pid));
        if let Some(f) = Fct::new(cfg) {
            let (name, source, target) = subject(machines, job);
            f.write(&Record { command: command.into(), status: "fail".into(), name, source, target, log: format!("Stopped: {why}."), ..Default::default() });
        }
    }
    true
}

// ------------------------------------------------------------- open pickers

fn open_mark() -> PathBuf {
    dir().join(format!(".open-{}", std::process::id()))
}

/// This picker is open: a job that ends now is said here, not in a
/// notification.
pub fn mark_open() {
    let _ = fs::create_dir_all(dir());
    let _ = fs::write(open_mark(), b"");
}

pub fn unmark_open() {
    let _ = fs::remove_file(open_mark());
}

/// Is any picker open? Marks left by one that was killed are dropped.
pub fn any_open() -> bool {
    let mut open = false;
    for e in fs::read_dir(dir()).into_iter().flatten().flatten() {
        let n = e.file_name().to_string_lossy().to_string();
        let Some(pid) = n.strip_prefix(".open-") else { continue };
        if Path::new("/proc").join(pid).exists() {
            open = true;
        } else {
            let _ = fs::remove_file(e.path());
        }
    }
    open
}

// ------------------------------------------------------------- starting

/// Starts the worker for a job already saved. As a user service of its own
/// first: the window, the portal and their process groups can all go and
/// it stays. Where the user has no systemd, cut loose with setsid and a
/// second fork, so it is nobody's child and no terminal's.
pub fn launch(id: &str, config: Option<&Path>) -> Result<(), String> {
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let mut args: Vec<OsString> = Vec::new();
    if let Some(c) = config {
        args.push("--config".into());
        args.push(c.into());
    }
    args.push("--job".into());
    args.push(id.into());

    if have("systemd-run") {
        let mut c = Command::new("systemd-run");
        c.args(["--user", "--quiet", "--collect"]).arg(format!("--unit=matrix-path-picker-job-{id}"));
        if let Some(job) = load(id) {
            c.arg(format!("--description=File picker: {}", job.label));
        }
        for var in PASS_ENV {
            if let Some(v) = std::env::var_os(var) {
                let mut a = OsString::from(format!("--setenv={var}="));
                a.push(v);
                c.arg(a);
            }
        }
        c.arg("--").arg(&exe).args(&args);
        c.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        if c.status().is_ok_and(|s| s.success()) {
            return Ok(());
        }
    }

    let mut c = Command::new(&exe);
    c.args(&args).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    unsafe {
        c.pre_exec(|| {
            if libc::setsid() < 0 {
                return Err(std::io::Error::last_os_error());
            }
            match libc::fork() {
                -1 => Err(std::io::Error::last_os_error()),
                // The second child goes on to be the worker.
                0 => Ok(()),
                // The first ends at once, so the worker is nobody's child.
                _ => libc::_exit(0),
            }
        });
    }
    let mut child = c.spawn().map_err(|e| e.to_string())?;
    let _ = child.wait();
    Ok(())
}

// ------------------------------------------------------------- the worker

static STOP: AtomicBool = AtomicBool::new(false);
static SIGNAL: AtomicI32 = AtomicI32::new(0);

extern "C" fn on_signal(sig: libc::c_int) {
    SIGNAL.store(sig, Ordering::Relaxed);
    STOP.store(true, Ordering::Relaxed);
}

/// Held while the worker runs: a job started twice still runs once.
fn lock(id: &str) -> Option<fs::File> {
    let f = fs::OpenOptions::new().create(true).truncate(false).write(true).open(lock_file(id)).ok()?;
    let rc = unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    (rc == 0).then_some(f)
}

/// The worker: `matrix-path-picker-tui --job ID`. Runs the job, tells fct,
/// saves how it ended. 0 once the job has an ending, 2 when there is no
/// such job.
pub fn run(cfg: &Config, id: &str) -> i32 {
    let Some(mut job) = load(id) else {
        eprintln!("matrix-path-picker: there is no job {id}");
        return 2;
    };
    let Some(_lock) = lock(id) else { return 0 };
    if job.ended {
        return 0;
    }
    unsafe {
        // No terminal to lose: a hangup is not a cancel.
        libc::signal(libc::SIGHUP, libc::SIG_IGN);
        for sig in [libc::SIGTERM, libc::SIGINT] {
            libc::signal(sig, on_signal as *const () as libc::sighandler_t);
        }
    }
    job.pid = std::process::id();
    let _ = save(&job);
    // Looked for apart from the copy, so a copy waiting on a slow machine
    // still stops as soon as it can; and once now, for a cancel that came
    // before the worker did.
    let flag = cancel_file(id);
    if flag.exists() {
        STOP.store(true, Ordering::Relaxed);
    }
    std::thread::Builder::new()
        .name("cancel".into())
        .spawn(move || {
            while !STOP.load(Ordering::Relaxed) {
                if flag.exists() {
                    STOP.store(true, Ordering::Relaxed);
                }
                std::thread::sleep(Duration::from_millis(200));
            }
        })
        .ok();

    let machines = machines::load(cfg);
    machines::register(&machines);
    let fct = Fct::new(cfg);
    job.outcome = work(cfg, &machines, fct.as_ref(), &mut job);
    job.ended = true;
    let _ = save(&job);
    if !any_open() {
        notify(&job);
    }
    0
}

fn command_of(kind: JobKind) -> Option<&'static str> {
    match kind {
        JobKind::Copy => Some("cp"),
        JobKind::Move => Some("mv"),
        // The trash command (fct-rm) logs itself.
        JobKind::Trash => None,
        JobKind::Delete => Some("rm"),
    }
}

/// Name, source, target, as fct's records have them.
fn subject(machines: &[Machine], job: &Job) -> (String, String, String) {
    fct::subject(machines, &job.sources, &job.dest)
}

fn work(cfg: &Config, machines: &[Machine], fct: Option<&Fct>, job: &mut Job) -> Outcome {
    let command = command_of(job.kind);
    let (name, source, target) = subject(machines, job);
    let log = |status: &str, total: Option<u64>, bytes: Option<u64>, text: String| {
        if let (Some(f), Some(command)) = (fct, command) {
            f.write(&Record {
                command: command.into(),
                status: status.into(),
                name: name.clone(),
                source: source.clone(),
                target: target.clone(),
                total,
                bytes,
                log: text,
            });
        }
    };
    log("started", None, None, String::new());

    let (sources, dest) = (job.sources.clone(), job.dest.clone());
    let out = match job.kind {
        JobKind::Copy | JobKind::Move => {
            let kind = if job.kind == JobKind::Copy { OpKind::Copy } else { OpKind::Move };
            let mut live = fct.zip(command).map(|(_, c)| Live::new(c, &source, &target));
            let mut report = |done: u64, total: u64, current: &Path| {
                job.done = done;
                job.total = total;
                let _ = save(job);
                if let Some(l) = live.as_mut() {
                    l.write(done, total, &fct::place(machines, current));
                }
            };
            let out = ops::run_op(kind, &sources, &dest, &STOP, &mut report);
            if let Some(l) = &live {
                l.clear();
            }
            out
        }
        JobKind::Trash | JobKind::Delete => {
            let result = if job.kind == JobKind::Trash {
                ops::trash(&sources, &cfg.trash_command, &STOP)
            } else {
                ops::delete_for_good(&sources, &STOP)
            };
            let cancelled = STOP.load(Ordering::Relaxed);
            Outcome {
                done: sources.iter().filter(|p| fs::symlink_metadata(p).is_err()).map(|p| (p.clone(), PathBuf::new())).collect(),
                errors: match result {
                    Ok(()) => Vec::new(),
                    Err(e) if cancelled && e == "cancelled" => Vec::new(),
                    Err(e) => vec![e],
                },
                cancelled,
                ..Outcome::default()
            }
        }
    };

    let (status, text) = ending(job.kind, &sources, &out);
    let total = if out.files > 0 { out.files } else { out.done.len() as u64 };
    log(status, Some(total), (out.bytes > 0).then_some(out.bytes), text);
    out
}

/// What fct's record says about how it went: its status, and its log.
fn ending(kind: JobKind, sources: &[PathBuf], out: &Outcome) -> (&'static str, String) {
    let verb = match kind {
        JobKind::Copy => "copied",
        JobKind::Move => "moved",
        JobKind::Trash => "moved to the trash",
        JobKind::Delete => "deleted for good",
    };
    let done: Vec<String> = out.done.iter().map(|(f, _)| file_name(f)).collect();
    let of = format!("{} of {}", done.len(), sources.len());
    if out.cancelled {
        let by = match SIGNAL.load(Ordering::Relaxed) {
            0 => "Cancelled in the file picker".to_string(),
            libc::SIGTERM => "Stopped by SIGTERM".to_string(),
            libc::SIGINT => "Stopped by SIGINT".to_string(),
            s => format!("Stopped by signal {s}"),
        };
        let back = if matches!(kind, JobKind::Copy | JobKind::Move) { "; the item under way was taken back, so nothing is left half-copied" } else { "" };
        return ("fail", format!("{by} after {of} were {verb}{back}."));
    }
    if !out.errors.is_empty() {
        let lead = if done.is_empty() { format!("Nothing was {verb}") } else { format!("Only {of} were {verb}") };
        return ("fail", format!("{lead}; failed: {}.", out.errors.join("; ")));
    }
    let mut text = format!("{} in the file picker: {}.", capitalize(verb), fct::names(&done));
    let renamed: Vec<String> = out
        .done
        .iter()
        .filter(|(f, t)| !t.as_os_str().is_empty() && f.file_name() != t.file_name())
        .map(|(f, t)| format!("{} as {}", file_name(f), file_name(t)))
        .collect();
    if !renamed.is_empty() {
        text.push_str(&format!(" The name was taken, so: {}.", fct::names(&renamed)));
    }
    if !out.skipped.is_empty() {
        text.push_str(&format!(" Left out, as the target cannot hold links: {}.", fct::names(&out.skipped)));
    }
    ("success", text)
}

fn capitalize(s: &str) -> String {
    let mut c = s.chars();
    c.next().map(|f| f.to_uppercase().collect::<String>() + c.as_str()).unwrap_or_default()
}

/// How a job went, in a sentence: the picker's message line, and the
/// notification when no picker is open.
pub fn summary(job: &Job) -> (Level, String) {
    let out = &job.outcome;
    match job.kind {
        JobKind::Copy | JobKind::Move => {
            let verb = if job.kind == JobKind::Copy { "copied" } else { "moved" };
            let n = out.done.len();
            let what = match out.done.as_slice() {
                [(from, _)] => file_name(from),
                _ => format!("{n} item{}", if n == 1 { "" } else { "s" }),
            };
            let mut msg = format!("{verb} {what} to {}", tilde(&job.dest));
            if out.renamed > 0 {
                msg.push_str(&format!(", {} renamed because the name was taken", out.renamed));
            }
            if !out.skipped.is_empty() {
                let n = out.skipped.len();
                msg.push_str(&format!(", {n} link{} left out (the target cannot hold links)", if n == 1 { "" } else { "s" }));
            }
            if out.cancelled {
                (Level::Warn, format!("cancelled; {msg}"))
            } else if !out.errors.is_empty() {
                (Level::Error, format!("{msg}; failed: {}", out.errors.join("; ")))
            } else {
                (Level::Ok, msg)
            }
        }
        JobKind::Trash | JobKind::Delete => {
            let n = job.sources.len();
            let what = if n == 1 { file_name(&job.sources[0]) } else { format!("{n} items") };
            let did = if job.kind == JobKind::Delete { format!("deleted {what}") } else { format!("{what} moved to the trash") };
            if out.cancelled {
                (Level::Warn, format!("cancelled; {} of {n} gone", out.done.len()))
            } else if !out.errors.is_empty() {
                (Level::Error, out.errors.join("; "))
            } else {
                (Level::Ok, did)
            }
        }
    }
}

fn notify(job: &Job) {
    if !have("notify-send") {
        return;
    }
    let (level, text) = summary(job);
    let mut c = Command::new("notify-send");
    c.args(["--app-name=File picker", "--icon=folder"]);
    if level == Level::Error {
        c.arg("--urgency=critical");
    }
    c.arg(capitalize(&text));
    c.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    let _ = c.status();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn endings() {
        let s = vec![PathBuf::from("/a/x.jpg"), PathBuf::from("/a/y.jpg")];
        let ok = Outcome {
            done: vec![(s[0].clone(), "/b/x.jpg".into()), (s[1].clone(), "/b/y (2).jpg".into())],
            renamed: 1,
            ..Outcome::default()
        };
        let (st, text) = ending(JobKind::Copy, &s, &ok);
        assert_eq!(st, "success");
        assert_eq!(text, "Copied in the file picker: x.jpg, y.jpg. The name was taken, so: y.jpg as y (2).jpg.");
        let failed = Outcome { errors: vec!["x.jpg: Permission denied".into()], ..Outcome::default() };
        assert_eq!(ending(JobKind::Move, &s, &failed), ("fail", "Nothing was moved; failed: x.jpg: Permission denied.".into()));
        let cancelled = Outcome { done: vec![(s[0].clone(), "/b/x.jpg".into())], cancelled: true, ..Outcome::default() };
        let (st, text) = ending(JobKind::Copy, &s, &cancelled);
        assert_eq!(st, "fail");
        assert!(text.starts_with("Cancelled in the file picker after 1 of 2 were copied;"), "{text}");
    }

    #[test]
    fn summaries() {
        let job = Job {
            kind: JobKind::Move,
            sources: vec!["/a/x".into()],
            dest: "/b".into(),
            outcome: Outcome { done: vec![("/a/x".into(), "/b/x".into())], ..Outcome::default() },
            ..Job::default()
        };
        assert_eq!(summary(&job), (Level::Ok, "moved x to /b".into()));
        let job = Job { kind: JobKind::Trash, sources: vec!["/a/x".into(), "/a/y".into()], ..Job::default() };
        assert_eq!(summary(&job), (Level::Ok, "2 items moved to the trash".into()));
    }
}
