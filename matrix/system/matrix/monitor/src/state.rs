// state — everything the screen knows, built from what the agents send.
//
// Agents send snapshots; this keeps what a snapshot cannot say on its own:
// five minutes of history for the graphs, rates from two byte counts, when
// a connection or port first appeared and when one went away, and a
// timeline of every record from every machine. The views (ui/*) only read.

use std::collections::{HashMap, HashSet, VecDeque};

use serde_json::Value;

use crate::config::{Device, Fleet};
use crate::hub::{Event, LinkState};
use crate::proto::*;
use crate::util::{self, field, now};

pub const HIST: usize = 300;

pub fn wifi_trust(fleet: &Fleet, wifi: &str, known: Option<&[Value]>) -> Option<bool> {
    let name = wifi.to_lowercase();
    if fleet.by_name(name.strip_suffix("-hotspot").unwrap_or(&name)).is_some() {
        return Some(true);
    }
    Some(known?.iter().any(|w| field(w, "wifi") == wifi && field(w, "trusted") == "true"))
}

// --- small parts ----------------------------------------------------------------

#[derive(Clone, Default)]
pub struct Ring {
    data: VecDeque<f64>,
}

impl Ring {
    pub fn push(&mut self, v: f64) {
        if self.data.len() >= HIST {
            self.data.pop_front();
        }
        self.data.push_back(v);
    }
    pub fn values(&self) -> Vec<f64> {
        self.data.iter().copied().collect()
    }
    /// The newest `n`, oldest first.
    pub fn tail(&self, n: usize) -> Vec<f64> {
        let skip = self.data.len().saturating_sub(n);
        self.data.iter().skip(skip).copied().collect()
    }
    pub fn last(&self) -> f64 {
        self.data.back().copied().unwrap_or(0.0)
    }
    pub fn len(&self) -> usize {
        self.data.len()
    }
}

/// A role every status maps to, so every view colors it the same way.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Role {
    Ok,
    Warn,
    Fail,
    Run,
    Info,
    Muted,
}

pub fn role_of(status: &str) -> Role {
    match status {
        "success" | "pass" | "ok" | "active" | "running" | "connected" | "accepted" => Role::Ok,
        "warn" | "warning" | "activating" | "retrying" => Role::Warn,
        "fail" | "failed" | "error" | "invalid" => Role::Fail,
        "started" => Role::Run,
        "skip" | "inactive" | "dead" => Role::Muted,
        _ => Role::Info,
    }
}

/// Something asked of an agent (health, shield, sync) and its answer.
#[derive(Default, Clone)]
pub struct OnDemand {
    pub data: Option<Value>,
    pub at: f64,
    pub secs: f64,
    pub err: String,
    pub asked: Option<(u64, f64)>,
    /// The data changed since the last request, possibly while it was running.
    pub refresh: bool,
}

impl OnDemand {
    pub fn pending(&self) -> bool {
        self.asked.is_some()
    }
    pub fn age(&self) -> f64 {
        if self.at > 0.0 { now() - self.at } else { f64::MAX }
    }
}

#[derive(Clone)]
pub struct ConnView {
    pub c: Conn,
    pub rx_bps: f64,
    pub tx_bps: f64,
}

#[derive(Clone)]
pub struct PortView {
    pub l: Listen,
    pub first: f64,
    /// Opened while the screen was watching, rather than found at the start.
    pub new: bool,
}

#[derive(Clone)]
pub struct PortGone {
    pub l: Listen,
    pub at: f64,
}

/// A file in a download folder, and how fast it is still growing.
#[derive(Clone)]
pub struct DlView {
    pub dir: String,
    pub f: DlFile,
    /// Bytes per second since the last look; 0 when it holds still.
    pub rate: f64,
    /// When it was last seen growing (0: never, while watched).
    pub grew: f64,
}

impl DlView {
    /// Still arriving: a browser's or downloader's partial file, or one
    /// that grew in the last few seconds.
    pub fn arriving(&self) -> bool {
        let partial = [".part", ".crdownload", ".download", ".tmp", ".aria2", ".ytdl", ".!qb", ".opdownload"].iter().any(|s| self.f.name.to_lowercase().ends_with(s));
        partial || now() - self.grew < 8.0
    }
}

// --- one machine ----------------------------------------------------------------

pub struct HostState {
    pub dev: Device,
    pub link: LinkState,
    pub link_since: f64,
    pub hello: Option<Hello>,
    pub sys: Option<Sys>,
    pub sys_at: f64,
    pub cpu: Ring,
    pub mem: Ring,
    pub rx: Ring,
    pub tx: Ring,
    pub disk_r: Ring,
    pub disk_w: Ring,
    pub procs: Procs,
    pub conns: Vec<ConnView>,
    conn_prev: HashMap<String, (u64, u64, f64)>,
    pub ports: Vec<PortView>,
    port_first: HashMap<String, f64>,
    ports_seen: bool,
    pub ports_gone: VecDeque<PortGone>,
    pub units: Units,
    pub units_at: f64,
    pub ops: Vec<FctOp>,
    pub ts: Option<Tailscale>,
    pub st: Option<Syncthing>,
    pub st_items: VecDeque<StItem>,
    pub sessions: Sessions,
    sessions_known: Option<HashSet<String>>,
    keys_known: HashMap<String, u32>,
    pub docker: Option<Docker>,
    /// Its local network's devices, from its neighbour table.
    pub neigh: Vec<Neigh>,
    pub places: Option<Places>,
    pub downloads: Vec<DlView>,
    dl_prev: HashMap<String, (u64, f64, f64)>,
    /// When every process (`procs.all`) last came.
    pub procs_all_at: f64,
    pub health: OnDemand,
    pub shield: OnDemand,
    pub sync: OnDemand,
    /// What the Commands tab can do there, and where its switches are.
    pub actions: OnDemand,
    pub backlog_done: bool,
    pub kinds: Vec<String>,
    pub msgs: u64,
    pub last_msg: f64,
    prev_ops: HashSet<String>,
    prev_running: HashSet<String>,
}

impl HostState {
    fn new(dev: Device) -> Self {
        HostState {
            dev,
            link: LinkState::Connecting,
            link_since: now(),
            hello: None,
            sys: None,
            sys_at: 0.0,
            cpu: Ring::default(),
            mem: Ring::default(),
            rx: Ring::default(),
            tx: Ring::default(),
            disk_r: Ring::default(),
            disk_w: Ring::default(),
            procs: Procs::default(),
            conns: Vec::new(),
            conn_prev: HashMap::new(),
            ports: Vec::new(),
            port_first: HashMap::new(),
            ports_seen: false,
            ports_gone: VecDeque::new(),
            units: Units::default(),
            units_at: 0.0,
            ops: Vec::new(),
            ts: None,
            st: None,
            st_items: VecDeque::new(),
            sessions: Sessions::default(),
            sessions_known: None,
            keys_known: HashMap::new(),
            docker: None,
            neigh: Vec::new(),
            places: None,
            downloads: Vec::new(),
            dl_prev: HashMap::new(),
            procs_all_at: 0.0,
            health: OnDemand::default(),
            shield: OnDemand::default(),
            sync: OnDemand::default(),
            actions: OnDemand::default(),
            backlog_done: false,
            kinds: Vec::new(),
            msgs: 0,
            last_msg: 0.0,
            prev_ops: HashSet::new(),
            prev_running: HashSet::new(),
        }
    }

