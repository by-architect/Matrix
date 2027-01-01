// agent — what runs on each machine and says what is happening there.
//
// The screen starts one per machine: in its own process for the machine it
// runs on, and as `matrix monitor --agent` over SSH for every other NixOS
// host. Each agent measures only its own machine — from /proc, /sys,
// systemd, ss, tailscale, Syncthing's local API and the matrix log files —
// and sends what it found as proto::Msg lines. Nothing is measured from a
// distance, the same rule `matrix security compare` follows.
//
// Collectors run on their own threads, grouped by how slow they can be, so
// a hanging `systemctl` never stops the CPU graph:
//
//   fast    /proc and /sys only: CPU, memory, network counters, processes
//           (every one of them while the screen shows them), fct's live
//           operations                                          every 1-2s
//   net     ss, the neighbour table and tailscale               every 2s
//   slow    systemd units and timers, sessions, disks, the Wi-Fi it is on,
//           docker, download folders, the disks' top folders    every 3s-1m
//   sync    Syncthing's REST API, and its events                every 2-4s
//   logs    every log file this host keeps, followed            every 0.7s
//
// Commands (health, shield, sync, netdev) run the matrix command itself, on
// a thread each, and answer with a Reply; procs only says "send every
// process for a while"; actions and act are the Commands tab's (actions.rs).

pub mod actions;
pub mod commands;
pub mod extras;
pub mod logs;
pub mod net;
pub mod places;
pub mod procs;
pub mod shell;
pub mod sys;
pub mod units;

use std::collections::HashMap;
use std::io::{BufRead, Write};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::proto::{self, Cmd, Hello, Msg};

pub type Emit = Arc<dyn Fn(Msg) + Send + Sync>;

pub struct Ctx {
    pub host: String,
    pub user: String,
    pub home: String,
    pub runtime: String,
    pub matrix: String,
    /// Until when (epoch seconds) every process is sent, not only the
    /// busiest: the screen asks while it shows this machine's processes.
    pub procs_until: AtomicU64,
}

impl Ctx {
    /// A context that only runs the matrix command (a command's helpers).
    pub fn for_matrix(matrix: String) -> Ctx {
        Ctx { host: String::new(), user: String::new(), home: String::new(), runtime: String::new(), matrix, procs_until: AtomicU64::new(0) }
    }

    pub fn detect() -> Ctx {
        let uid = unsafe { libc::getuid() };
        let user = std::env::var("USER")
            .ok()
            .filter(|u| !u.is_empty())
            .or_else(|| procs::passwd().get(&uid).cloned())
            .unwrap_or_else(|| uid.to_string());
        let home = std::env::var("HOME").unwrap_or_else(|_| format!("/home/{user}"));
        let runtime = std::env::var("XDG_RUNTIME_DIR")
            .ok()
            .filter(|r| !r.is_empty())
            .unwrap_or_else(|| format!("/run/user/{uid}"));
        Ctx { host: crate::config::current_host(), user, home, runtime, matrix: crate::config::matrix_bin(), procs_until: AtomicU64::new(0) }
    }

    pub fn hello(&self) -> Hello {
        let read = |p: &str| std::fs::read_to_string(p).unwrap_or_default().trim().to_string();
        let os = read("/etc/os-release")
            .lines()
            .find_map(|l| l.strip_prefix("PRETTY_NAME=").map(|v| v.trim_matches('"').to_string()))
            .unwrap_or_default();
        let uptime: f64 = read("/proc/uptime").split_whitespace().next().and_then(|v| v.parse().ok()).unwrap_or(0.0);
        let generation = std::fs::read_link("/nix/var/nix/profiles/system")
            .ok()
            .and_then(|p| {
                let s = p.to_string_lossy().into_owned();
                s.strip_prefix("system-").and_then(|r| r.strip_suffix("-link")).map(String::from)
            })
            .unwrap_or_default();
        Hello {
            v: proto::PROTO,
            host: self.host.clone(),
            agent: env!("CARGO_PKG_VERSION").into(),
            kind: "full".into(),
            user: self.user.clone(),
            os,
            kernel: read("/proc/sys/kernel/osrelease"),
            boot: crate::util::now() - uptime,
            generation,
        }
    }
}

/// What the slow thread reads and the fast one sends with the rest: a sick
/// USB disk can block statvfs, and the Wi-Fi's name takes a command.
#[derive(Default, Clone)]
struct Slow {
    disks: Vec<proto::Disk>,
    /// The Wi-Fi each card is on.
    wifi: HashMap<String, String>,
}

/// Every collector, started. Returns where to send commands.
pub fn start(ctx: Arc<Ctx>, emit: Emit, files_only: bool) -> Sender<Cmd> {
    emit(Msg::Hello(ctx.hello()));
    if files_only {
        spawn("files", move || logs::files(&ctx, emit));
        // A files-only agent never runs commands from its reader.
        return channel().0;
    }

    let slow: Arc<Mutex<Slow>> = Arc::default();

    {
        let (ctx, emit, slow) = (ctx.clone(), emit.clone(), slow.clone());
        spawn("fast", move || fast_loop(ctx, emit, slow));
    }
    {
        let emit = emit.clone();
        spawn("net", move || net_loop(emit));
    }
    {
        let (ctx, emit) = (ctx.clone(), emit.clone());
        spawn("slow", move || slow_loop(ctx, emit, slow));
    }
    {
        let (ctx, emit) = (ctx.clone(), emit.clone());
        spawn("syncthing", move || extras::syncthing_loop(ctx, emit));
    }
    {
        let (ctx, emit) = (ctx.clone(), emit.clone());
        spawn("logs", move || logs::run(ctx, emit));
    }

    let (tx, rx) = channel::<Cmd>();
    spawn("commands", move || command_loop(ctx, emit, rx));
    tx
}

