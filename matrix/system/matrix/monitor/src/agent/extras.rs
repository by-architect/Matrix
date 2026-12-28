// extras — the rest of what an agent reads:
//
//   fct_ops      fct's live operations ($XDG_RUNTIME_DIR/matrix/fct/*.json),
//                the same files `matrix status current` reads
//   tailscale    every peer, with the bytes sent to and from it: the traffic
//                between machines, which is what the network map draws
//   syncthing    the local Syncthing's own API (its key is in its own
//                config, read by the user it runs as): folders, how far
//                along each is, which devices are connected and how fast
//                files are moving, and each file as it starts and finishes
//   docker       running containers, when this user may ask Docker
//   sessions     who is logged in, from where, and the authorized_keys files

use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::sync::Arc;
use std::time::{Duration, Instant};

use serde_json::Value;

use crate::agent::{Ctx, Emit};
use crate::proto::*;
use crate::util;

// --- fct ----------------------------------------------------------------------

pub fn fct_ops(ctx: &Ctx) -> Ops {
    let dir = format!("{}/matrix/fct", ctx.runtime);
    let mut items = Vec::new();
    if let Ok(entries) = std::fs::read_dir(&dir) {
        for e in entries.flatten() {
            let p = e.path();
            if p.extension().and_then(|x| x.to_str()) != Some("json") {
                continue;
            }
            let Ok(text) = std::fs::read_to_string(&p) else { continue };
            let Ok(op) = serde_json::from_str::<FctOp>(&text) else { continue };
            // A wrapper killed with -9 leaves its file behind; a dead pid
            // is not running anything. (`matrix status current` removes
            // those files; this only reads.)
            if op.pid > 0 && !std::path::Path::new(&format!("/proc/{}", op.pid)).exists() {
                continue;
            }
            items.push(op);
        }
    }
    items.sort_by(|a, b| a.started.cmp(&b.started));
    Ops { items }
}

// --- tailscale ------------------------------------------------------------------

pub struct TailscaleCollector {
    bin: Option<String>,
    rates: TailscaleRates,
}

impl TailscaleCollector {
    pub fn new() -> Self {
        let bin = util::which("tailscale").or_else(|| util::which("/run/current-system/sw/bin/tailscale"));
        TailscaleCollector { bin, rates: TailscaleRates::default() }
    }

    pub fn sample(&mut self) -> Option<Tailscale> {
        let bin = self.bin.clone()?;
        let out = util::run(&bin, &["status", "--json"], Duration::from_secs(4));
        let v = out.and_then(|o| serde_json::from_str::<Value>(&o).ok());
        Some(self.rates.parse(v.as_ref()))
    }
}

/// `tailscale status --json` as a Tailscale message, with each peer's
/// bytes per second worked out from the previous one. Shared by the NixOS
/// agent and the phone's link, which gets the same JSON from the phone.
#[derive(Default)]
pub struct TailscaleRates {
    prev: HashMap<String, (u64, u64)>,
    prev_t: Option<Instant>,
}