    pub fn online(&self) -> bool {
        matches!(self.link, LinkState::Online { .. })
    }

    /// An agent that reports everything: a NixOS host's, or a phone's
    /// (health and security answered for Android; no sync config of its own).
    pub fn full(&self) -> bool {
        matches!(&self.link, LinkState::Online { agent, .. } if agent == "full" || agent == "android")
    }

    pub fn android(&self) -> bool {
        self.dev.platform == "android"
    }

    /// The answer to something asked of the machine: health, shield, sync
    /// or actions.
    pub fn demand(&self, which: &str) -> &OnDemand {
        match which {
            "health" => &self.health,
            "shield" => &self.shield,
            "actions" => &self.actions,
            _ => &self.sync,
        }
    }

    pub fn demand_mut(&mut self, which: &str) -> &mut OnDemand {
        match which {
            "health" => &mut self.health,
            "shield" => &mut self.shield,
            "actions" => &mut self.actions,
            _ => &mut self.sync,
        }
    }

    pub fn agent_note(&self) -> String {
        match &self.link {
            LinkState::Online { note, .. } => note.clone(),
            LinkState::Lost(why) => why.clone(),
            LinkState::Connecting => "connecting…".into(),
        }
    }

    /// Bytes per second over the links that leave the machine (Wi-Fi,
    /// cable, mobile), not the tailnet or the VPN inside them.
    pub fn wan(&self) -> (f64, f64) {
        let Some(s) = &self.sys else { return (0.0, 0.0) };
        let mut rx = 0.0;
        let mut tx = 0.0;
        for n in &s.nets {
            if matches!(n.kind.as_str(), "wifi" | "ethernet" | "mobile") {
                rx += n.rx_bps;
                tx += n.tx_bps;
            }
        }
        (rx, tx)
    }

    pub fn tailnet_rate(&self) -> (f64, f64) {
        let Some(s) = &self.sys else { return (0.0, 0.0) };
        s.nets.iter().filter(|n| n.kind == "tailnet").fold((0.0, 0.0), |a, n| (a.0 + n.rx_bps, a.1 + n.tx_bps))
    }

    pub fn worst_disk(&self) -> Option<&Disk> {
        self.sys.as_ref()?.disks.iter().max_by(|a, b| {
            let fa = a.used as f64 / a.total.max(1) as f64;
            let fb = b.used as f64 / b.total.max(1) as f64;
            fa.partial_cmp(&fb).unwrap_or(std::cmp::Ordering::Equal)
        })
    }

    pub fn running_units(&self) -> Vec<&Unit> {
        self.units.units.iter().filter(|u| u.active == "activating").collect()
    }

    /// Every process when the agent sent them lately, else the busiest.
    pub fn proc_list(&self) -> &Vec<Proc> {
        if !self.procs.all.is_empty() { &self.procs.all } else { &self.procs.top }
    }

    /// The user's home on this machine, as its sync paths start.
    pub fn home(&self) -> String {
        if let Some(p) = self.places.as_ref().and_then(|p| p.items.iter().find(|x| x.kind == "home")) {
            return p.path.clone();
        }
        let user = self.hello.as_ref().map(|h| h.user.clone()).filter(|u| !u.is_empty()).unwrap_or_else(|| self.dev.user.clone());
        format!("/home/{user}")
    }

    /// pass, warn, fail, skip counted from the last `matrix health` answer.
    pub fn health_counts(&self) -> Option<(u32, u32, u32, u32)> {
        let rows = self.health.data.as_ref()?.get("rows")?.as_array()?;
        let mut c = (0, 0, 0, 0);
        for r in rows {
            match field(r, "outcome").as_str() {
                "pass" => c.0 += 1,
                "warn" => c.1 += 1,
                "fail" => c.2 += 1,
                _ => c.3 += 1,
            }
        }
        Some(c)
    }

    pub fn display_kind(&self) -> &'static str {
        if !self.dev.nixos || self.android() {
            "phone"
        } else if self.sys.as_ref().and_then(|s| s.battery.as_ref()).is_some() {
            "laptop"
        } else {
            "server"
        }
    }
}

// --- a record -----------------------------------------------------------------------

#[derive(Clone)]
pub struct Ev {
    pub host: usize,
    pub kind: String,
    pub epoch: f64,
    pub service: String,
    pub command: String,
    pub status: String,
    pub name: String,
    pub source: String,
    pub target: String,
    pub total: String,
    pub size: String,
    pub data: String,
    pub log: String,
    pub alert: bool,
    pub live: bool,
    pub arrived: f64,
}

impl Ev {
    fn from(host: usize, kind: &str, r: &Value, live: bool) -> Option<Ev> {
        let epoch = match r.get("epoch") {
            Some(Value::String(s)) => s.parse().ok(),
            Some(Value::Number(n)) => n.as_f64(),
            _ => None,
        }
        .or_else(|| {
            chrono::DateTime::parse_from_rfc3339(&field(r, "date")).ok().map(|d| d.timestamp() as f64)
        })?;
        Some(Ev {
            host,
            kind: kind.to_string(),
            epoch,
            service: field(r, "service"),
            command: field(r, "command"),
            status: field(r, "status"),
            name: field(r, "name"),
            source: field(r, "source"),
            target: field(r, "target"),
            total: field(r, "total"),
            size: field(r, "size"),
            data: field(r, "data"),
            log: field(r, "log"),
            alert: r.get("alert").and_then(|a| a.as_bool()).unwrap_or(false),
            live,
            arrived: now(),
        })
    }

    pub fn role(&self) -> Role {
        if self.kind == "login" {
            return match self.login().map(|l| l.0) {
                Some("accepted") | Some("session") => Role::Ok,
                Some("failed") | Some("invalid") => Role::Fail,
                Some("probe") => Role::Warn,
                Some("sudo") => Role::Info,
                Some("sudo-refused") => Role::Fail,
                _ => Role::Muted,
            };
        }
        role_of(&self.status)
    }

    /// What happened, in a word or two: "copy", "sync", "backup",
    /// "deleted"… the same words `matrix status history` uses.
    pub fn what(&self) -> String {
        let (s, c) = (self.service.as_str(), self.command.as_str());
        if self.kind == "password" || c == "password" {
            return if self.data_field("via") == "fingerprint" { "unknown finger".into() } else { "wrong password".into() };
        }
        match s {
            "fct" => if c.is_empty() { "fct".into() } else { c.into() },
            "fct-watch" => {
                let action = self.data_field("action");
                if action.is_empty() { "changed".into() } else { action }
            }
            "sync-backup-manager" => match c {
                "rsync" => "sync".into(),
                "borg" => "backup".into(),
                other => other.into(),
            },
            "security-manager" | "syncthing" | "openvpn" | "tor" => if c.is_empty() { s.into() } else { c.into() },
            "git-sync" => if c.is_empty() { "git-sync".into() } else { format!("git {c}") },
            "storage-manager" => c.trim_start_matches("music-").to_string(),
            "systemd" if self.kind != "login" => if c.is_empty() { "system".into() } else { c.into() },
            _ if self.kind == "login" => self.login().map(|l| l.0.to_string()).unwrap_or_else(|| c.to_string()),
            _ if !c.is_empty() && c != s => format!("{s} {c}"),
            _ => s.into(),
        }
    }

