// hub — one link per machine, all feeding one channel.
//
//   this machine   the agent runs inside this process; nothing to connect
//   a NixOS host   `ssh <host> matrix monitor --agent`, the full agent
//   a phone        the Android agent (agent/android.sh), sent over SSH and
//                  run there; its output is turned into the same messages
//                  here (android.rs), which also answers health and shield
//   anything else  `ssh <host> sh -s` fed the basic agent (agent/shell.rs)
//
// A NixOS host whose matrix has no `monitor` yet (not rebuilt since this
// was added) answers "unknown command"; its link then falls back to the
// basic agent and says why, so the machine is still on the screen.
//
// A link that drops is tried again, waiting a little longer each time (2s
// up to 30s); R on the screen tries every machine again at once. SSH runs
// with BatchMode — a password prompt can never appear in the middle of the
// screen — and the same options every other matrix fan-out uses.

use std::io::{BufRead, BufReader, Write};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::agent;
use crate::config::{Device, Fleet};
use crate::proto::{self, Cmd, Msg};

pub enum Event {
    Msg(usize, Msg),
    Link(usize, LinkState),
}

#[derive(Clone, Debug, PartialEq)]
pub enum LinkState {
    Connecting,
    /// "full" or "basic", and why it is basic when it is.
    Online { agent: String, note: String },
    Lost(String),
}

struct Ctl {
    cmds: Mutex<Option<Sender<Cmd>>>,
    pid: AtomicU32,
    retry_now: AtomicBool,
    force_basic: AtomicBool,
}

pub struct Hub {
    links: Vec<Arc<Ctl>>,
    next: AtomicU64,
}

#[derive(Clone, Copy, PartialEq)]
pub enum Mode {
    Live,
    Demo,
}

impl Hub {
    pub fn start(fleet: &Fleet, mode: Mode) -> (Hub, Receiver<Event>) {
        Self::connect(fleet, mode, false)
    }

    pub fn files(fleet: &Fleet, mode: Mode) -> (Hub, Receiver<Event>) {
        Self::connect(fleet, mode, true)
    }

    fn connect(fleet: &Fleet, mode: Mode, files_only: bool) -> (Hub, Receiver<Event>) {
        let (tx, rx) = channel::<Event>();
        let mut links = Vec::new();
        for (i, dev) in fleet.devices.iter().enumerate() {
            let ctl = Arc::new(Ctl {
                cmds: Mutex::new(None),
                pid: AtomicU32::new(0),
                retry_now: AtomicBool::new(false),
                force_basic: AtomicBool::new(false),
            });
            links.push(ctl.clone());
            // Phones can be endpoints, but do not run Matrix FCT agents.
            if files_only && !dev.local && (!dev.nixos || !fleet.may_reach(0, i)) {
                continue;
            }
            let (dev, tx) = (dev.clone(), tx.clone());
            if mode == Mode::Demo {
                crate::demo::start(i, dev, fleet.clone(), tx, ctl_sender(ctl));
            } else if dev.local {
                local_link(i, tx, ctl, files_only);
            } else if dev.platform == "android" {
                std::thread::spawn(move || android_link(i, dev, tx, ctl));
            } else {
                std::thread::spawn(move || ssh_link(i, dev, tx, ctl, files_only));
            }
        }
        (Hub { links, next: AtomicU64::new(1) }, rx)
    }

    /// Ask one machine's agent something. None when it is not connected.
    pub fn ask(&self, host: usize, cmd: &str) -> Option<u64> {
        let ctl = self.links.get(host)?;
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        let lock = ctl.cmds.lock().ok()?;
        let tx = lock.as_ref()?;
        tx.send(Cmd { id, cmd: cmd.to_string() }).ok()?;
        Some(id)
    }

    /// Drop every SSH link and connect again now.
    pub fn reconnect_all(&self) {
        for ctl in &self.links {
            ctl.retry_now.store(true, Ordering::Relaxed);
            ctl.force_basic.store(false, Ordering::Relaxed);
            kill(ctl);
        }
    }

    pub fn shutdown(&self) {
        for ctl in &self.links {
            kill(ctl);
        }
    }
}

/// The demo answers commands too: hand it a slot to put its sender in.
pub type CmdSlot = Arc<dyn Fn(Sender<Cmd>) + Send + Sync>;