impl TailscaleRates {
    pub fn parse(&mut self, v: Option<&Value>) -> Tailscale {
        let now = Instant::now();
        let dt = self.prev_t.map(|t| now.duration_since(t).as_secs_f64()).unwrap_or(0.0);
        self.prev_t = Some(now);
        let Some(v) = v.filter(|v| v.is_object()) else {
            return Tailscale { state: "not answering".into(), ..Default::default() };
        };
        let first_ip = |n: &Value| {
            n.get("TailscaleIPs").and_then(|x| x.as_array()).and_then(|a| a.first()).and_then(|x| x.as_str()).unwrap_or("").to_string()
        };
        let all_ips = |n: &Value| -> Vec<String> {
            n.get("TailscaleIPs").and_then(|x| x.as_array()).map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect()).unwrap_or_default()
        };
        let mut peers = Vec::new();
        let mut seen = HashMap::new();
        if let Some(map) = v.get("Peer").and_then(|p| p.as_object()) {
            for p in map.values() {
                let ip = first_ip(p);
                let rx = p.get("RxBytes").and_then(|x| x.as_u64()).unwrap_or(0);
                let tx = p.get("TxBytes").and_then(|x| x.as_u64()).unwrap_or(0);
                let (mut rx_bps, mut tx_bps) = (0.0, 0.0);
                if let Some((prx, ptx)) = self.prev.get(&ip) {
                    if dt > 0.0 {
                        rx_bps = rx.saturating_sub(*prx) as f64 / dt;
                        tx_bps = tx.saturating_sub(*ptx) as f64 / dt;
                    }
                }
                seen.insert(ip.clone(), (rx, tx));
                let cur = util::field(p, "CurAddr");
                let relay = util::field(p, "Relay");
                peers.push(Peer {
                    name: util::field(p, "HostName"),
                    ips: all_ips(p),
                    ip,
                    os: util::field(p, "OS"),
                    online: p.get("Online").and_then(|x| x.as_bool()).unwrap_or(false),
                    active: p.get("Active").and_then(|x| x.as_bool()).unwrap_or(false),
                    rx,
                    tx,
                    rx_bps,
                    tx_bps,
                    path: if !cur.is_empty() { format!("direct {cur}") } else if !relay.is_empty() { format!("relay {relay}") } else { String::new() },
                    exit: p.get("ExitNode").and_then(|x| x.as_bool()).unwrap_or(false),
                    last_seen: util::field(p, "LastSeen"),
                });
            }
        }
        self.prev = seen;
        peers.sort_by(|a, b| a.name.cmp(&b.name));
        let ip = v.get("Self").map(first_ip).unwrap_or_default();
        let ips = v.get("Self").map(all_ips).unwrap_or_default();
        Tailscale { state: util::field(v, "BackendState"), ip, ips, peers }
    }
}

// --- a small HTTP client, for Syncthing on this machine ------------------------

struct Http {
    host: String,
    port: u16,
    key: String,
}

impl Http {
    fn get(&self, path: &str, timeout: Duration) -> Result<Value, String> {
        let addr = (self.host.as_str(), self.port)
            .to_socket_addrs()
            .map_err(|e| e.to_string())?
            .next()
            .ok_or("no address")?;
        let mut s = TcpStream::connect_timeout(&addr, Duration::from_secs(2)).map_err(|e| format!("not answering on {}:{} ({e})", self.host, self.port))?;
        s.set_read_timeout(Some(timeout)).ok();
        s.set_write_timeout(Some(Duration::from_secs(2))).ok();
        let req = format!(
            "GET {path} HTTP/1.1\r\nHost: {}:{}\r\nX-API-Key: {}\r\nAccept: application/json\r\nConnection: close\r\n\r\n",
            self.host, self.port, self.key
        );
        s.write_all(req.as_bytes()).map_err(|e| e.to_string())?;
        let mut raw = Vec::new();
        s.read_to_end(&mut raw).map_err(|e| e.to_string())?;
        let split = raw.windows(4).position(|w| w == b"\r\n\r\n").ok_or("no answer")?;
        let head = String::from_utf8_lossy(&raw[..split]).to_string();
        let mut body = raw[split + 4..].to_vec();
        let status = head.split_whitespace().nth(1).unwrap_or("0").to_string();
        if status != "200" {
            return Err(format!("HTTP {status}"));
        }
        if head.to_ascii_lowercase().contains("transfer-encoding: chunked") {
            body = dechunk(&body);
        }
        serde_json::from_slice(&body).map_err(|e| e.to_string())
    }
}

fn dechunk(b: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut i = 0;
    while i < b.len() {
        let Some(end) = b[i..].windows(2).position(|w| w == b"\r\n") else { break };
        let size_str = String::from_utf8_lossy(&b[i..i + end]).to_string();
        let size = usize::from_str_radix(size_str.split(';').next().unwrap_or("0").trim(), 16).unwrap_or(0);
        i += end + 2;
        if size == 0 || i + size > b.len() {
            break;
        }
        out.extend_from_slice(&b[i..i + size]);
        i += size + 2;
    }
    out
}

