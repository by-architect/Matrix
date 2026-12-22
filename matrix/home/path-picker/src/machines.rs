// machines — every machine of yours as a place to browse: this one, and the
// others over SSH (the server, the phone, …), as listed in the vault.
//
// How it works:
//   1. Another machine's whole disk is mounted here with sshfs, its "/" at
//      $XDG_RUNTIME_DIR/matrix-path-picker/machines/<name>. Everything the
//      picker does (lists, previews, copies, the paths handed to the app)
//      then works there as it does here. A machine opens in its home; going
//      up reaches its "/".
//   2. The mount is made the first time the machine is opened, and stays
//      when the picker closes: a path picked there must still open in the
//      app, and the next dialog finds it ready. At the next start, the
//      mount of a machine that went away is let go, so nothing waits on it.
//   3. Whether a machine answers comes from ssh-link (/run/matrix-ssh/<name>)
//      when it runs here, else from a connection to its SSH port.
//   4. A phone is reached the fastest way it is connected, and through adb
//      whenever adb reaches it: adb on the USB cable first, else adb over
//      the network (its adbPort, `adb connect`), else SSH. adb's own
//      transfer is the fastest way files go to and from a phone (copies use
//      it, ops.rs), and adb's user may read the phone's shared storage and
//      SD card, which the SSH login may not; over the cable, SSH would go
//      through adb anyway. Its files are then mounted with adbfs and its
//      commands (searches, its devices) run with `adb shell`. When adbfs
//      will not mount on the cable, SSH goes through the cable instead
//      (adb forwards a local port to the phone's SSH server, checking its
//      usual host key). Seraph names the phone after its host (Android's
//      device name), which is how it is told apart.
//   5. A machine opens in its home. Nix says where; for a phone it does
//      not, so the phone is asked when it opens: its shared storage when the
//      login may read it, else the login's own home.
//   6. Paths are shown as "mjolnir:~/Music": the machine, then the path on
//      it, ~ being the folder it opens in.

use std::net::{TcpStream, ToSocketAddrs};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{OnceLock, RwLock};
use std::time::{Duration, Instant};

use crate::config::Config;
use crate::util::{have, normalize};

#[derive(Clone, Debug)]
pub struct Machine {
    pub name: String,
    pub description: String,
    pub user: String,
    pub address: String,
    pub port: u16,
    /// The folder it opens in, on itself: the user's home, the phone's
    /// shared storage. Until a machine Nix gave none of is asked, its "/".
    pub home: PathBuf,
    /// Nix gave no home: it is asked when the machine opens.
    pub ask_home: bool,
    pub android: bool,
    /// The port a phone listens for adb on over the network (0: none).
    pub adb_port: u16,
    /// On the open internet (osiris): shown last.
    pub public: bool,
    /// The machine the picker runs on.
    pub local: bool,
    /// Where its "/" is here: "/" for this machine, the mount point for the
    /// others.
    pub root: PathBuf,
}

impl Machine {
    /// A path on that machine ("/etc"), as the path to it here.
    pub fn here(&self, there: &Path) -> PathBuf {
        if self.local {
            return there.to_path_buf();
        }
        let rel = there.strip_prefix("/").unwrap_or(there);
        if rel.as_os_str().is_empty() { self.root.clone() } else { self.root.join(rel) }
    }

    /// A path here, as the path on that machine; None when it is not on it.
    pub fn there(&self, here: &Path) -> Option<PathBuf> {
        if self.local {
            return Some(here.to_path_buf());
        }
        let rel = here.strip_prefix(&self.root).ok()?;
        Some(Path::new("/").join(rel))
    }

    pub fn home_here(&self) -> PathBuf {
        self.here(&self.home)
    }

    /// "user@address": what ssh logs in to over the network.
    pub fn login(&self) -> String {
        format!("{}@{}", self.user, self.address)
    }

    /// The name known_hosts files this machine's host key under.
    pub fn host_key_alias(&self) -> String {
        if self.port == 22 { self.address.clone() } else { format!("[{}]:{}", self.address, self.port) }
    }
}