    /// What it was about: its name, or the file it touched.
    pub fn label(&self) -> String {
        if self.kind == "login" {
            if let Some((_, user, from)) = self.login() {
                return if from.is_empty() { user } else { format!("{user} from {from}") };
            }
        }
        if !self.name.is_empty() {
            return self.name.clone();
        }
        let p = if !self.target.is_empty() { &self.target } else { &self.source };
        util::base(p).to_string()
    }

    pub fn detail(&self) -> String {
        let mut parts: Vec<String> = Vec::new();
        if !self.source.is_empty() && !self.target.is_empty() {
            parts.push(format!("{} → {}", util::tilde(&self.source), util::tilde(&self.target)));
        } else if !self.source.is_empty() && self.kind != "syncthing" {
            parts.push(util::tilde(&self.source));
        } else if !self.target.is_empty() {
            parts.push(util::tilde(&self.target));
        }
        match self.total.as_str() {
            "" => {}
            "1" => parts.push("1 file".into()),
            t => parts.push(format!("{t} files")),
        }
        if !self.size.is_empty() {
            parts.push(format!("{} MB", self.size));
        }
        if !self.log.is_empty() {
            parts.push(self.log.clone());
        } else if !self.data.is_empty() && self.kind != "file-watch" && self.kind != "file-changes" {
            parts.push(self.data.clone());
        }
        parts.join(" · ")
    }

    /// key=value out of the data field (fct-watch, security-manager).
    pub fn data_field(&self, key: &str) -> String {
        for tok in self.data.split_whitespace() {
            if let Some(v) = tok.strip_prefix(&format!("{key}=")) {
                return v.trim_matches('"').to_string();
            }
        }
        String::new()
    }

    /// An sshd or sudo line as (kind, user, from): accepted, failed,
    /// invalid, probe, session, sudo, sudo-refused.
    pub fn login(&self) -> Option<(&'static str, String, String)> {
        let m = if !self.log.is_empty() { self.log.as_str() } else { self.data.as_str() };
        let word_after = |s: &str, w: &str| -> String {
            s.split(w).nth(1).map(|r| r.split_whitespace().next().unwrap_or("").to_string()).unwrap_or_default()
        };
        if m.starts_with("Accepted ") {
            return Some(("accepted", word_after(m, " for "), word_after(m, " from ")));
        }
        if m.starts_with("Failed ") {
            if m.contains("invalid user") {
                return Some(("invalid", word_after(m, "invalid user "), word_after(m, " from ")));
            }
            return Some(("failed", word_after(m, " for "), word_after(m, " from ")));
        }
        if m.starts_with("Invalid user ") {
            return Some(("invalid", word_after(m, "Invalid user "), word_after(m, " from ")));
        }
        if m.contains("[preauth]") || m.starts_with("Unable to negotiate") || m.starts_with("Did not receive identification") || m.starts_with("banner exchange") {
            let ip = m.split_whitespace().find(|w| w.parse::<std::net::IpAddr>().is_ok()).unwrap_or("").to_string();
            return Some(("probe", String::new(), ip));
        }
        if m.contains("session opened for user") && (self.command.contains("sshd") || m.contains("sshd")) {
            let u = word_after(m, "for user ");
            return Some(("session", u.split('(').next().unwrap_or("").to_string(), String::new()));
        }
        if m.contains(" : TTY=") || m.contains(" : PWD=") {
            let user = m.split(" : ").next().unwrap_or("").trim().to_string();
            let cmd = m.split("COMMAND=").nth(1).unwrap_or("").to_string();
            let refused = m.contains("incorrect password") || m.contains("NOT in sudoers") || m.contains("command not allowed");
            return Some((if refused { "sudo-refused" } else { "sudo" }, user, util::base(cmd.split_whitespace().next().unwrap_or("")).to_string()));
        }
        None
    }
}

// --- the live feed --------------------------------------------------------------------

#[derive(Clone)]
pub struct FeedItem {
    pub at: f64,
    pub host: usize,
    pub icon: &'static str,
    pub text: String,
    pub role: Role,
}

// --- everything ---------------------------------------------------------------------

pub struct State {
    pub fleet: Fleet,
    pub hosts: Vec<HostState>,
    pub events: Vec<Ev>,
    sorted: bool,
    pub version: u64,
    pub feed: VecDeque<FeedItem>,
    /// Answers to kills the screen asked for, by machine, for it to say.
    pub kill_replies: Vec<(usize, Reply)>,
    /// Answers to commands the Commands tab ran, by machine.
    pub act_replies: Vec<(usize, Reply)>,
}

const MAX_EVENTS: usize = 60_000;

impl State {
    pub fn new(fleet: Fleet) -> Self {
        let hosts = fleet.devices.iter().cloned().map(HostState::new).collect();
        State { fleet, hosts, events: Vec::new(), sorted: true, version: 0, feed: VecDeque::new(), kill_replies: Vec::new(), act_replies: Vec::new() }
    }

    pub fn name(&self, host: usize) -> &str {
        self.hosts.get(host).map(|h| h.dev.name.as_str()).unwrap_or("?")
    }

    fn feed(&mut self, host: usize, icon: &'static str, text: String, role: Role) {
        self.feed.push_front(FeedItem { at: now(), host, icon, text, role });
        if self.feed.len() > 400 {
            self.feed.pop_back();
        }
    }

    /// Events, oldest first, sorted once per change rather than per insert.
    pub fn events(&mut self) -> &Vec<Ev> {
        if !self.sorted {
            self.events.sort_by(|a, b| a.epoch.partial_cmp(&b.epoch).unwrap_or(std::cmp::Ordering::Equal));
            self.sorted = true;
        }
        &self.events
    }

    pub fn apply(&mut self, ev: Event) {
        match ev {
            Event::Link(i, st) => self.on_link(i, st),
            Event::Msg(i, m) => {
                if let Some(h) = self.hosts.get_mut(i) {
                    h.msgs += 1;
                    h.last_msg = now();
                }
                self.on_msg(i, m);
            }
        }
    }

    fn on_link(&mut self, i: usize, st: LinkState) {
        let Some(h) = self.hosts.get_mut(i) else { return };
        let was_online = h.online();
        if h.link == st {
            return;
        }
        h.link = st.clone();
        h.link_since = now();
        let name = h.dev.name.clone();
        match st {
            LinkState::Online { agent, .. } if !was_online => {
                let text = if agent == "full" { format!("{name} is connected") } else { format!("{name} is connected (basic view)") };
                self.feed(i, "●", text, Role::Ok);
            }
            LinkState::Lost(why) if was_online => {
                // Whatever was asked of it will not be answered.
                for d in [&mut h.health, &mut h.shield, &mut h.sync, &mut h.actions] {
                    d.asked = None;
                }
                self.feed(i, "○", format!("{name} dropped out: {why}"), Role::Fail);
            }
            _ => {}
        }
    }