fn spawn<F: FnOnce() + Send + 'static>(name: &str, f: F) {
    let _ = std::thread::Builder::new().name(format!("agent-{name}")).spawn(f);
}

fn fast_loop(ctx: Arc<Ctx>, emit: Emit, slow: Arc<Mutex<Slow>>) {
    let mut sys = sys::SysCollector::new();
    let mut procs = procs::ProcCollector::new();
    let mut tick: u64 = 0;
    loop {
        let start = Instant::now();
        let mut s = sys.sample();
        let mut read = slow.lock().map(|r| r.clone()).unwrap_or_default();
        s.disks = read.disks;
        for n in s.nets.iter_mut() {
            n.ssid = read.wifi.remove(&n.name).unwrap_or_default();
        }
        let uptime = s.uptime;
        emit(Msg::Sys(s));
        emit(Msg::Ops(extras::fct_ops(&ctx)));
        if tick % 2 == 0 {
            let all = ctx.procs_until.load(Ordering::Relaxed) as f64 > crate::util::now();
            emit(Msg::Procs(procs.sample(uptime, all)));
        }
        tick += 1;
        sleep_rest(start, Duration::from_millis(1000));
    }
}

fn net_loop(emit: Emit) {
    let mut net = net::NetCollector::new();
    let mut ts = extras::TailscaleCollector::new();
    loop {
        let start = Instant::now();
        if let Some(n) = net.sample() {
            emit(Msg::Net(n));
        }
        if let Some(t) = ts.sample() {
            emit(Msg::Tailscale(t));
        }
        sleep_rest(start, Duration::from_millis(2000));
    }
}

fn slow_loop(ctx: Arc<Ctx>, emit: Emit, slow: Arc<Mutex<Slow>>) {
    let mut units = units::UnitCollector::new();
    let mut docker = extras::DockerCollector::new();
    let builds = std::path::Path::new(&ctx.home).join(".local/state/matrix/builds");
    let mut security_run = logs::last_security_run(&builds);
    let mut tick: u64 = 0;
    loop {
        let start = Instant::now();
        let latest = logs::last_security_run(&builds);
        if latest.is_some() && latest != security_run {
            security_run = latest;
            emit(Msg::SecurityUpdated);
        }
        emit(Msg::Units(units.sample()));
        if tick % 2 == 0 {
            emit(Msg::Sessions(extras::sessions(&ctx)));
        }
        if tick % 4 == 0 {
            let read = Slow { disks: sys::disks(), wifi: net::wifi() };
            if let Ok(mut lock) = slow.lock() {
                *lock = read;
            }
        }
        if tick % 4 == 1 {
            if let Some(d) = docker.sample() {
                emit(Msg::Docker(d));
            }
        }
        emit(Msg::Downloads(places::downloads(&ctx)));
        if tick % 20 == 0 {
            emit(Msg::Places(places::places(&ctx)));
        }
        tick += 1;
        sleep_rest(start, Duration::from_millis(3000));
    }
}

fn command_loop(ctx: Arc<Ctx>, emit: Emit, rx: Receiver<Cmd>) {
    while let Ok(cmd) = rx.recv() {
        let (ctx, emit) = (ctx.clone(), emit.clone());
        spawn("command", move || emit(Msg::Reply(commands::run(&ctx, &cmd))));
    }
}

fn sleep_rest(start: Instant, period: Duration) {
    let spent = start.elapsed();
    if spent < period {
        std::thread::sleep(period - spent);
    }
}

/// `matrix monitor --agent`: messages to stdout, commands from stdin. Ends
/// when either side of the pipe goes away — that is how a dropped SSH
/// connection stops the remote agent.
pub fn run_stdio(files_only: bool) -> ! {
    // A non-interactive SSH command may come without XDG_RUNTIME_DIR, and
    // `systemctl --user` cannot find the user's manager without it. Set
    // before any thread starts, which is what makes set_var safe here.
    if std::env::var("XDG_RUNTIME_DIR").map(|v| v.is_empty()).unwrap_or(true) {
        let uid = unsafe { libc::getuid() };
        unsafe { std::env::set_var("XDG_RUNTIME_DIR", format!("/run/user/{uid}")) };
    }
    unsafe { std::env::set_var("NO_COLOR", "1") };

    let (out_tx, out_rx) = channel::<Msg>();
    let emit: Emit = Arc::new(move |m| {
        let _ = out_tx.send(m);
    });

    let ctx = Arc::new(Ctx::detect());
    let cmds = start(ctx, emit, files_only);

    std::thread::spawn(move || {
        let stdin = std::io::stdin();
        for line in stdin.lock().lines() {
            let Ok(line) = line else { break };
            if let Ok(cmd) = serde_json::from_str::<Cmd>(&line) {
                let _ = cmds.send(cmd);
            }
        }
        std::process::exit(0);
    });

    let stdout = std::io::stdout();
    let mut out = std::io::BufWriter::new(stdout.lock());
    while let Ok(msg) = out_rx.recv() {
        let line = proto::to_line(&msg);
        if writeln!(out, "{line}").is_err() {
            std::process::exit(0);
        }
        // Flush once the queue is drained, not per message: a backlog of
        // thousands of records goes out in big writes.
        while let Ok(m) = out_rx.try_recv() {
            if writeln!(out, "{}", proto::to_line(&m)).is_err() {
                std::process::exit(0);
            }
        }
        if out.flush().is_err() {
            std::process::exit(0);
        }
    }
    std::process::exit(0);
}