/// How a machine is reached: SSH over the network, SSH through the USB
/// cable (a port here that adb forwards to the phone's SSH server), or adb
/// (on the cable or over the network) for a phone.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Route {
    Network,
    Usb { serial: String, port: u16 },
    Adb { serial: String, usb: bool },
}

impl Route {
    /// Through the USB cable?
    pub fn cable(&self) -> bool {
        matches!(self, Route::Usb { .. } | Route::Adb { usb: true, .. })
    }

    /// How fast it is, to tell whether another way is better: adb on the
    /// cable, SSH on the cable, adb over the network, SSH.
    pub fn rank(&self) -> u8 {
        match self {
            Route::Adb { usb: true, .. } => 4,
            Route::Usb { .. } => 3,
            Route::Adb { usb: false, .. } => 2,
            Route::Network => 1,
        }
    }

    /// The command that runs a shell command on `m` this way; the command
    /// itself goes last, as one argument.
    pub fn runner(&self, m: &Machine) -> Vec<String> {
        match self {
            Route::Adb { serial, .. } => vec!["adb".into(), "-s".into(), serial.clone(), "shell".into()],
            _ => {
                let mut v = vec!["ssh".to_string()];
                v.extend(self.ssh_args(m));
                v.push("--".into());
                v
            }
        }
    }

    /// ssh's arguments to reach `m` this way, ending in the login: for
    /// `ssh <these> -- <command>`.
    pub fn ssh_args(&self, m: &Machine) -> Vec<String> {
        let mut a: Vec<String> = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5"].map(String::from).to_vec();
        match self {
            Route::Network | Route::Adb { .. } => a.extend(["-p".to_string(), m.port.to_string(), m.login()]),
            Route::Usb { port, .. } => a.extend([
                "-o".to_string(),
                format!("HostKeyAlias={}", m.host_key_alias()),
                "-o".into(),
                "ControlMaster=no".into(),
                "-o".into(),
                "ControlPath=none".into(),
                "-p".into(),
                port.to_string(),
                format!("{}@127.0.0.1", m.user),
            ]),
        }
        a
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum Link {
    /// The machine the picker runs on.
    Here,
    /// Not asked yet.
    Unknown,
    /// Answers; not opened yet.
    Up,
    /// Does not answer (off, or away from the network).
    Down,
    Connecting,
    /// Mounted here; `usb` when through the cable, `adb` when through adb.
    Open { usb: bool, adb: bool },
    /// The last try failed, and why.
    Failed(String),
}

impl Link {
    pub fn is_open(&self) -> bool {
        matches!(self, Link::Here | Link::Open { .. })
    }

    /// What the Machines panel says about it.
    pub fn word(&self) -> &'static str {
        match self {
            Link::Here => "here",
            Link::Unknown => "",
            Link::Up => "",
            Link::Down => "off",
            Link::Connecting => "…",
            Link::Open { usb: true, .. } => "usb",
            Link::Open { usb: false, adb: true } => "adb",
            Link::Open { usb: false, adb: false } => "",
            Link::Failed(_) => "failed",
        }
    }
}

// ------------------------------------------------------------- the list

/// Where the picker mounts things: machines/ and devices/ below it.
pub fn mount_dir() -> PathBuf {
    let base = std::env::var_os("XDG_RUNTIME_DIR")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute() && p.is_dir())
        .unwrap_or_else(|| std::env::temp_dir().join(format!("matrix-path-picker-{}", unsafe { libc::getuid() })));
    base.join("matrix-path-picker")
}

fn hostname() -> String {
    std::fs::read_to_string("/proc/sys/kernel/hostname")
        .map(|s| s.trim().to_string())
        .unwrap_or_default()
}

/// The machines from the config: this one first, the public ones last.
/// With none in the config (a run by hand), just this one.
pub fn load(cfg: &Config) -> Vec<Machine> {
    load_in(cfg, &mount_dir().join("machines"))
}