    fn on_msg(&mut self, i: usize, m: Msg) {
        if i >= self.hosts.len() {
            return;
        }
        match m {
            Msg::Hello(hello) => self.hosts[i].hello = Some(hello),
            Msg::Sys(s) => self.on_sys(i, s),
            Msg::Procs(p) => {
                let h = &mut self.hosts[i];
                if !p.all.is_empty() {
                    h.procs_all_at = now();
                }
                h.procs = p;
            }
            Msg::Places(p) => self.hosts[i].places = Some(p),
            Msg::Downloads(d) => self.on_downloads(i, d),
            Msg::Net(n) => self.on_net(i, n),
            Msg::Units(u) => self.on_units(i, u),
            Msg::Ops(o) => self.on_ops(i, o),
            Msg::Tailscale(t) => self.hosts[i].ts = Some(t),
            Msg::Syncthing(s) => {
                // A passing failure keeps the last good picture.
                let h = &mut self.hosts[i];
                if s.ok || h.st.as_ref().map(|o| !o.ok).unwrap_or(true) {
                    h.st = Some(s);
                }
            }
            Msg::StItem(item) => {
                let h = &mut self.hosts[i];
                if item.phase == "finished" {
                    // A started item that finished is one line, not two.
                    h.st_items.retain(|x| !(x.item == item.item && x.folder == item.folder && x.phase == "started"));
                }
                h.st_items.push_front(item);
                if h.st_items.len() > 200 {
                    h.st_items.pop_back();
                }
            }
            Msg::Sessions(s) => self.on_sessions(i, s),
            Msg::Docker(d) => self.hosts[i].docker = Some(d),
            Msg::Rec(r) => self.on_rec(i, r),
            Msg::BacklogDone(b) => {
                let h = &mut self.hosts[i];
                h.backlog_done = true;
                h.kinds = b.kinds;
            }
            Msg::SecurityUpdated => self.hosts[i].shield.refresh = true,
            Msg::Reply(r) => self.on_reply(i, r),
            Msg::Note(n) => self.feed(i, "·", n.text, Role::Info),
            // A phone's raw output is turned into the messages above by its
            // link (hub.rs, android.rs) before it gets here.
            Msg::Raw(_) => {}
        }
    }

    fn on_sys(&mut self, i: usize, s: Sys) {
        let h = &mut self.hosts[i];
        if let Some(c) = s.cpu {
            h.cpu.push(c as f64);
        }
        if s.mem_total > 0 {
            h.mem.push(s.mem_used as f64 / s.mem_total as f64 * 100.0);
        }
        let (mut rx, mut tx) = (0.0, 0.0);
        for n in &s.nets {
            if matches!(n.kind.as_str(), "wifi" | "ethernet" | "mobile" | "other") {
                rx += n.rx_bps;
                tx += n.tx_bps;
            }
        }
        h.rx.push(rx);
        h.tx.push(tx);
        h.disk_r.push(s.io.iter().map(|d| d.read_bps).sum());
        h.disk_w.push(s.io.iter().map(|d| d.write_bps).sum());
        h.sys = Some(s);
        h.sys_at = now();
    }

    fn on_net(&mut self, i: usize, n: Net) {
        let t = now();
        let host_name = self.hosts[i].dev.name.clone();
        let mut opened: Vec<String> = Vec::new();
        let mut closed: Vec<String> = Vec::new();
        {
            let h = &mut self.hosts[i];
            h.neigh = n.neigh;
            let mut prev = HashMap::new();
            let mut views = Vec::new();
            for c in n.conns {
                let key = format!("{}:{}-{}:{}", c.lip, c.lport, c.rip, c.rport);
                let (mut rx_bps, mut tx_bps) = (0.0, 0.0);
                if let Some((psent, precv, pt)) = h.conn_prev.get(&key) {
                    let dt = t - pt;
                    if dt > 0.2 {
                        rx_bps = c.recv.saturating_sub(*precv) as f64 / dt;
                        tx_bps = c.sent.saturating_sub(*psent) as f64 / dt;
                    }
                }
                prev.insert(key, (c.sent, c.recv, t));
                views.push(ConnView { c, rx_bps, tx_bps });
            }
            h.conn_prev = prev;
            views.sort_by(|a, b| (b.rx_bps + b.tx_bps).partial_cmp(&(a.rx_bps + a.tx_bps)).unwrap_or(std::cmp::Ordering::Equal));
            h.conns = views;

            let key = |l: &Listen| format!("{}/{}/{}", l.proto, l.port, l.scope);
            let now_keys: HashSet<String> = n.listen.iter().map(key).collect();
            for p in &h.ports {
                if !now_keys.contains(&key(&p.l)) {
                    h.ports_gone.push_front(PortGone { l: p.l.clone(), at: t });
                    if p.l.scope != "local" {
                        closed.push(format!("{} {} ({})", p.l.proto, p.l.port, if p.l.process.is_empty() { util::port_name(p.l.port) } else { p.l.process.as_str() }));
                    }
                }
            }
            while h.ports_gone.len() > 30 {
                h.ports_gone.pop_back();
            }
            let mut views = Vec::new();
            for l in n.listen {
                let k = key(&l);
                let known = h.port_first.contains_key(&k);
                // A port found in the first look was already open: 0, never new.
                let f = *h.port_first.entry(k).or_insert(if h.ports_seen { t } else { 0.0 });
                let new = f > 0.0 && t - f < 120.0;
                if h.ports_seen && !known && l.scope != "local" {
                    opened.push(format!("{} {} {} ({})", l.proto, l.port, l.scope, if l.process.is_empty() { util::port_name(l.port) } else { l.process.as_str() }));
                }
                views.push(PortView { l, first: f, new });
            }
            h.port_first.retain(|k, _| now_keys.contains(k));
            h.ports = views;
            h.ports_seen = true;
        }
        for p in opened {
            self.feed(i, "◆", format!("{host_name} opened port {p}"), Role::Warn);
        }
        for p in closed {
            self.feed(i, "◇", format!("{host_name} closed port {p}"), Role::Muted);
        }
    }

    /// The download folders' newest files, each with how fast it grows
    /// (two looks apart); a file that just appeared is in the feed.
    fn on_downloads(&mut self, i: usize, d: Downloads) {
        let t = now();
        let name = self.hosts[i].dev.name.clone();
        let mut arrived: Vec<String> = Vec::new();
        {
            let h = &mut self.hosts[i];
            let first_look = h.dl_prev.is_empty() && h.downloads.is_empty();
            let mut prev = HashMap::new();
            let mut views = Vec::new();
            for dir in d.dirs {
                for f in dir.files {
                    let key = format!("{}/{}", dir.path, f.name);
                    let (mut rate, mut grew) = (0.0, 0.0);
                    match h.dl_prev.get(&key) {
                        Some((size, at, g)) => {
                            grew = *g;
                            if f.size > *size && t > *at {
                                rate = (f.size - size) as f64 / (t - at);
                                grew = t;
                            }
                        }
                        // New since the screen came, and not left over from
                        // before it looked: something arrived.
                        None if !first_look && t - f.mtime < 120.0 => arrived.push(f.name.clone()),
                        None => {}
                    }
                    prev.insert(key, (f.size, t, grew));
                    views.push(DlView { dir: dir.path.clone(), f, rate, grew });
                }
            }
            views.sort_by(|a, b| b.f.mtime.partial_cmp(&a.f.mtime).unwrap_or(std::cmp::Ordering::Equal));
            h.dl_prev = prev;
            h.downloads = views;
        }
        for f in arrived {
            self.feed(i, "↓", format!("{name}: {f} arrived in Downloads"), Role::Info);
        }
    }