fn ctl_sender(ctl: Arc<Ctl>) -> CmdSlot {
    Arc::new(move |tx| {
        if let Ok(mut l) = ctl.cmds.lock() {
            *l = Some(tx);
        }
    })
}

fn kill(ctl: &Ctl) {
    let pid = ctl.pid.load(Ordering::Relaxed);
    if pid > 0 {
        unsafe { libc::kill(pid as libc::pid_t, libc::SIGTERM) };
    }
}

/// Every line a machine sends, whatever bytes it holds. Text cut in the
/// middle of a letter (a log read from an offset, a process name cut short)
/// is not UTF-8, and must not end the link the way a strict reader would.
fn lines_of<R: std::io::Read>(r: R) -> impl Iterator<Item = String> {
    let mut reader = BufReader::new(r);
    std::iter::from_fn(move || {
        let mut buf = Vec::new();
        match reader.read_until(b'\n', &mut buf) {
            Ok(0) | Err(_) => None,
            Ok(_) => {
                if buf.last() == Some(&b'\n') {
                    buf.pop();
                    if buf.last() == Some(&b'\r') {
                        buf.pop();
                    }
                }
                Some(String::from_utf8_lossy(&buf).into_owned())
            }
        }
    })
}

fn local_link(i: usize, tx: Sender<Event>, ctl: Arc<Ctl>, files_only: bool) {
    let _ = tx.send(Event::Link(i, LinkState::Online { agent: "full".into(), note: String::new() }));
    let out = tx.clone();
    let emit: agent::Emit = Arc::new(move |m| {
        let _ = out.send(Event::Msg(i, m));
    });
    let cmds = agent::start(Arc::new(agent::Ctx::detect()), emit, files_only);
    if let Ok(mut l) = ctl.cmds.lock() {
        *l = Some(cmds);
    }
}

/// ssh with the options every matrix fan-out uses, to a device.
pub(crate) fn ssh_base(dev: &Device) -> Command {
    let mut c = Command::new("ssh");
    c.args([
        "-T",
        "-o",
        "ConnectTimeout=6",
        "-o",
        "BatchMode=yes",
        "-o",
        "StrictHostKeyChecking=accept-new",
        "-o",
        "ServerAliveInterval=10",
        "-o",
        "ServerAliveCountMax=3",
        "-o",
        "Compression=yes",
        "-p",
        &dev.port.to_string(),
        &format!("{}@{}", dev.user, dev.ip),
    ]);
    c
}

fn ssh_command(dev: &Device, basic: bool, files_only: bool) -> Command {
    let mut c = ssh_base(dev);
    if basic {
        c.args(["sh", "-s"]);
    } else if files_only {
        // Older agents start immediately on --agent and ignore the trailing flag.
        c.arg("/run/current-system/sw/bin/matrix monitor --agent --files-only");
    } else {
        // The full path: a command over SSH does not always get the login PATH.
        c.arg("/run/current-system/sw/bin/matrix monitor --agent");
    }
    c.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
    c
}

fn ssh_link(i: usize, dev: Device, tx: Sender<Event>, ctl: Arc<Ctl>, files_only: bool) {
    let mut backoff = 2u64;
    loop {
        let basic = !dev.nixos || ctl.force_basic.load(Ordering::Relaxed);
        let _ = tx.send(Event::Link(i, LinkState::Connecting));
        let started = Instant::now();
        let outcome = run_once(i, &dev, basic, files_only, &tx, &ctl);
        if let Ok(mut l) = ctl.cmds.lock() {
            *l = None;
        }
        ctl.pid.store(0, Ordering::Relaxed);

        match outcome {
            Outcome::NoMonitor if files_only => return,
            Outcome::NoMonitor => {
                ctl.force_basic.store(true, Ordering::Relaxed);
                continue;
            }
            Outcome::Ended(why) => {
                let _ = tx.send(Event::Link(i, LinkState::Lost(why)));
            }
        }
        // A link that held for a while starts its waiting over.
        if started.elapsed() > Duration::from_secs(60) {
            backoff = 2;
        }
        let until = Instant::now() + Duration::from_secs(backoff);
        while Instant::now() < until {
            if ctl.retry_now.swap(false, Ordering::Relaxed) {
                backoff = 1;
                break;
            }
            std::thread::sleep(Duration::from_millis(200));
        }
        backoff = (backoff * 2).min(30);
    }
}