fn load_in(cfg: &Config, dir: &Path) -> Vec<Machine> {
    let this = if cfg.this_machine.is_empty() { hostname() } else { cfg.this_machine.clone() };
    let mut out: Vec<Machine> = Vec::new();
    for c in cfg.machines.iter().filter(|c| !c.name.is_empty() && !c.name.contains('/')) {
        let local = c.name == this;
        out.push(Machine {
            name: c.name.clone(),
            description: c.description.clone(),
            user: c.user.clone(),
            address: c.address.clone(),
            port: if c.port == 0 { 22 } else { c.port },
            home: if local {
                crate::util::home().to_path_buf()
            } else if c.home.is_empty() {
                PathBuf::from("/")
            } else {
                PathBuf::from(&c.home)
            },
            ask_home: !local && (c.home.is_empty() || c.android),
            android: c.android,
            adb_port: if c.android { c.adb_port } else { 0 },
            public: c.public,
            local,
            root: if local { PathBuf::from("/") } else { dir.join(&c.name) },
        });
    }
    if !out.iter().any(|m| m.local) {
        out.insert(
            0,
            Machine {
                name: if this.is_empty() { "here".into() } else { this },
                description: String::new(),
                user: crate::util::user_name(unsafe { libc::getuid() }),
                address: "127.0.0.1".into(),
                port: 22,
                home: crate::util::home().to_path_buf(),
                ask_home: false,
                android: false,
                adb_port: 0,
                public: false,
                local: true,
                root: PathBuf::from("/"),
            },
        );
    }
    // Stable: Nix's order stays within each group.
    out.sort_by_key(|m| (!m.local, m.public));
    out
}

/// Which machine a path here is on.
pub fn which(list: &[Machine], p: &Path) -> usize {
    list.iter()
        .position(|m| !m.local && p.starts_with(&m.root))
        .or_else(|| list.iter().position(|m| m.local))
        .unwrap_or(0)
}

// ------------------------------------------------------------- showing paths

struct Shown {
    name: String,
    root: PathBuf,
    home: PathBuf,
}

static REGISTRY: OnceLock<RwLock<Vec<Shown>>> = OnceLock::new();

/// Tells `show` (and so every path on screen) where the machines are.
pub fn register(list: &[Machine]) {
    let shown = list
        .iter()
        .filter(|m| !m.local)
        .map(|m| Shown { name: m.name.clone(), root: m.root.clone(), home: m.home_here() })
        .collect();
    *REGISTRY.get_or_init(Default::default).write().unwrap() = shown;
}

/// "mjolnir:~/Music" for a path on another machine; None for this one's.
pub fn show(p: &Path) -> Option<String> {
    let reg = REGISTRY.get()?.read().ok()?;
    let s = reg.iter().find(|s| p.starts_with(&s.root))?;
    if p == s.home {
        return Some(format!("{}:~", s.name));
    }
    if let Ok(h) = p.strip_prefix(&s.home)
        && s.home != s.root
    {
        return Some(format!("{}:~/{}", s.name, h.display()));
    }
    let rest = p.strip_prefix(&s.root).ok()?;
    Some(format!("{}:/{}", s.name, rest.display()))
}

// ------------------------------------------------------------- places

/// A place as remembered: "/path" here, "name:/path" on another machine.
pub fn place_of(list: &[Machine], p: &Path) -> String {
    match list.iter().find(|m| !m.local && p.starts_with(&m.root)) {
        Some(m) => format!("{}:{}", m.name, m.there(p).unwrap_or_default().display()),
        None => p.display().to_string(),
    }
}

/// Where a remembered place is: its machine, and the path here. "name:~/x"
/// is below that machine's home; a plain "~/x" below this one's.
pub fn resolve(list: &[Machine], place: &str) -> Option<(usize, PathBuf)> {
    if let Some((name, rest)) = place.split_once(':')
        && !name.is_empty()
        && !name.contains('/')
        && (rest.starts_with('/') || rest == "~" || rest.starts_with("~/"))
    {
        let i = list.iter().position(|m| m.name == name)?;
        let m = &list[i];
        let there = if rest == "~" {
            m.home.clone()
        } else if let Some(r) = rest.strip_prefix("~/") {
            m.home.join(r)
        } else {
            PathBuf::from(rest)
        };
        return Some((i, normalize(&m.here(&normalize(&there)))));
    }
    if !(place.starts_with('/') || place == "~" || place.starts_with("~/")) {
        return None;
    }
    let local = list.iter().position(|m| m.local)?;
    Some((local, normalize(&crate::util::expand(place, crate::util::home()))))
}

