// proto — what an agent says, and what it is asked.
//
// One JSON object per line. The agent writes them to stdout (over SSH for
// every machine but this one) or straight into a channel (this machine);
// the screen reads them back. Commands go the other way, one per line on
// the agent's stdin.
//
// Every struct takes `#[serde(default)]`: a newer screen talking to an
// older agent (or the other way round) gets empty fields, never an error.
// A message whose "t" this build does not know is skipped — see `parse`.

use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Bumped when a message changes meaning, not when a field is added.
pub const PROTO: u32 = 1;

#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(tag = "t", rename_all = "snake_case")]
pub enum Msg {
    Hello(Hello),
    Sys(Sys),
    Procs(Procs),
    Net(Net),
    Units(Units),
    Ops(Ops),
    Tailscale(Tailscale),
    Syncthing(Syncthing),
    StItem(StItem),
    Sessions(Sessions),
    Docker(Docker),
    Places(Places),
    Downloads(Downloads),
    Rec(Rec),
    BacklogDone(BacklogDone),
    /// A security-update worker finished. Read this machine's shield again.
    SecurityUpdated,
    Reply(Reply),
    Note(Note),
    Raw(Raw),
}

/// The first thing an agent says: who it is and what it can do.
#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Hello {
    pub v: u32,
    pub host: String,
    pub agent: String,
    /// "full" (the matrix-monitor agent) or "basic" (the shell script the
    /// phone and not-yet-rebuilt machines get).
    pub kind: String,
    pub user: String,
    pub os: String,
    pub kernel: String,
    pub boot: f64,
    pub generation: String,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Sys {
    pub ts: f64,
    pub uptime: f64,
    pub load: Vec<f32>,
    pub ncpu: u32,
    pub cpu: Option<f32>,
    pub cores: Vec<f32>,
    pub mem_total: u64,
    pub mem_used: u64,
    pub swap_total: u64,
    pub swap_used: u64,
    pub disks: Vec<Disk>,
    pub io: Vec<DiskIo>,
    pub nets: Vec<Iface>,
    /// Hottest reading per component in Celsius. Keep the original CPU field for older agents.
    pub temp: Option<f32>,
    pub gpu_temp: Option<f32>,
    pub battery_temp: Option<f32>,
    pub battery: Option<Battery>,
    pub procs: u32,
    /// Tor and the VPN (matrix security shield tor / vpn), when the machine
    /// has them: how its traffic leaves.
    pub privacy: Option<Privacy>,
    /// The DNS servers it asks for names, the first one first: addresses, or
    /// a phone's private DNS server by its name.
    pub dns: Vec<String>,
}