/// Where Syncthing's GUI listens and its API key, from its config.xml.
fn syncthing_api(ctx: &Ctx) -> Result<Http, String> {
    let state = std::env::var("XDG_STATE_HOME").unwrap_or_else(|_| format!("{}/.local/state", ctx.home));
    let config = std::env::var("XDG_CONFIG_HOME").unwrap_or_else(|_| format!("{}/.config", ctx.home));
    let paths = [format!("{state}/syncthing/config.xml"), format!("{config}/syncthing/config.xml")];
    let text = paths.iter().find_map(|p| std::fs::read_to_string(p).ok()).ok_or("Syncthing is not set up for this user")?;
    let gui_start = text.find("<gui").ok_or("no <gui> section in its config")?;
    let gui = &text[gui_start..];
    let gui_end = gui.find("</gui>").unwrap_or(gui.len());
    let gui = &gui[..gui_end];
    if gui.contains("tls=\"true\"") {
        return Err("its web UI uses https, which this cannot read".into());
    }
    let tag = |t: &str| -> Option<String> {
        let a = gui.find(&format!("<{t}>"))? + t.len() + 2;
        let b = gui[a..].find(&format!("</{t}>"))? + a;
        Some(gui[a..b].trim().to_string())
    };
    let key = tag("apikey").ok_or("no API key in its config")?;
    let address = tag("address").unwrap_or_else(|| "127.0.0.1:8384".into());
    let (host, port) = address.rsplit_once(':').ok_or("bad GUI address")?;
    let host = host.trim_start_matches('[').trim_end_matches(']');
    let host = if host == "0.0.0.0" || host.is_empty() { "127.0.0.1" } else if host == "::" { "::1" } else { host };
    Ok(Http { host: host.to_string(), port: port.parse().map_err(|_| "bad GUI port")?, key })
}

pub fn syncthing_loop(ctx: Arc<Ctx>, emit: Emit) {
    let mut api: Option<Arc<Http>> = None;
    let mut events_started = false;
    let mut names: HashMap<String, String> = HashMap::new();
    let mut folders_cfg: Vec<Value> = Vec::new();
    let mut cfg_at: Option<Instant> = None;
    let mut status: HashMap<String, Value> = HashMap::new();
    let mut status_at: Option<Instant> = None;
    let mut my_id = String::new();
    let mut prev: HashMap<String, (u64, u64)> = HashMap::new();
    let mut prev_t: Option<Instant> = None;
    let mut fail_streak = 0u32;

    loop {
        if api.is_none() {
            match syncthing_api(&ctx) {
                Ok(h) => api = Some(Arc::new(h)),
                Err(e) => {
                    emit(Msg::Syncthing(Syncthing { ok: false, err: e, ..Default::default() }));
                    std::thread::sleep(Duration::from_secs(60));
                    continue;
                }
            }
        }
        let http = api.clone().unwrap();
        let t = Duration::from_secs(4);

        if cfg_at.map(|c| c.elapsed() > Duration::from_secs(60)).unwrap_or(true) {
            match http.get("/rest/config/devices", t) {
                Ok(v) => {
                    names = v
                        .as_array()
                        .cloned()
                        .unwrap_or_default()
                        .iter()
                        .map(|d| (util::field(d, "deviceID"), util::field(d, "name")))
                        .collect();
                    folders_cfg = http.get("/rest/config/folders", t).ok().and_then(|v| v.as_array().cloned()).unwrap_or_default();
                    my_id = http.get("/rest/system/status", t).map(|v| util::field(&v, "myID")).unwrap_or_default();
                    cfg_at = Some(Instant::now());
                    fail_streak = 0;
                }
                Err(e) => {
                    fail_streak += 1;
                    emit(Msg::Syncthing(Syncthing { ok: false, err: format!("Syncthing: {e}"), ..Default::default() }));
                    if fail_streak > 2 {
                        // The config may have changed (new key, new port).
                        api = None;
                    }
                    std::thread::sleep(Duration::from_secs(15));
                    continue;
                }
            }
        }
        if !events_started {
            events_started = true;
            let (h, e) = (http.clone(), emit.clone());
            std::thread::spawn(move || syncthing_events(h, e));
        }

        if status_at.map(|s| s.elapsed() > Duration::from_secs(4)).unwrap_or(true) {
            for f in &folders_cfg {
                let id = util::field(f, "id");
                if let Ok(v) = http.get(&format!("/rest/db/status?folder={}", urlencode(&id)), t) {
                    status.insert(id, v);
                }
            }
            status_at = Some(Instant::now());
        }

        let conns = http.get("/rest/system/connections", t).ok();
        let now = Instant::now();
        let dt = prev_t.map(|p| now.duration_since(p).as_secs_f64()).unwrap_or(0.0);
        prev_t = Some(now);
        let mut devices = Vec::new();
        let mut seen = HashMap::new();
        if let Some(map) = conns.as_ref().and_then(|c| c.get("connections")).and_then(|c| c.as_object()) {
            for (id, c) in map {
                if *id == my_id {
                    continue;
                }
                let inb = c.get("inBytesTotal").and_then(|x| x.as_u64()).unwrap_or(0);
                let outb = c.get("outBytesTotal").and_then(|x| x.as_u64()).unwrap_or(0);
                let (mut in_bps, mut out_bps) = (0.0, 0.0);
                if let Some((pi, po)) = prev.get(id) {
                    if dt > 0.0 {
                        in_bps = inb.saturating_sub(*pi) as f64 / dt;
                        out_bps = outb.saturating_sub(*po) as f64 / dt;
                    }
                }
                seen.insert(id.clone(), (inb, outb));
                devices.push(StDevice {
                    id: id.clone(),
                    name: names.get(id).cloned().unwrap_or_else(|| id.chars().take(7).collect()),
                    connected: c.get("connected").and_then(|x| x.as_bool()).unwrap_or(false),
                    paused: c.get("paused").and_then(|x| x.as_bool()).unwrap_or(false),
                    address: util::field(c, "address"),
                    in_total: inb,
                    out_total: outb,
                    in_bps,
                    out_bps,
                });
            }
        }
        prev = seen;
        devices.sort_by(|a, b| a.name.cmp(&b.name));

        let folders = folders_cfg
            .iter()
            .map(|f| {
                let id = util::field(f, "id");
                let s = status.get(&id).cloned().unwrap_or(Value::Null);
                let n = |k: &str| s.get(k).and_then(|x| x.as_u64()).unwrap_or(0);
                let paused = f.get("paused").and_then(|x| x.as_bool()).unwrap_or(false);
                StFolder {
                    label: { let l = util::field(f, "label"); if l.is_empty() { id.clone() } else { l } },
                    path: util::field(f, "path"),
                    state: if paused { "paused".into() } else { util::field(&s, "state") },
                    global_bytes: n("globalBytes"),
                    in_sync_bytes: n("inSyncBytes"),
                    need_bytes: n("needBytes"),
                    need_files: n("needFiles"),
                    errors: n("errors") + n("pullErrors"),
                    devices: f
                        .get("devices")
                        .and_then(|d| d.as_array())
                        .map(|a| {
                            a.iter()
                                .map(|d| util::field(d, "deviceID"))
                                .filter(|d| *d != my_id)
                                .map(|d| names.get(&d).cloned().unwrap_or(d))
                                .collect()
                        })
                        .unwrap_or_default(),
                    id,
                }
            })
            .collect();

        emit(Msg::Syncthing(Syncthing { ok: true, err: String::new(), devices, folders, config_only: false }));
        std::thread::sleep(Duration::from_secs(2));
    }
}