    fn on_units(&mut self, i: usize, u: Units) {
        let name = self.hosts[i].dev.name.clone();
        let running: HashSet<String> = u.units.iter().filter(|x| x.active == "activating").map(|x| x.unit.clone()).collect();
        let first = self.hosts[i].units_at == 0.0;
        let started: Vec<String> = running.difference(&self.hosts[i].prev_running).cloned().collect();
        let ended: Vec<String> = self.hosts[i].prev_running.difference(&running).cloned().collect();
        {
            let h = &mut self.hosts[i];
            h.prev_running = running;
            h.units = u;
            h.units_at = now();
        }
        if first {
            return;
        }
        for s in started {
            self.feed(i, "▶", format!("{name}: {} started", unit_words(&s)), Role::Run);
        }
        for s in ended {
            self.feed(i, "■", format!("{name}: {} finished", unit_words(&s)), Role::Info);
        }
    }

    fn on_ops(&mut self, i: usize, o: Ops) {
        let name = self.hosts[i].dev.name.clone();
        let ids: HashSet<String> = o.items.iter().map(|x| x.id.clone()).collect();
        let new: Vec<FctOp> = o.items.iter().filter(|x| !self.hosts[i].prev_ops.contains(&x.id)).cloned().collect();
        {
            let h = &mut self.hosts[i];
            h.prev_ops = ids;
            h.ops = o.items;
        }
        for op in new {
            let what = if op.target.is_empty() {
                util::tilde(&op.source)
            } else {
                format!("{} → {}", util::base(&op.source), util::tilde(&op.target))
            };
            self.feed(i, "⇢", format!("{name}: {} {what}", op.command), Role::Run);
        }
    }