// ------------------------------------------------------------- answering

/// Does `m` answer? ssh-link's word when it runs here (it looks every few
/// seconds), else a connection to its SSH port.
pub fn probe(m: &Machine) -> Link {
    if m.local {
        return Link::Here;
    }
    if let Ok(text) = std::fs::read_to_string(Path::new("/run/matrix-ssh").join(&m.name))
        && let Ok(v) = serde_json::from_str::<serde_json::Value>(&text)
        && let Some(state) = v.get("state").and_then(|s| s.as_str())
    {
        return if state == "up" { Link::Up } else { Link::Down };
    }
    let addr = format!("{}:{}", m.address, m.port);
    match addr.to_socket_addrs().ok().and_then(|mut a| a.next()) {
        Some(sa) if TcpStream::connect_timeout(&sa, Duration::from_millis(1500)).is_ok() => Link::Up,
        _ => Link::Down,
    }
}

/// Is something mounted at `point`?
pub fn mounted_at(point: &Path) -> bool {
    let text = std::fs::read_to_string("/proc/self/mountinfo").unwrap_or_default();
    text.lines().any(|l| {
        let f: Vec<&str> = l.split(' ').collect();
        f.len() > 4 && Path::new(&crate::mounts::unescape(f[4])) == point
    })
}

/// Lists `dir`, giving up after `limit`: a mount whose machine went away
/// can hold a call for a long time. The thread asking is left behind then.
pub fn answers(dir: &Path, limit: Duration) -> bool {
    let dir = dir.to_path_buf();
    let (tx, rx) = crossbeam_channel::bounded(1);
    std::thread::Builder::new()
        .name("answers".into())
        .spawn(move || {
            let _ = tx.send(std::fs::read_dir(&dir).is_ok());
        })
        .ok();
    rx.recv_timeout(limit).unwrap_or(false)
}

/// The file next to a machine's mount that says how it was mounted, so the
/// next picker knows (and can take the cable's port forward down again).
fn route_file(m: &Machine) -> PathBuf {
    let dir = m.root.parent().map(Path::to_path_buf).unwrap_or_else(mount_dir);
    dir.join(format!(".{}.route", m.name))
}

pub fn read_route(m: &Machine) -> Option<Route> {
    let text = std::fs::read_to_string(route_file(m)).ok()?;
    let f: Vec<&str> = text.split_whitespace().collect();
    match f.as_slice() {
        ["usb", serial, port] => Some(Route::Usb { serial: serial.to_string(), port: port.parse().ok()? }),
        ["adb", serial, how] => Some(Route::Adb { serial: serial.to_string(), usb: *how == "usb" }),
        ["network"] => Some(Route::Network),
        _ => None,
    }
}

fn write_route(m: &Machine, r: &Route) {
    let text = match r {
        Route::Network => "network\n".to_string(),
        Route::Usb { serial, port } => format!("usb {serial} {port}\n"),
        Route::Adb { serial, usb } => format!("adb {serial} {}\n", if *usb { "usb" } else { "net" }),
    };
    let _ = std::fs::write(route_file(m), text);
}

/// How a machine that is already mounted is reached; None when it is not
/// mounted.
pub fn current(m: &Machine) -> Option<Route> {
    if m.local {
        return Some(Route::Network);
    }
    if !mounted_at(&m.root) {
        return None;
    }
    Some(read_route(m).unwrap_or(Route::Network))
}

// ------------------------------------------------------------- the cable