/// How a machine's traffic reaches the internet: through Tor, a VPN, both
/// (in Tor's order) or neither. Empty fields: off.
#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Privacy {
    /// "on" while everything goes through Tor; empty when off.
    pub tor: String,
    /// "first" (Tor → VPN) or "last" (VPN → Tor).
    pub tor_order: String,
    /// The VPN connection that is up, by its name (a phone's, by its
    /// network card); empty when none.
    pub vpn: String,
    pub vpn_iface: String,
    /// "tor" when the VPN connects through Tor, else "direct".
    pub vpn_via: String,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Disk {
    pub mount: String,
    pub fs: String,
    pub total: u64,
    pub used: u64,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct DiskIo {
    pub dev: String,
    pub read_bps: f64,
    pub write_bps: f64,
    pub busy: f32,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Iface {
    pub name: String,
    /// wifi, ethernet, tailnet, vpn, virtual, mobile, other
    pub kind: String,
    pub rx: u64,
    pub tx: u64,
    pub rx_bps: f64,
    pub tx_bps: f64,
    /// Its addresses (IPv4 and IPv6).
    pub addrs: Vec<String>,
    /// The Wi-Fi it is on, by name.
    pub ssid: String,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Battery {
    pub pct: f32,
    pub status: String,
    pub ac: bool,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Procs {
    pub top: Vec<Proc>,
    pub jobs: Vec<Job>,
    /// Every process, busiest first: sent while the screen shows this
    /// machine's processes (it asks with "procs"), empty otherwise. A phone's
    /// always has it: its whole list comes over anyway.
    pub all: Vec<Proc>,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Proc {
    pub pid: u32,
    pub user: String,
    pub name: String,
    pub cmd: String,
    pub cpu: f32,
    pub rss: u64,
    pub age: f64,
    /// The service it runs under: a systemd unit (its cgroup), or on a
    /// phone the Nixup service that started it. Empty when none says.
    pub unit: String,
}

/// A process doing something worth seeing: a copy, a backup, a build, a
/// download — whether or not it was started through fct or a matrix unit.
#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Job {
    pub pid: u32,
    /// sync, backup, copy, build, git, download, media, archive, phone,
    /// docker, busy
    pub kind: String,
    pub label: String,
    pub cmd: String,
    pub user: String,
    pub cpu: f32,
    pub age: f64,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Net {
    pub conns: Vec<Conn>,
    pub listen: Vec<Listen>,
    /// The devices this machine has talked to on its local network: its
    /// neighbour (ARP) table, Wi-Fi and cable only.
    pub neigh: Vec<Neigh>,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Neigh {
    pub ip: String,
    pub mac: String,
    pub dev: String,
    /// reachable, stale, delay, probe, permanent, incomplete
    pub state: String,
    /// The way out: this network's router.
    pub router: bool,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Conn {
    pub lip: String,
    pub lport: u16,
    pub rip: String,
    pub rport: u16,
    /// The reverse-DNS name of rip, once it is known.
    pub rname: String,
    pub process: String,
    pub pid: u32,
    pub sent: u64,
    pub recv: u64,
    /// "in" when lport is one this machine listens on, else "out".
    pub dir: String,
    /// The socket's owner, when ss says (-e): on a phone, the app.
    pub uid: u32,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Listen {
    pub proto: String,
    pub addr: String,
    pub port: u16,
    pub process: String,
    /// local, tailnet, bridge, lan, all
    pub scope: String,
    pub uid: u32,
    /// The network card it listens on (its address's, or the one it is bound
    /// to); empty when it listens on every card.
    pub iface: String,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Units {
    pub units: Vec<Unit>,
    pub failed: Vec<Unit>,
    pub timers: Vec<Timer>,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Unit {
    pub unit: String,
    /// system or user
    pub scope: String,
    pub active: String,
    pub sub: String,
    pub desc: String,
    /// When an activating unit started, epoch seconds.
    pub since: Option<f64>,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Timer {
    pub unit: String,
    pub activates: String,
    pub scope: String,
    pub next: Option<f64>,
    pub last: Option<f64>,
}

/// One running fct operation, as the wrapper's live state file has it.
#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct FctOp {
    pub id: String,
    pub pid: u32,
    pub command: String,
    pub status: String,
    pub percent: f64,
    pub bytes_done: u64,
    pub bytes_total: u64,
    pub rate: String,
    pub eta: String,
    pub current_file: String,
    pub source: String,
    pub target: String,
    pub started: String,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Ops {
    pub items: Vec<FctOp>,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Tailscale {
    pub state: String,
    pub ip: String,
    /// Every tailnet address of this machine (IPv4 and IPv6).
    pub ips: Vec<String>,
    pub peers: Vec<Peer>,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Peer {
    pub name: String,
    pub ip: String,
    pub ips: Vec<String>,
    pub os: String,
    pub online: bool,
    pub active: bool,
    pub rx: u64,
    pub tx: u64,
    pub rx_bps: f64,
    pub tx_bps: f64,
    /// "direct" with the address, or the relay it goes through.
    pub path: String,
    /// This machine's exit node: its internet traffic leaves from there.
    pub exit: bool,
    pub last_seen: String,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Syncthing {
    pub ok: bool,
    pub err: String,
    pub devices: Vec<StDevice>,
    pub folders: Vec<StFolder>,
    /// Read from Syncthing's config file rather than its API (a phone's):
    /// which folders it shares with whom, but not how far along they are.
    pub config_only: bool,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct StDevice {
    pub id: String,
    pub name: String,
    pub connected: bool,
    pub paused: bool,
    pub address: String,
    pub in_total: u64,
    pub out_total: u64,
    pub in_bps: f64,
    pub out_bps: f64,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct StFolder {
    pub id: String,
    pub label: String,
    pub path: String,
    /// idle, scanning, syncing, sync-preparing, error, …
    pub state: String,
    pub global_bytes: u64,
    pub in_sync_bytes: u64,
    pub need_bytes: u64,
    pub need_files: u64,
    pub errors: u64,
    pub devices: Vec<String>,
}

/// A file Syncthing started or finished moving.
#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct StItem {
    pub folder: String,
    pub item: String,
    pub action: String,
    /// started or finished
    pub phase: String,
    pub error: String,
    pub ts: f64,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Sessions {
    pub items: Vec<Session>,
    pub keys: Vec<KeyFile>,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Session {
    pub id: String,
    pub user: String,
    pub remote: bool,
    pub from: String,
    pub service: String,
    pub tty: String,
    pub seat: String,
    pub class: String,
    pub state: String,
    pub since: Option<f64>,
}

/// An authorized_keys file: who may log in here with a key.
#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct KeyFile {
    pub path: String,
    pub count: u32,
    pub mtime: f64,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Docker {
    pub ok: bool,
    pub err: String,
    pub containers: Vec<Container>,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Container {
    pub name: String,
    pub image: String,
    pub state: String,
    pub status: String,
    pub ports: String,
}

/// The disks a machine keeps folders on, and the folders at the top of
/// each: its home, its data drives (/mnt/*), its cloud drives
/// (/mnt/cloud-*), a phone's storage and SD cards. What the Sync tab draws
/// as boxes. Read about once a minute.
#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Places {
    pub items: Vec<Place>,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Place {
    /// Where it is, as the sync config names paths on that machine:
    /// /home/sam, /mnt/local-storage, /storage/ABCD-1234.
    pub path: String,
    /// home, drive, cloud, phone, sd
    pub kind: String,
    pub label: String,
    pub mounted: bool,
    pub total: u64,
    pub used: u64,
    /// The folders at its top, hidden ones left out; empty when it was not
    /// read (not mounted, or asleep).
    pub folders: Vec<String>,
}

/// The newest files of each download folder, and the ones still arriving.
#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Downloads {
    pub dirs: Vec<DlDir>,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct DlDir {
    pub path: String,
    pub files: Vec<DlFile>,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct DlFile {
    pub name: String,
    pub size: u64,
    pub mtime: f64,
    pub dir: bool,
}

/// One record of a log `matrix log <kind>` reads, as its writer put it.
#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Rec {
    pub kind: String,
    pub backlog: bool,
    pub r: Value,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct BacklogDone {
    pub kinds: Vec<String>,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Reply {
    pub id: u64,
    pub cmd: String,
    pub ok: bool,
    pub data: Value,
    pub err: String,
    pub secs: f64,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Note {
    pub level: String,
    pub text: String,
}

/// What a phone's agent sends: the output of the commands it ran, as they
/// printed it, in sections ("@@name" lines). The screen's side parses it
/// (android.rs) into the messages above, with the same parsers the NixOS
/// agent uses — the phone only has to run commands, not understand them.
#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Raw {
    /// fast (counters, every 2s), slow (as root: processes, sockets,
    /// services, logs, every 6s), facts (as root: what rarely changes)
    pub part: String,
    pub text: String,
}

/// What the screen asks an agent: health, shield, sync, netdev, procs (send
/// every process for the next half minute), kill, and the Commands tab's
/// actions (what can run there) and act <name> (run it).
#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Cmd {
    pub id: u64,
    pub cmd: String,
}

/// One line from an agent. Anything that is not a message this build knows
/// is None, so an agent newer than the screen still works.
pub fn parse(line: &str) -> Option<Msg> {
    let line = line.trim();
    if !line.starts_with('{') {
        return None;
    }
    serde_json::from_str::<Msg>(line).ok()
}

pub fn to_line(msg: &Msg) -> String {
    serde_json::to_string(msg).unwrap_or_default()
}