/// Each file as Syncthing starts and finishes it, from its event stream.
fn syncthing_events(http: Arc<Http>, emit: Emit) {
    let mut since: u64 = http
        .get("/rest/events?events=ItemStarted,ItemFinished&limit=1&timeout=1", Duration::from_secs(5))
        .ok()
        .and_then(|v| v.as_array().and_then(|a| a.last().cloned()))
        .and_then(|e| e.get("id").and_then(|x| x.as_u64()))
        .unwrap_or(0);
    loop {
        let path = format!("/rest/events?events=ItemStarted,ItemFinished&since={since}&timeout=30");
        match http.get(&path, Duration::from_secs(40)) {
            Ok(v) => {
                for e in v.as_array().cloned().unwrap_or_default() {
                    since = since.max(e.get("id").and_then(|x| x.as_u64()).unwrap_or(0));
                    let d = e.get("data").cloned().unwrap_or(Value::Null);
                    let kind = util::field(&e, "type");
                    emit(Msg::StItem(StItem {
                        folder: util::field(&d, "folder"),
                        item: util::field(&d, "item"),
                        action: util::field(&d, "action"),
                        phase: if kind == "ItemStarted" { "started".into() } else { "finished".into() },
                        error: util::field(&d, "error"),
                        ts: util::now(),
                    }));
                }
            }
            Err(_) => std::thread::sleep(Duration::from_secs(10)),
        }
    }
}

fn urlencode(s: &str) -> String {
    s.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => (b as char).to_string(),
            _ => format!("%{b:02X}"),
        })
        .collect()
}

// --- docker -------------------------------------------------------------------