/// The phone `m`, when it is plugged in here with USB debugging on: its adb
/// serial. Seraph sets Android's device name to the phone's host name.
pub fn usb_serial(m: &Machine) -> Option<String> {
    if !m.android || !have("adb") {
        return None;
    }
    let mut cmd = Command::new("adb");
    cmd.args(["devices", "-l"]);
    let out = crate::util::run(&mut cmd, Duration::from_secs(8), 1 << 16).ok()?;
    for d in crate::devices::parse_adb(&String::from_utf8_lossy(&out.stdout)) {
        if d.usb && d.ready && adb_device_name(&d.serial).is_some_and(|n| n.eq_ignore_ascii_case(&m.name)) {
            return Some(d.serial);
        }
    }
    None
}

/// Android's device name of the phone with this adb serial.
pub fn adb_device_name(serial: &str) -> Option<String> {
    let mut cmd = Command::new("adb");
    cmd.args(["-s", serial, "shell", "settings", "get", "global", "device_name"]);
    let out = crate::util::run(&mut cmd, Duration::from_secs(5), 4096).ok()?;
    let name = String::from_utf8_lossy(&out.stdout).trim().to_string();
    (!name.is_empty() && name != "null").then_some(name)
}

/// A port here that adb forwards to `m`'s SSH server.
fn forward(serial: &str, m: &Machine) -> Result<u16, String> {
    let mut cmd = Command::new("adb");
    cmd.args(["-s", serial, "forward", "tcp:0"]).arg(format!("tcp:{}", m.port));
    let out = crate::util::run(&mut cmd, Duration::from_secs(8), 4096).map_err(|e| format!("adb: {e}"))?;
    String::from_utf8_lossy(&out.stdout)
        .trim()
        .parse()
        .map_err(|_| "adb could not forward a port to the phone".to_string())
}

fn unforward(serial: &str, port: u16) {
    if have("adb") {
        let mut cmd = Command::new("adb");
        cmd.args(["-s", serial, "forward", "--remove"]).arg(format!("tcp:{port}"));
        let _ = crate::util::run(&mut cmd, Duration::from_secs(5), 4096);
    }
}

// ------------------------------------------------------------- mounting

/// Runs a mount command and waits for it (they go to the background once
/// the mount is up). Its errors go to a file, not a pipe: the ssh it starts
/// keeps whatever it was given open for as long as the mount lives.
pub fn run_mount(mut cmd: Command, limit: Duration) -> Result<(), String> {
    let errs = mount_dir().join(format!(".mount-{}-{}.err", std::process::id(), crate::util::now_secs()));
    let _ = std::fs::create_dir_all(mount_dir());
    let file = std::fs::File::create(&errs).map_err(|e| e.to_string())?;
    cmd.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::from(file));
    let mut child = cmd.spawn().map_err(|e| e.to_string())?;
    let start = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(s)) => break Some(s),
            Ok(None) if start.elapsed() < limit => std::thread::sleep(Duration::from_millis(40)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
        }
    };
    let text = std::fs::read_to_string(&errs).unwrap_or_default();
    let _ = std::fs::remove_file(&errs);
    match status {
        Some(s) if s.success() => Ok(()),
        Some(_) => Err(text
            .lines()
            .map(str::trim)
            .rfind(|l| !l.is_empty())
            .map(String::from)
            .unwrap_or_else(|| "it would not mount".into())),
        None => Err("it took too long to answer".into()),
    }
}

/// Lets go of a FUSE mount at once, even while something has it open.
pub fn unmount(point: &Path) {
    for tool in ["fusermount3", "fusermount"] {
        let ok = Command::new(tool)
            .args(["-u", "-z"])
            .arg(point)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success());
        if ok || !mounted_at(point) {
            return;
        }
    }
}