enum Outcome {
    /// The host answered, but its matrix has no monitor: use the basic agent.
    NoMonitor,
    Ended(String),
}

fn run_once(i: usize, dev: &Device, basic: bool, files_only: bool, tx: &Sender<Event>, ctl: &Arc<Ctl>) -> Outcome {
    let mut child: Child = match ssh_command(dev, basic, files_only).spawn() {
        Ok(c) => c,
        Err(e) => return Outcome::Ended(format!("cannot start ssh: {e}")),
    };
    ctl.pid.store(child.id(), Ordering::Relaxed);

    let mut stdin = child.stdin.take();
    if basic {
        if let Some(s) = stdin.as_mut() {
            let _ = s.write_all(agent::shell::script(&dev.name).as_bytes());
            let _ = s.flush();
        }
    }
    // Commands go to the agent's stdin from a thread of their own.
    let (ctx, crx) = channel::<Cmd>();
    if !basic {
        if let Some(mut s) = stdin.take() {
            std::thread::spawn(move || {
                while let Ok(cmd) = crx.recv() {
                    let line = serde_json::to_string(&cmd).unwrap_or_default();
                    if writeln!(s, "{line}").is_err() || s.flush().is_err() {
                        break;
                    }
                }
            });
        }
    }
    // The basic agent answers no commands: keep its stdin open (closing it
    // would end `sh -s`) and leave the command slot empty.
    let _keep_open = stdin;

    // stderr is read to its end on a thread: the last lines say why a link
    // ended, and a matrix without `monitor` says "unknown command" first and
    // then prints its whole help.
    let stderr = child.stderr.take().map(|err| {
        std::thread::spawn(move || {
            let mut last: Vec<String> = Vec::new();
            let mut no_monitor = false;
            for line in lines_of(err) {
                let l = line.to_lowercase();
                if l.contains("unknown command") || l.contains("no such file or directory") || l.contains("command not found") {
                    no_monitor = true;
                }
                last.push(line);
                if last.len() > 20 {
                    last.remove(0);
                }
            }
            (last, no_monitor)
        })
    });

    let mut hello = false;
    if let Some(out) = child.stdout.take() {
        for line in lines_of(out) {
            let Some(msg) = proto::parse(&line) else { continue };
            if let Msg::Hello(h) = &msg {
                hello = true;
                if !basic {
                    if let Ok(mut l) = ctl.cmds.lock() {
                        *l = Some(ctx.clone());
                    }
                }
                let note = if basic && dev.nixos {
                    format!("{} has no `matrix monitor` yet — rebuild it for the full view", dev.name)
                } else if basic {
                    "not a NixOS host: the basic view (CPU, memory, disks, network, battery)".into()
                } else {
                    String::new()
                };
                let _ = tx.send(Event::Link(i, LinkState::Online { agent: if h.kind.is_empty() { "full".into() } else { h.kind.clone() }, note }));
            }
            let _ = tx.send(Event::Msg(i, msg));
        }
    }
    let status = child.wait().ok().and_then(|s| s.code()).unwrap_or(-1);
    let (err, no_monitor) = stderr.and_then(|h| h.join().ok()).unwrap_or_default();
    let all = err.join("\n").to_lowercase();

    if !basic && !hello && status != 255 && (no_monitor || status == 127) {
        return Outcome::NoMonitor;
    }
    let last = err.iter().rev().find(|l| !l.trim().is_empty()).cloned().unwrap_or_default();
    let why = if status == 255 {
        if all.contains("timed out") || all.contains("no route") || all.contains("unreachable") {
            "not answering (asleep, offline or off the tailnet)".to_string()
        } else if all.contains("permission denied") {
            "SSH refused this machine's key".to_string()
        } else if all.contains("refused") {
            "SSH is not running there".to_string()
        } else if last.is_empty() {
            "the connection failed".to_string()
        } else {
            last
        }
    } else if hello {
        "the connection dropped".to_string()
    } else if last.is_empty() {
        format!("the agent stopped (exit {status})")
    } else {
        last
    };
    Outcome::Ended(why)
}