pub struct DockerCollector {
    bin: Option<String>,
    retry_at: Option<Instant>,
}

impl DockerCollector {
    pub fn new() -> Self {
        DockerCollector { bin: util::which("docker").or_else(|| util::which("/run/current-system/sw/bin/docker")), retry_at: None }
    }

    pub fn sample(&mut self) -> Option<Docker> {
        let bin = self.bin.clone()?;
        if self.retry_at.map(|t| Instant::now() < t).unwrap_or(false) {
            return None;
        }
        let out = util::run_env(&bin, &["ps", "--format", "{{json .}}"], &[], Duration::from_secs(5));
        match out {
            Some((text, 0)) => {
                let containers = text
                    .lines()
                    .filter_map(|l| serde_json::from_str::<Value>(l).ok())
                    .map(|c| Container {
                        name: util::field(&c, "Names"),
                        image: util::field(&c, "Image"),
                        state: util::field(&c, "State"),
                        status: util::field(&c, "Status"),
                        ports: util::field(&c, "Ports"),
                    })
                    .collect();
                Some(Docker { ok: true, err: String::new(), containers })
            }
            _ => {
                // Not in the docker group, or no daemon: ask again in a while.
                self.retry_at = Some(Instant::now() + Duration::from_secs(300));
                Some(Docker { ok: false, err: "Docker cannot be asked as this user".into(), containers: Vec::new() })
            }
        }
    }
}

// --- sessions and keys ------------------------------------------------------------

pub fn sessions(ctx: &Ctx) -> Sessions {
    let mut items = Vec::new();
    let list = util::run("loginctl", &["list-sessions", "--json=short"], Duration::from_secs(4))
        .and_then(|o| serde_json::from_str::<Value>(&o).ok())
        .and_then(|v| v.as_array().cloned())
        .unwrap_or_default();
    let boot = boot_time();
    let clk = unsafe { libc::sysconf(libc::_SC_CLK_TCK) } as f64;
    for s in list {
        let class = util::field(&s, "class");
        // The service manager's own sessions are not logins.
        if class.starts_with("manager") {
            continue;
        }
        let id = util::field(&s, "session");
        let props = util::run(
            "loginctl",
            &["show-session", &id, "-p", "Remote", "-p", "RemoteHost", "-p", "Service", "-p", "State", "-p", "Type"],
            Duration::from_secs(4),
        )
        .unwrap_or_default();
        let prop = |k: &str| props.lines().find_map(|l| l.strip_prefix(&format!("{k}=")).map(String::from)).unwrap_or_default();
        let leader = s.get("leader").and_then(|x| x.as_u64()).unwrap_or(0);
        let since = std::fs::read_to_string(format!("/proc/{leader}/stat")).ok().and_then(|st| {
            let close = st.rfind(')')?;
            let start: f64 = st[close + 1..].split_whitespace().nth(19)?.parse().ok()?;
            Some(boot + start / if clk > 0.0 { clk } else { 100.0 })
        });
        items.push(Session {
            id,
            user: util::field(&s, "user"),
            remote: prop("Remote") == "yes",
            from: prop("RemoteHost"),
            service: prop("Service"),
            tty: util::field(&s, "tty"),
            seat: util::field(&s, "seat"),
            class,
            state: prop("State"),
            since,
        });
    }

    let mut keys = Vec::new();
    for path in [format!("{}/.ssh/authorized_keys", ctx.home), format!("/etc/ssh/authorized_keys.d/{}", ctx.user)] {
        if let Ok(meta) = std::fs::metadata(&path) {
            let count = std::fs::read_to_string(&path)
                .map(|t| t.lines().filter(|l| !l.trim().is_empty() && !l.trim_start().starts_with('#')).count() as u32)
                .unwrap_or(0);
            let mtime = meta.modified().ok().and_then(|m| m.duration_since(std::time::UNIX_EPOCH).ok()).map(|d| d.as_secs_f64()).unwrap_or(0.0);
            keys.push(KeyFile { path, count, mtime });
        }
    }
    Sessions { items, keys }
}

fn boot_time() -> f64 {
    std::fs::read_to_string("/proc/stat")
        .unwrap_or_default()
        .lines()
        .find_map(|l| l.strip_prefix("btime ").and_then(|v| v.trim().parse().ok()))
        .unwrap_or(0.0)
}