fn sshfs(m: &Machine, route: &Route) -> Result<(), String> {
    if !have("sshfs") {
        return Err("sshfs is not installed".into());
    }
    std::fs::create_dir_all(&m.root).map_err(|e| format!("{}: {e}", m.root.display()))?;
    let (login, port) = match route {
        Route::Network | Route::Adb { .. } => (m.login(), m.port),
        Route::Usb { port, .. } => (format!("{}@127.0.0.1", m.user), *port),
    };
    let mut opts: Vec<String> = [
        // A short drop (Wi-Fi, sleep) reconnects by itself; a dead link is
        // noticed in about 10 seconds, and a machine that is off fails in 5.
        "reconnect",
        "ServerAliveInterval=5",
        "ServerAliveCountMax=2",
        "ConnectTimeout=5",
        // Never wait on a question nobody sees.
        "BatchMode=yes",
        // Its absolute links point into its own disk, not into this one.
        "transform_symlinks",
        // Its user's files are this user's here.
        "idmap=user",
    ]
    .map(String::from)
    .to_vec();
    if let Route::Usb { .. } = route {
        opts.push(format!("HostKeyAlias={}", m.host_key_alias()));
        opts.push("ControlMaster=no".into());
        opts.push("ControlPath=none".into());
    }
    let mut cmd = Command::new("sshfs");
    cmd.arg(format!("{login}:/")).arg(&m.root).arg("-p").arg(port.to_string()).arg("-o").arg(opts.join(","));
    run_mount(cmd, Duration::from_secs(25))
}

/// adbfs: the phone with this adb serial, its "/" at `m`'s mount. The
/// mount is named "adb:<serial>", so a copy finds the phone (adb.rs).
fn adbfs(m: &Machine, serial: &str) -> Result<(), String> {
    if !have("adbfs") {
        return Err("adbfs is not installed".into());
    }
    std::fs::create_dir_all(&m.root).map_err(|e| format!("{}: {e}", m.root.display()))?;
    let mut cmd = Command::new("adbfs");
    // subtype too: naming the mount alone drops the default "fuse.adbfs".
    cmd.env("ANDROID_SERIAL", serial).arg("-o").arg(format!("fsname=adb:{serial},subtype=adbfs")).arg(&m.root);
    run_mount(cmd, Duration::from_secs(25))?;
    if !answers(&m.root, Duration::from_secs(10)) {
        unmount(&m.root);
        return Err("adb mounted it, but it does not answer".into());
    }
    Ok(())
}

/// The phone `m` as adb has it over the network already (`adb connect`
/// done before, by any name): its serial.
fn adb_known_over_network(m: &Machine) -> Option<String> {
    if !m.android || !have("adb") {
        return None;
    }
    crate::adb::devices()
        .into_iter()
        .filter(|(serial, state)| state == "device" && serial.contains(':'))
        .map(|(serial, _)| serial)
        .find(|serial| adb_device_name(serial).is_some_and(|n| n.eq_ignore_ascii_case(&m.name)))
}

/// The phone `m` over the network through adb, when it answers there: the
/// serial adb knows it by. One adb is connected to already is used;
/// else `adb connect <address>:<adbPort>`.
pub fn adb_over_network(m: &Machine) -> Option<String> {
    if let Some(serial) = adb_known_over_network(m) {
        return Some(serial);
    }
    if !m.android || m.adb_port == 0 || !have("adb") {
        return None;
    }
    // A closed port says so at once; a phone that is away takes this long.
    let addr = format!("{}:{}", m.address, m.adb_port);
    let sa = addr.to_socket_addrs().ok()?.next()?;
    TcpStream::connect_timeout(&sa, Duration::from_millis(1500)).ok()?;
    let mut cmd = Command::new("adb");
    cmd.arg("connect").arg(&addr);
    crate::util::run(&mut cmd, Duration::from_secs(10), 4096).ok()?;
    (crate::adb::state(&addr).as_deref() == Some("device") && adb_device_name(&addr).is_some_and(|n| n.eq_ignore_ascii_case(&m.name)))
        .then_some(addr)
}

/// The fastest way `m` can be reached right now, as a rank (Route::rank):
/// for a phone, whether adb has it on the cable, or over the network
/// already (asked often, so no `adb connect` here).
pub fn best_rank(m: &Machine) -> u8 {
    if !m.android {
        return 1;
    }
    if usb_serial(m).is_some() {
        4
    } else if adb_known_over_network(m).is_some() {
        2
    } else {
        1
    }
}