// --- a phone ------------------------------------------------------------------------

const ANDROID_AGENT: &str = include_str!("agent/android.sh");

fn android_link(i: usize, dev: Device, tx: Sender<Event>, ctl: Arc<Ctl>) {
    let mut backoff = 2u64;
    loop {
        let _ = tx.send(Event::Link(i, LinkState::Connecting));
        let started = Instant::now();
        let why = android_once(i, &dev, &tx, &ctl);
        if let Ok(mut l) = ctl.cmds.lock() {
            *l = None;
        }
        ctl.pid.store(0, Ordering::Relaxed);
        let _ = tx.send(Event::Link(i, LinkState::Lost(why)));
        if started.elapsed() > Duration::from_secs(60) {
            backoff = 2;
        }
        let until = Instant::now() + Duration::from_secs(backoff);
        while Instant::now() < until {
            if ctl.retry_now.swap(false, Ordering::Relaxed) {
                break;
            }
            std::thread::sleep(Duration::from_millis(200));
        }
        backoff = (backoff * 2).min(30);
    }
}

/// One connection to a phone: the agent goes over first (exactly its bytes,
/// read by `head -c`), then stdin stays open for "facts", "kill", "state"
/// and "act" requests.
fn android_once(i: usize, dev: &Device, tx: &Sender<Event>, ctl: &Arc<Ctl>) -> String {
    let name: String = dev.name.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_').collect();
    let remote = format!(
        "mkdir -p ~/.cache/matrix-monitor && head -c {} > ~/.cache/matrix-monitor/android-agent.sh && exec bash ~/.cache/matrix-monitor/android-agent.sh {name}",
        ANDROID_AGENT.len()
    );
    let mut c = ssh_base(dev);
    c.arg(remote).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
    let mut child = match c.spawn() {
        Ok(c) => c,
        Err(e) => return format!("cannot start ssh: {e}"),
    };
    ctl.pid.store(child.id(), Ordering::Relaxed);
    let stdin = Arc::new(Mutex::new(child.stdin.take()));
    if let Ok(mut s) = stdin.lock() {
        if let Some(s) = s.as_mut() {
            let _ = s.write_all(ANDROID_AGENT.as_bytes());
            let _ = s.flush();
        }
    }
    let phone = Arc::new(Mutex::new(crate::android::Android::new(&dev.name)));

    // Health and shield: a fresh round of facts first, then the answer.
    let (ctx, crx) = channel::<Cmd>();
    {
        let (phone, stdin, tx) = (phone.clone(), stdin.clone(), tx.clone());
        std::thread::spawn(move || {
            while let Ok(cmd) = crx.recv() {
                let asked = crate::util::now();
                // A kill is done by the phone's agent, which answers itself.
                if let Some(rest) = cmd.cmd.strip_prefix("kill ") {
                    if let Ok(mut s) = stdin.lock() {
                        if let Some(s) = s.as_mut() {
                            let _ = writeln!(s, "kill {} {rest}", cmd.id);
                            let _ = s.flush();
                        }
                    }
                    continue;
                }
                // A command of the Commands tab: its lines go to the phone,
                // whose agent runs them as root and answers itself.
                if let Some(name) = cmd.cmd.strip_prefix("act ") {
                    match crate::actions::android(name) {
                        Some(def) => {
                            if let Ok(mut s) = stdin.lock() {
                                if let Some(s) = s.as_mut() {
                                    let _ = writeln!(s, "act {} {} {}", cmd.id, def.id, crate::actions::b64(def.run.as_bytes()));
                                    let _ = s.flush();
                                }
                            }
                        }
                        None => {
                            let err = format!("a phone has no command `{name}`");
                            let _ = tx.send(Event::Msg(i, Msg::Reply(proto::Reply { id: cmd.id, cmd: cmd.cmd.clone(), ok: false, data: serde_json::Value::Null, err, secs: 0.0 })));
                        }
                    }
                    continue;
                }
                // Where its switches are, said again now.
                if cmd.cmd == "actions" {
                    if let Ok(mut s) = stdin.lock() {
                        if let Some(s) = s.as_mut() {
                            let _ = s.write_all(b"state\n");
                            let _ = s.flush();
                        }
                    }
                    let until = Instant::now() + Duration::from_secs(15);
                    while Instant::now() < until && phone.lock().map(|p| p.switches_at() < asked).unwrap_or(false) {
                        std::thread::sleep(Duration::from_millis(200));
                    }
                }
                if matches!(cmd.cmd.as_str(), "health" | "shield") {
                    if let Ok(mut s) = stdin.lock() {
                        if let Some(s) = s.as_mut() {
                            let _ = s.write_all(b"facts\n");
                            let _ = s.flush();
                        }
                    }
                    // Fresh facts and a round of processes, sockets and
                    // services newer than the question, so the answer is
                    // about the phone as it is now.
                    let until = Instant::now() + Duration::from_secs(15);
                    while Instant::now() < until && phone.lock().map(|p| p.facts_at() < asked || p.slow_at() < asked).unwrap_or(false) {
                        std::thread::sleep(Duration::from_millis(200));
                    }
                }
                let reply = phone.lock().map(|p| p.reply(cmd.id, &cmd.cmd)).ok();
                if let Some(r) = reply {
                    let _ = tx.send(Event::Msg(i, Msg::Reply(r)));
                }
            }
        });
    }

    let stderr = child.stderr.take().map(|err| {
        std::thread::spawn(move || {
            let mut last: Vec<String> = Vec::new();
            for line in lines_of(err) {
                last.push(line);
                if last.len() > 20 {
                    last.remove(0);
                }
            }
            last
        })
    });

    let mut hello = false;
    if let Some(out) = child.stdout.take() {
        for line in lines_of(out) {
            let Some(msg) = proto::parse(&line) else { continue };
            match msg {
                Msg::Raw(raw) => {
                    let msgs = phone.lock().map(|mut p| p.feed(&raw.part, &raw.text)).unwrap_or_default();
                    for m in msgs {
                        let _ = tx.send(Event::Msg(i, m));
                    }
                }
                Msg::Hello(h) => {
                    hello = true;
                    if let Ok(mut l) = ctl.cmds.lock() {
                        *l = Some(ctx.clone());
                    }
                    let _ = tx.send(Event::Link(i, LinkState::Online { agent: "android".into(), note: String::new() }));
                    let _ = tx.send(Event::Msg(i, Msg::Hello(h)));
                }
                // What a command printed, made into what the screen shows.
                Msg::Reply(r) if r.cmd.starts_with("act ") => {
                    let _ = tx.send(Event::Msg(i, Msg::Reply(crate::actions::finish_android(r))));
                }
                other => {
                    let _ = tx.send(Event::Msg(i, other));
                }
            }
        }
    }
    if let Ok(mut s) = stdin.lock() {
        *s = None;
    }
    let status = child.wait().ok().and_then(|s| s.code()).unwrap_or(-1);
    let err = stderr.and_then(|h| h.join().ok()).unwrap_or_default();
    let all = err.join("\n").to_lowercase();
    let last = err.iter().rev().find(|l| !l.trim().is_empty()).cloned().unwrap_or_default();
    if status == 255 {
        if all.contains("timed out") || all.contains("no route") || all.contains("unreachable") {
            "not answering (asleep, offline or off the tailnet)".to_string()
        } else if all.contains("permission denied") {
            "SSH refused this machine's key".to_string()
        } else if last.is_empty() {
            "the connection failed".to_string()
        } else {
            last
        }
    } else if hello {
        "the connection dropped".to_string()
    } else if last.is_empty() {
        format!("the Android agent stopped (exit {status})")
    } else {
        last
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_letter_cut_in_half_does_not_end_the_link() {
        // "şiir" with its ş cut off, as a log read from an offset sends it.
        let sent: &[u8] = b"{\"t\":\"raw\",\"text\":\"\x9fiir\"}\nnext\r\nlast";
        let lines: Vec<String> = super::lines_of(sent).collect();
        assert_eq!(lines.len(), 3);
        assert!(lines[0].ends_with("iir\"}") && crate::proto::parse(&lines[0]).is_some(), "{lines:?}");
        assert_eq!((lines[1].as_str(), lines[2].as_str()), ("next", "last"));
    }
}