    fn on_sessions(&mut self, i: usize, s: Sessions) {
        let name = self.hosts[i].dev.name.clone();
        let ids: HashSet<String> = s.items.iter().map(|x| x.id.clone()).collect();
        let mut notes: Vec<(&'static str, String, Role)> = Vec::new();
        {
            let h = &mut self.hosts[i];
            if let Some(known) = &h.sessions_known {
                for x in s.items.iter().filter(|x| !known.contains(&x.id)) {
                    let from = if x.remote { format!(" from {}", x.from) } else if !x.seat.is_empty() { format!(" at {}", x.seat) } else { String::new() };
                    notes.push(("⊙", format!("{}: {} logged in{from} ({})", name, x.user, if x.service.is_empty() { &x.class } else { &x.service }), Role::Warn));
                }
                for old in h.sessions.items.iter().filter(|x| !ids.contains(&x.id)) {
                    notes.push(("⊙", format!("{}: {} logged out", name, old.user), Role::Muted));
                }
            }
            for k in &s.keys {
                if let Some(prev) = h.keys_known.get(&k.path) {
                    if *prev != k.count {
                        notes.push(("✱", format!("{}: {} now lists {} keys (was {})", name, util::tilde(&k.path), k.count, prev), Role::Warn));
                    }
                }
                h.keys_known.insert(k.path.clone(), k.count);
            }
            h.sessions_known = Some(ids);
            h.sessions = s;
        }
        for (icon, text, role) in notes {
            self.feed(i, icon, text, role);
        }
    }

    fn on_rec(&mut self, i: usize, r: Rec) {
        let Some(ev) = Ev::from(i, &r.kind, &r.r, !r.backlog) else { return };
        if ev.live {
            let name = self.hosts[i].dev.name.clone();
            let role = ev.role();
            let text = match ev.kind.as_str() {
                "login" => match ev.login() {
                    Some((k, user, from)) => format!("{name}: ssh {k} {user}{}", if from.is_empty() { String::new() } else { format!(" from {from}") }),
                    None => format!("{name}: {}", util::trunc(&ev.log, 120)),
                },
                _ => {
                    let status = if ev.status.is_empty() || ev.status == "success" { String::new() } else { format!(" — {}", ev.status) };
                    let detail = if ev.role() == Role::Fail && !ev.log.is_empty() { format!(": {}", util::trunc(&ev.log, 90)) } else { String::new() };
                    format!("{name}: {} {}{status}{detail}", ev.what(), ev.label())
                }
            };
            let icon = kind_icon(&ev.kind);
            // Syncthing reports every file it moves; the feed keeps its
            // failures, the Sync tab has the rest.
            if !(ev.kind == "syncthing" && role != Role::Fail) && !(ev.kind == "login" && ev.login().is_none()) {
                self.feed(i, icon, text, role);
            }
        }
        self.events.push(ev);
        self.sorted = false;
        self.version += 1;
        if self.events.len() > MAX_EVENTS {
            self.events();
            self.events.drain(0..10_000);
        }
    }

    fn on_reply(&mut self, i: usize, r: Reply) {
        if r.cmd.starts_with("kill") {
            self.kill_replies.push((i, r));
            return;
        }
        if r.cmd.starts_with("act ") {
            self.act_replies.push((i, r));
            return;
        }
        if !matches!(r.cmd.as_str(), "health" | "shield" | "sync" | "actions") {
            return;
        }
        let slot = self.hosts[i].demand_mut(&r.cmd);
        if slot.asked.map(|(id, _)| id) != Some(r.id) && slot.asked.is_some() {
            return;
        }
        slot.asked = None;
        slot.secs = r.secs;
        if r.ok {
            slot.data = Some(r.data);
            slot.err.clear();
        } else {
            slot.err = r.err;
        }
        slot.at = now();
    }

    // --- derived views ------------------------------------------------------------------

    /// Where each NixOS release stands ("26.11": "stable"), from whichever
    /// machine asked NixOS.
    fn releases(&self) -> Option<&serde_json::Map<String, Value>> {
        self.hosts.iter().find_map(|h| {
            let quick = h.shield.data.as_ref().and_then(|d| d.get("version"));
            quick.or(h.health.data.as_ref())?.get("releases")?.as_object()
        })
    }

    /// A NixOS machine's release against the ones there are: red once NixOS
    /// has deprecated it, yellow while a newer stable one is out, and the
    /// words for it (none when all is well). None for any other machine.
    pub fn release(&self, i: usize) -> Option<(Role, String)> {
        let mine = self.hosts[i].hello.as_ref()?.os.strip_prefix("NixOS ")?.split_whitespace().next()?;
        let Some(all) = self.releases() else { return Some((Role::Ok, String::new())) };
        let stable = all.iter().filter(|(_, s)| s.as_str() == Some("stable")).map(|(v, _)| v.as_str()).max().unwrap_or("");
        let newer = (stable > mine).then(|| format!("{stable} is out"));
        Some(match (all.get(mine).and_then(|s| s.as_str()), newer) {
            (Some(old @ ("deprecated" | "unmaintained")), Some(new)) => (Role::Fail, format!("{old}, {new}")),
            (Some(old @ ("deprecated" | "unmaintained")), None) => (Role::Fail, old.to_string()),
            (_, Some(new)) => (Role::Warn, new),
            _ => (Role::Ok, String::new()),
        })
    }

    /// Do you trust this Wi-Fi: is it marked with `matrix security network
    /// trust`, or a machine's own hotspot, named after it? None until a
    /// machine has said which ones are marked.
    pub fn trusts(&self, wifi: &str) -> Option<bool> {
        let known = self.hosts.iter().find_map(|h| h.shield.data.as_ref()?.get("wifi")?.as_array());
        wifi_trust(&self.fleet, wifi, known.map(Vec::as_slice))
    }

    /// Every host's sync pairs and backups, from whichever machine answered
    /// `matrix sync config` (they all know every host's).
    pub fn sync_config(&self) -> Option<&Value> {
        self.hosts.iter().find_map(|h| h.sync.data.as_ref().and_then(|d| d.get("config")).and_then(|c| c.get("hosts")))
    }

    pub fn pair(&self, name: &str) -> Option<(String, &Value)> {
        let cfg = self.sync_config()?.as_object()?;
        for (host, v) in cfg {
            for kind in ["pairs", "backups"] {
                if let Some(p) = v.get(kind).and_then(|a| a.as_array()).and_then(|a| a.iter().find(|p| field(p, "name") == name)) {
                    return Some((host.clone(), p));
                }
            }
        }
        None
    }

    /// What is moving right now, on every machine: fct copies, sync and
    /// backup runs, Syncthing folders that are not idle, and jobs.
    pub fn activities(&self, host_filter: Option<usize>) -> Vec<Activity> {
        let mut out = Vec::new();
        for (i, h) in self.hosts.iter().enumerate() {
            if host_filter.is_some_and(|f| f != i) {
                continue;
            }
            for op in &h.ops {
                let (fh, fp) = self.split_place(&op.source, i);
                let (th, tp) = self.split_place(&op.target, i);
                let fp = self.place_label(fh, &fp);
                let tp = self.place_label(th, &tp);
                out.push(Activity {
                    host: i,
                    kind: match op.command.as_str() {
                        "curl" | "wget" | "aria2c" | "torrent" | "download" => "download",
                        "rm" | "trash" => "delete",
                        "git-clone" | "git" => "git",
                        _ => "copy",
                    },
                    title: format!("{} {}", op.command, util::base(&op.source)),
                    from: fp,
                    to: tp,
                    from_host: fh,
                    to_host: th,
                    progress: (op.percent > 0.0 || op.bytes_total > 0).then_some((op.percent / 100.0).clamp(0.0, 1.0)),
                    rate: op.rate.clone(),
                    eta: op.eta.clone(),
                    detail: if op.current_file.is_empty() { String::new() } else { util::tilde(&op.current_file) },
                    since: chrono::DateTime::parse_from_rfc3339(&op.started).ok().map(|d| d.timestamp() as f64),
                });
            }
            for u in h.running_units() {
                let base = u.unit.trim_end_matches(".service");
                let (kind, name) = if let Some(n) = base.strip_prefix("matrix-sync-backup-manager-sync-") {
                    ("sync", n)
                } else if let Some(n) = base.strip_prefix("matrix-sync-backup-manager-backup-") {
                    ("backup", n)
                } else {
                    ("unit", base.trim_start_matches("matrix-"))
                };
                let mut a = Activity {
                    host: i,
                    kind,
                    title: if kind == "unit" { name.to_string() } else { format!("{kind} {name}") },
                    since: u.since,
                    detail: if u.sub == "auto-restart" { "failed — waiting to try again".into() } else { String::new() },
                    ..Activity::default()
                };
                if let Some((on, p)) = self.pair(name) {
                    let on_idx = self.fleet.by_name(&on);
                    let src = p.get("source").cloned().unwrap_or(Value::Null);
                    let (sh, sp) = if src.is_object() {
                        let h2 = field(&src, "host");
                        (if h2.is_empty() { on_idx } else { self.fleet.by_name(&h2) }, field(&src, "path"))
                    } else {
                        (on_idx, field(p, "source"))
                    };
                    let tgt = p.get("target").cloned().unwrap_or(Value::Null);
                    let (th, tp) = if tgt.is_object() {
                        let h2 = field(&tgt, "host");
                        (if h2.is_empty() { on_idx } else { self.fleet.by_name(&h2) }, field(&tgt, "path"))
                    } else {
                        (on_idx, field(p, "repository"))
                    };
                    a.from_host = sh;
                    a.from = self.place_label(sh, &util::tilde(&sp));
                    a.to_host = th;
                    a.to = self.place_label(th, &util::tilde(&tp));
                }
                out.push(a);
            }
            if let Some(st) = &h.st {
                for f in &st.folders {
                    if matches!(f.state.as_str(), "idle" | "" | "paused" | "unshared") {
                        continue;
                    }
                    let peers: Vec<&StDevice> = st.devices.iter().filter(|d| d.connected && f.devices.contains(&d.name)).collect();
                    let rate = peers.iter().map(|d| d.in_bps + d.out_bps).sum::<f64>();
                    out.push(Activity {
                        host: i,
                        kind: "syncthing",
                        title: format!("syncthing {}", f.label),
                        from: if peers.is_empty() { "no device connected".into() } else { peers.iter().map(|d| d.name.clone()).collect::<Vec<_>>().join(", ") },
                        to: self.place_label(Some(i), &util::tilde(&f.path)),
                        from_host: peers.first().and_then(|d| self.fleet.by_name(&d.name)),
                        to_host: Some(i),
                        progress: (f.global_bytes > 0).then(|| f.in_sync_bytes as f64 / f.global_bytes as f64),
                        rate: if rate > 0.0 { util::rate(rate) } else { String::new() },
                        eta: String::new(),
                        detail: format!("{} — {} files, {} to go", f.state, f.need_files, util::bytes(f.need_bytes)),
                        since: None,
                    });
                }
            }
        }
        out
    }

    /// "mjolnir:~/Storage" — a place with the machine it is on.
    pub fn place_label(&self, host: Option<usize>, path: &str) -> String {
        match host {
            Some(h) if !path.is_empty() => format!("{}:{}", self.name(h), path),
            _ => path.to_string(),
        }
    }

    /// "casey@100.64.0.13:/storage/x" or "mjolnir:/x" -> (that machine, path);
    /// a plain path is on `here`.
    pub fn split_place(&self, place: &str, here: usize) -> (Option<usize>, String) {
        if place.is_empty() {
            return (None, String::new());
        }
        if !place.starts_with('/') && !place.starts_with('~') {
            if let Some((left, path)) = place.split_once(':') {
                if !left.contains('/') && !left.contains("://") && !path.starts_with("//") {
                    let host = left.rsplit('@').next().unwrap_or(left);
                    let idx = self.fleet.by_ip(host).or_else(|| self.fleet.by_name(host.split('.').next().unwrap_or(host)));
                    return (idx, util::tilde(path));
                }
            }
        }
        (Some(here), util::tilde(place))
    }

    /// The machine an address belongs to: its address in the host list, or
    /// any of its tailnet addresses (IPv6 too) as Tailscale reports them.
    pub fn host_of_ip(&self, ip: &str) -> Option<usize> {
        if let Some(i) = self.fleet.by_ip(ip) {
            return Some(i);
        }
        for (i, h) in self.hosts.iter().enumerate() {
            let Some(ts) = &h.ts else { continue };
            if ts.ips.iter().any(|x| x == ip) {
                return Some(i);
            }
            if let Some(p) = ts.peers.iter().find(|p| p.ips.iter().any(|x| x == ip)) {
                if let Some(k) = self.fleet.by_ip(&p.ip).or_else(|| self.fleet.by_name(&p.name)) {
                    return Some(k);
                }
            }
        }
        None
    }

    /// Bytes per second from machine `a` to machine `b`, as both ends see it.
    pub fn flow(&self, a: usize, b: usize) -> f64 {
        let ip_b = &self.hosts[b].dev.ip;
        let ip_a = &self.hosts[a].dev.ip;
        let from_a = self.hosts[a].ts.as_ref().and_then(|t| t.peers.iter().find(|p| &p.ip == ip_b)).map(|p| p.tx_bps).unwrap_or(0.0);
        let at_b = self.hosts[b].ts.as_ref().and_then(|t| t.peers.iter().find(|p| &p.ip == ip_a)).map(|p| p.rx_bps).unwrap_or(0.0);
        from_a.max(at_b)
    }

    /// Is `b` online as `a`'s tailscale sees it (when b's own agent is quiet)?
    pub fn peer_online(&self, a: usize, b: usize) -> Option<bool> {
        let ip = &self.hosts[b].dev.ip;
        self.hosts[a].ts.as_ref()?.peers.iter().find(|p| &p.ip == ip).map(|p| p.online)
    }

    /// Plain-language problems, worst first: what needs a person.
    pub fn attention(&self) -> Vec<(Role, usize, String)> {
        let mut out: Vec<(Role, usize, String)> = Vec::new();
        let t = now();
        for (i, h) in self.hosts.iter().enumerate() {
            let name = &h.dev.name;
            match &h.link {
                LinkState::Lost(why) => out.push((Role::Fail, i, format!("{name} cannot be reached since {} — {why}", util::when(h.link_since)))),
                LinkState::Online { agent, note } if agent != "full" && h.dev.nixos => out.push((Role::Warn, i, note.clone())),
                _ => {}
            }
            for u in &h.units.failed {
                out.push((Role::Fail, i, format!("{name}: {} has failed ({} unit)", u.unit, u.scope)));
            }
            for u in h.units.units.iter().filter(|u| u.sub == "auto-restart") {
                out.push((Role::Warn, i, format!("{name}: {} failed and is waiting to try again", unit_words(&u.unit))));
            }
            if let Some(rows) = h.health.data.as_ref().and_then(|d| d.get("rows")).and_then(|r| r.as_array()) {
                for r in rows {
                    let o = field(r, "outcome");
                    if o == "fail" {
                        out.push((Role::Fail, i, format!("{name} health: {} — {} {}", field(r, "service"), field(r, "check"), field(r, "detail")).trim().to_string()));
                    } else if o == "warn" && field(r, "service") == "secret" {
                        out.push((Role::Warn, i, format!("{name}: secret {} — {}", field(r, "check"), field(r, "detail"))));
                    }
                }
            }
            if let Some(s) = &h.sys {
                for d in &s.disks {
                    let f = d.used as f64 / d.total.max(1) as f64;
                    if f > 0.90 {
                        out.push((if f > 0.95 { Role::Fail } else { Role::Warn }, i, format!("{name}: {} is {:.0}% full ({} free)", disk_label(&d.mount), f * 100.0, util::bytes(d.total - d.used))));
                    }
                }
                if let Some(b) = &s.battery {
                    if b.pct < 15.0 && !b.ac {
                        out.push((Role::Warn, i, format!("{name}: battery at {:.0}% and not charging", b.pct)));
                    }
                }
                if s.mem_total > 0 && s.mem_used as f64 / s.mem_total as f64 > 0.92 {
                    out.push((Role::Warn, i, format!("{name}: memory is {:.0}% used", s.mem_used as f64 / s.mem_total as f64 * 100.0)));
                }
                if let Some(c) = s.cpu {
                    if c > 90.0 && h.cpu.tail(30).iter().all(|v| *v > 80.0) && h.cpu.len() >= 30 {
                        let top = h.procs.top.first().map(|p| format!(" — mostly {}", p.name)).unwrap_or_default();
                        out.push((Role::Warn, i, format!("{name}: CPU has been above 80% for 30 seconds{top}")));
                    }
                }
                if let Some(temp) = s.temp {
                    if temp >= 90.0 {
                        out.push((Role::Warn, i, format!("{name}: running hot, {temp:.0}°C")));
                    }
                }
            }
            if let Some(g) = h.shield.data.as_ref().and_then(|d| d.get("general")) {
                let of = g.get("logins24h").and_then(|l| l.get("outsideFailed")).and_then(|v| v.as_u64()).unwrap_or(0);
                if of > 0 {
                    out.push((Role::Fail, i, format!("{name}: {of} failed SSH logins from outside the tailnet in 24h")));
                }
                let open = open_ports(g);
                if !open.is_empty() {
                    out.push((Role::Warn, i, format!("{name}: open to every network: {}", open.join(", "))));
                }
                let android = g.get("platform").and_then(|p| p.as_str()) == Some("android");
                if !android && g.get("firewall").and_then(|f| f.get("enabled")).and_then(|v| v.as_bool()) == Some(false) {
                    out.push((Role::Fail, i, format!("{name}: the firewall is off")));
                }
            }
            if let Some(st) = &h.st {
                for f in st.folders.iter().filter(|f| f.errors > 0 || f.state == "error") {
                    out.push((Role::Warn, i, format!("{name}: Syncthing folder {} has {} errors", f.label, f.errors)));
                }
            }
        }
        // Wrong passwords and PINs in the last day, per machine.
        let mut wrong: HashMap<usize, (usize, f64)> = HashMap::new();
        for e in self.events.iter().filter(|e| e.kind == "password" && e.role() == Role::Fail && t - e.epoch < 86400.0) {
            let w = wrong.entry(e.host).or_insert((0, 0.0));
            w.0 += 1;
            w.1 = w.1.max(e.epoch);
        }
        let mut wrong: Vec<_> = wrong.into_iter().collect();
        wrong.sort_by_key(|w| w.0);
        for (i, (n, last)) in wrong {
            let what = if n == 1 { "1 wrong password".to_string() } else { format!("{n} wrong passwords") };
            out.push((Role::Fail, i, format!("{}: {what} in 24h, the last {}", self.hosts[i].dev.name, util::when(last))));
        }
        // Sync runs that failed and have not succeeded since.
        let mut last: HashMap<(usize, String), &Ev> = HashMap::new();
        for e in self.events.iter().filter(|e| e.kind == "sync-backup" && e.status != "started" && !e.name.is_empty()) {
            let k = (e.host, e.name.clone());
            if last.get(&k).map(|p| p.epoch <= e.epoch).unwrap_or(true) {
                last.insert(k, e);
            }
        }
        let mut failed: Vec<&&Ev> = last.values().filter(|e| e.status == "fail" && t - e.epoch < 2.0 * 86400.0).collect();
        failed.sort_by(|a, b| b.epoch.partial_cmp(&a.epoch).unwrap_or(std::cmp::Ordering::Equal));
        for e in failed {
            out.push((Role::Fail, e.host, format!("{}: {} {} failed {} — {}", self.name(e.host), e.what(), e.name, util::ago(e.epoch), util::trunc(&e.log, 100))));
        }
        out.sort_by_key(|(r, _, _)| match r {
            Role::Fail => 0,
            Role::Warn => 1,
            _ => 2,
        });
        out
    }
}

#[derive(Clone, Default)]
pub struct Activity {
    pub host: usize,
    /// copy, download, delete, git, sync, backup, syncthing, unit
    pub kind: &'static str,
    pub title: String,
    pub from: String,
    pub to: String,
    pub from_host: Option<usize>,
    pub to_host: Option<usize>,
    pub progress: Option<f64>,
    pub rate: String,
    pub eta: String,
    pub detail: String,
    pub since: Option<f64>,
}

/// The ports `shield general` says are open from outside, without
/// Tailscale's own (udp 41641): that one is open on purpose, on every
/// machine — it is how the tailnet reaches them.
pub fn open_ports(general: &Value) -> Vec<String> {
    general
        .get("ports")
        .and_then(|p| p.get("open"))
        .and_then(|o| o.as_array())
        .map(|a| a.iter().filter_map(|v| v.as_str()).filter(|p| !p.starts_with("udp 41641")).map(String::from).collect())
        .unwrap_or_default()
}

/// matrix-sync-backup-manager-sync-x.service -> "sync x".
pub fn unit_words(unit: &str) -> String {
    let u = unit.trim_end_matches(".service");
    if let Some(n) = u.strip_prefix("matrix-sync-backup-manager-sync-") {
        format!("sync {n}")
    } else if let Some(n) = u.strip_prefix("matrix-sync-backup-manager-backup-") {
        format!("backup {n}")
    } else if let Some(n) = u.strip_prefix("matrix-sync-backup-manager-watch-") {
        format!("sync watch {n}")
    } else {
        u.trim_start_matches("matrix-").to_string()
    }
}

/// "NixOS 26.11 (Zokor)" -> "NixOS 26.11".
pub fn os_name(os: &str) -> String {
    os.split(" (").next().unwrap_or(os).to_string()
}

/// /storage/emulated -> "phone storage", /storage/ABCD-1234 -> "SD card".
pub fn disk_label(mount: &str) -> String {
    if mount == "/storage/emulated" || mount == "/sdcard" {
        "phone storage".into()
    } else if mount == "/data" {
        "phone data".into()
    } else if mount.starts_with("/storage/") {
        "SD card".into()
    } else {
        mount.to_string()
    }
}

pub fn kind_icon(kind: &str) -> &'static str {
    match kind {
        "sync-backup" => "⇄",
        "file-changes" => "»",
        "file-watch" => "✎",
        "git-sync" => "±",
        "music" => "♪",
        "syncthing" => "↻",
        "login" => "⊙",
        "system" => "!",
        "build" => "▣",
        "boot" => "↯",
        "vpn" => "◎",
        "password" => "⚿",
        _ => "·",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ev(kind: &str, log: &str) -> Ev {
        let r = serde_json::json!({"service": "systemd", "command": "sshd-session", "status": "success", "log": log, "epoch": "1793633904"});
        Ev::from(0, kind, &r, false).unwrap()
    }

    #[test]
    fn ssh_lines_are_read_as_what_happened() {
        assert_eq!(ev("login", "Accepted publickey for sam from 100.64.0.12 port 51234 ssh2: ED25519 SHA256:x").login(), Some(("accepted", "sam".into(), "100.64.0.12".into())));
        assert_eq!(ev("login", "Invalid user admin from 45.135.232.19 port 40122").login().map(|l| l.0), Some("invalid"));
        assert_eq!(ev("login", "Failed publickey for root from 1.2.3.4 port 22 ssh2").login().map(|l| l.0), Some("failed"));
        assert_eq!(ev("login", "Connection closed by 1.2.3.4 port 5000 [preauth]").login().map(|l| (l.0, l.2)), Some(("probe", "1.2.3.4".into())));
        let sudo = ev("login", "sam : TTY=pts/3 ; PWD=/home/sam ; USER=root ; COMMAND=/run/current-system/sw/bin/nixos-rebuild switch");
        assert_eq!(sudo.login(), Some(("sudo", "sam".into(), "nixos-rebuild".into())));
        assert_eq!(sudo.role(), Role::Info);
    }

    #[test]
    fn a_release_is_judged_by_what_nixos_says_of_it() {
        let mut st = State::new(crate::demo::fleet());
        let mut judge = |os: &str, releases: Value| {
            st.hosts[1].hello = Some(Hello { os: os.into(), ..Default::default() });
            // Another machine's answer counts for this one too.
            st.hosts[0].shield.data = Some(serde_json::json!({"version": {"releases": releases}}));
            st.release(1)
        };
        let now = serde_json::json!({"25.11": "unmaintained", "26.05": "deprecated", "26.11": "stable", "unstable": "rolling"});
        assert_eq!(judge("NixOS 26.05 (Yarara)", now.clone()), Some((Role::Fail, "deprecated, 26.11 is out".into())));
        assert_eq!(judge("NixOS 26.11 (Zokor)", now.clone()), Some((Role::Ok, String::new())));
        assert_eq!(judge("NixOS 27.05 (Next)", now.clone()), Some((Role::Ok, String::new())), "unstable is ahead");
        assert_eq!(judge("NixOS 26.05 (Yarara)", serde_json::json!({"26.05": "stable", "26.11": "stable"})), Some((Role::Warn, "26.11 is out".into())));
        assert_eq!(judge("NixOS 26.05 (Yarara)", Value::Null), Some((Role::Ok, String::new())), "nobody could ask");
        assert_eq!(judge("Android 16", now), None);
    }

    #[test]
    fn records_say_what_they_were() {
        let r = serde_json::json!({"service": "sync-backup-manager", "command": "borg", "status": "fail", "name": "mjolnir-documents", "epoch": 1793633904});
        let e = Ev::from(0, "sync-backup", &r, true).unwrap();
        assert_eq!(e.what(), "backup");
        assert_eq!(e.label(), "mjolnir-documents");
        assert_eq!(e.role(), Role::Fail);
        assert_eq!(e.epoch, 1793633904.0);
    }

    #[test]
    fn places_name_their_machine() {
        let st = State::new(crate::demo::fleet());
        assert_eq!(st.split_place("casey@100.64.0.13:/storage/x", 0), (Some(2), "/storage/x".into()));
        assert_eq!(st.split_place("mjolnir:/home/riley/x", 0), (Some(1), "~/x".into()));
        assert_eq!(st.split_place("/home/sam/Downloads", 0), (Some(0), "~/Downloads".into()));
        assert_eq!(st.split_place("https://example.com/x", 0).0, Some(0));
    }

    #[test]
    fn tailscales_own_port_is_not_a_problem() {
        let g = serde_json::json!({"ports": {"open": ["udp 41641", "tcp 8080"]}});
        assert_eq!(open_ports(&g), vec!["tcp 8080".to_string()]);
    }
}