/// Is `m`, mounted this way, still there? For adb, adb is asked: adbfs
/// lists a phone that went away as empty folders.
pub fn still_there(m: &Machine, route: &Route, limit: Duration) -> bool {
    match route {
        Route::Adb { serial, .. } => crate::adb::state(serial).as_deref() == Some("device") && answers(&m.root, limit),
        _ => answers(&m.root, limit),
    }
}

/// Opens `m` here, the fastest way it is connected (see the top), unless
/// it is mounted and answering already. Returns how it is reached.
pub fn connect(m: &Machine) -> Result<Route, String> {
    if m.local {
        return Ok(Route::Network);
    }
    if mounted_at(&m.root) {
        let route = read_route(m).unwrap_or(Route::Network);
        // A faster way came up since it was mounted: taken, unless a copy
        // is using the mount.
        let faster = m.android && best_rank(m) > route.rank() && !crate::jobs::uses(&m.root);
        if !faster && still_there(m, &route, Duration::from_secs(8)) {
            return Ok(route);
        }
        disconnect(m);
    }
    let mut why: Vec<String> = Vec::new();
    if m.android
        && let Some(serial) = usb_serial(m)
    {
        match adbfs(m, &serial) {
            Ok(()) => {
                let route = Route::Adb { serial, usb: true };
                write_route(m, &route);
                return Ok(route);
            }
            Err(e) => why.push(format!("adb on the cable: {e}")),
        }
        // adbfs would not: SSH, through the cable all the same.
        if let Ok(port) = forward(&serial, m) {
            let route = Route::Usb { serial: serial.clone(), port };
            if sshfs(m, &route).is_ok() && answers(&m.root, Duration::from_secs(10)) {
                write_route(m, &route);
                return Ok(route);
            }
            unmount(&m.root);
            unforward(&serial, port);
        }
    }
    if let Some(serial) = adb_over_network(m) {
        match adbfs(m, &serial) {
            Ok(()) => {
                let route = Route::Adb { serial, usb: false };
                write_route(m, &route);
                return Ok(route);
            }
            Err(e) => why.push(format!("adb over the network: {e}")),
        }
    }
    if probe(m) == Link::Down {
        let mut e = format!("{} does not answer (off, or away from the network)", m.name);
        if !why.is_empty() {
            e.push_str(&format!("; {}", why.join("; ")));
        }
        return Err(e);
    }
    sshfs(m, &Route::Network).map_err(|e| format!("{}: {e}", m.name))?;
    if !answers(&m.root, Duration::from_secs(10)) {
        unmount(&m.root);
        return Err(format!("{} was mounted but does not answer", m.name));
    }
    write_route(m, &Route::Network);
    Ok(Route::Network)
}

/// Where `m` opens, asked of it: a phone's shared storage when its login may
/// read it (adb's may; over SSH it may not, depending on how the phone runs
/// its SSH server), else the login's home.
pub fn find_home(m: &Machine, route: &Route) -> Option<PathBuf> {
    let script = if m.android {
        r#"if ls /storage/emulated/0 >/dev/null 2>&1; then echo /storage/emulated/0; else printf '%s\n' "$HOME"; fi"#
    } else {
        r#"printf '%s\n' "$HOME""#
    };
    let run = route.runner(m);
    let mut cmd = Command::new(&run[0]);
    cmd.args(&run[1..]).arg(script);
    let out = crate::util::run(&mut cmd, Duration::from_secs(10), 4096).ok()?;
    let home = String::from_utf8_lossy(&out.stdout).lines().next()?.trim().to_string();
    home.starts_with('/').then(|| PathBuf::from(home))
}

/// Lets go of `m`'s mount, and of the cable's port forward when it had one
/// (adb over the network stays connected: anyone may be using it).
pub fn disconnect(m: &Machine) {
    if m.local {
        return;
    }
    unmount(&m.root);
    if let Some(Route::Usb { serial, port }) = read_route(m) {
        unforward(&serial, port);
    }
    let _ = std::fs::remove_file(route_file(m));
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::MachineConfig;

    fn cfg() -> Config {
        let m = |name: &str, user: &str, home: &str, android: bool, public: bool| MachineConfig {
            name: name.into(),
            description: String::new(),
            user: user.into(),
            address: "100.1.1.1".into(),
            port: 2422,
            home: home.into(),
            android,
            adb_port: 5555,
            public,
        };
        Config {
            machines: vec![
                m("osiris", "thadeus", "/home/thadeus", false, true),
                m("logos", "casey", "/storage/emulated/0", true, false),
                m("here", "sam", "/home/sam", false, false),
                m("mjolnir", "riley", "/home/riley", false, false),
            ],
            this_machine: "here".into(),
            ..Config::default()
        }
    }

    #[test]
    fn order_and_paths() {
        let list = load_in(&cfg(), Path::new("/run/u/mpp/machines"));
        let names: Vec<&str> = list.iter().map(|m| m.name.as_str()).collect();
        // This machine first, the public one last, Nix's order between.
        assert_eq!(names, ["here", "logos", "mjolnir", "osiris"]);
        let mj = &list[2];
        assert_eq!(mj.root, PathBuf::from("/run/u/mpp/machines/mjolnir"));
        assert_eq!(mj.here(Path::new("/etc/nixos")), PathBuf::from("/run/u/mpp/machines/mjolnir/etc/nixos"));
        assert_eq!(mj.here(Path::new("/")), mj.root);
        assert_eq!(mj.there(&mj.root.join("home/riley")), Some(PathBuf::from("/home/riley")));
        assert_eq!(mj.there(Path::new("/home/sam")), None);
        assert_eq!(which(&list, &mj.root.join("x")), 2);
        assert_eq!(which(&list, Path::new("/home/sam")), 0);
        assert_eq!(mj.host_key_alias(), "[100.1.1.1]:2422");
    }

    #[test]
    fn places_round_trip() {
        let list = load_in(&cfg(), Path::new("/run/u/mpp/machines"));
        let p = list[2].root.join("home/riley/Music");
        let place = place_of(&list, &p);
        assert_eq!(place, "mjolnir:/home/riley/Music");
        assert_eq!(resolve(&list, &place), Some((2, p)));
        assert_eq!(resolve(&list, "logos:~/DCIM").unwrap().1, list[1].root.join("storage/emulated/0/DCIM"));
        assert_eq!(resolve(&list, "/etc/hosts"), Some((0, PathBuf::from("/etc/hosts"))));
        assert_eq!(resolve(&list, "nowhere:/x"), None);
        assert_eq!(resolve(&list, "relative/path"), None);
    }

    #[test]
    fn showing() {
        let list = load_in(&cfg(), Path::new("/run/u/mpp/machines"));
        register(&list);
        let mj = &list[2];
        assert_eq!(show(&mj.root.join("home/riley")).as_deref(), Some("mjolnir:~"));
        assert_eq!(show(&mj.root.join("home/riley/Music")).as_deref(), Some("mjolnir:~/Music"));
        assert_eq!(show(&mj.root.join("etc")).as_deref(), Some("mjolnir:/etc"));
        assert_eq!(show(&mj.root).as_deref(), Some("mjolnir:/"));
        assert_eq!(show(Path::new("/home/sam/x")), None);
    }

    #[test]
    fn ssh_both_ways() {
        let list = load_in(&cfg(), Path::new("/run/u/mpp/machines"));
        let phone = &list[1];
        let net = Route::Network.ssh_args(phone);
        assert_eq!(&net[net.len() - 3..], ["-p", "2422", "casey@100.1.1.1"]);
        let usb = Route::Usb { serial: "abc".into(), port: 40001 }.ssh_args(phone);
        assert!(usb.contains(&"HostKeyAlias=[100.1.1.1]:2422".to_string()));
        assert_eq!(&usb[usb.len() - 3..], ["-p", "40001", "casey@127.0.0.1"]);
    }
}
