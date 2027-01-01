// Local JSON lines for a desktop panel. Never start the fleet hub here.
use std::io::{self, Write};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use crate::agent::{Ctx, commands::matrix_json, net, procs::ProcCollector, sys};
use crate::config::Fleet;
use crate::{proto, state, util};

fn worker_job(current: &str, pid: &str) -> Option<Value> {
    // The worker leaves its last log in current even after it exits.
    if pid.trim().parse::<u32>().ok()? == 0 {
        return None;
    }
    let mut lines = current.lines().skip(1);
    let action = lines.next()?;
    let target = lines.next()?.trim();
    if target.is_empty() || !matches!(action, "build" | "update" | "security-update" | "clean") {
        return None;
    }
    Some(json!({"action": action, "target": target}))
}

fn build(dir: &Path) -> Option<Value> {
    let socket = dir.join("worker.sock");
    if !socket.exists() {
        return None;
    }
    // Same private server and pane as build_pid in build-script.nix.
    let args = ["-S", socket.to_str()?, "-f", "/dev/null", "display-message", "-p", "-t", "matrix:", "#{pane_pid}"];
    let (pid, code) = util::run_env("tmux", &args, &[("TMUX", "")], Duration::from_secs(1))?;
    if code != 0 {
        return None;
    }
    worker_job(&std::fs::read_to_string(dir.join("current")).ok()?, &pid)
}

// Match security_schedule in build-script.nix. This reader never takes the
// worker lock or removes expired markers. A missing file means no pause.
fn security_updates(marker: io::Result<String>, now: u64) -> Value {
    let deadline = match marker {
        Err(e) if e.kind() == io::ErrorKind::NotFound => Some(0),
        Err(_) => None,
        Ok(text) => text.split_once('\n').and_then(|(line, _)| {
            let value = line.trim_matches([' ', '\t']);
            if value.len() > 14 || value.starts_with('0') || !value.bytes().all(|c| c.is_ascii_digit()) {
                return None;
            }
            value.parse::<u64>().ok()
        }),
    };
    json!({"paused": deadline.map(|t| t > now), "until": deadline.filter(|&t| t > now)})
}

fn voice(v: &Value) -> Option<Value> {
    if !v["voice"].as_bool()? {
        return None;
    }
    let other = |name: &str| !name.is_empty() && Some(name) != v["host"].as_str();
    let from = v["listen"]["host"].as_str().filter(|s| other(s));
    let to: Vec<_> = v["away"]["to"].as_array().into_iter().flatten().filter_map(Value::as_str).filter(|s| other(s)).collect();
    Some(json!({"from": from, "to": to, "paused": !v["speakerPaused"].is_null() || !v["playersPaused"].is_null()}))
}

fn vpns(s: &proto::Sys) -> Vec<&str> {
    let mut names = Vec::new();
    let mut iface = "";
    if let Some(p) = s.privacy.as_ref().filter(|p| !p.vpn.is_empty()) {
        names.push(p.vpn.as_str());
        iface = &p.vpn_iface;
    }
    for n in &s.nets {
        if n.kind == "vpn" && !n.addrs.is_empty() && n.name != iface {
            names.push(&n.name);
        }
    }
    names
}

fn wifi(ctx: &Ctx, fleet: &Fleet) -> Option<Vec<Value>> {
    let mut names: Vec<_> = net::connected_wifi()?.into_values().collect();
    if names.is_empty() {
        return Some(Vec::new());
    }
    names.sort();
    names.dedup();
    let known = matrix_json(ctx, &["security", "network", "wifi", "--json"], 3).ok();
    let rows = known.as_ref().and_then(Value::as_array).map(Vec::as_slice);
    Some(names.iter().map(|ssid| json!({"ssid": ssid, "trusted": state::wifi_trust(fleet, ssid, rows)})).collect())
}

#[derive(Default)]
struct Slow {
    voice: Option<Value>,
    wifi: Option<Vec<Value>>,
    disks: Vec<proto::Disk>,
}

pub fn stream() {
    let ctx = Ctx::detect();
    let state_dir = Path::new(&ctx.home).join(".local/state/matrix");
    let builds = state_dir.join("builds");
    let security_marker = builds.join("security-paused-until");
    let automatic = std::env::var("MATRIX_SECURITY_UPDATES_ENABLED").as_deref() != Ok("false");
    let host = ctx.host.clone();
    let readings = Arc::new(Mutex::new(Slow::default()));
    let writer = readings.clone();
    // NetworkManager and local Matrix helpers may take longer than one CPU sample.
    std::thread::spawn(move || {
        let fleet = Fleet::load();
        loop {
            let voice = matrix_json(&ctx, &["voice", "self", "state", "--json"], 3).ok().as_ref().and_then(voice);
            let next = Slow { voice, wifi: wifi(&ctx, &fleet), disks: sys::disks() };
            *writer.lock().unwrap() = next;
            std::thread::sleep(Duration::from_secs(5));
        }
    });

    let mut system = sys::SysCollector::new();
    let mut processes = ProcCollector::new();
    let mut out = io::stdout().lock();
    loop {
        let start = Instant::now();
        let s = system.sample();
        let top = processes.sample(s.uptime, false).top;
        let busy: Vec<_> = top.iter().filter(|p| p.cpu > 0.0)
            .map(|p| json!({"pid": p.pid, "name": p.name, "cpu": p.cpu})).collect();
        let job = build(&builds);
        let security = automatic.then(|| security_updates(std::fs::read_to_string(&security_marker), util::now() as u64));
        let slow = readings.lock().unwrap();
        let line = json!({
            "host": host, "temperatures": {"cpu": s.temp, "gpu": s.gpu_temp, "battery": s.battery_temp},
            "paused": state_dir.join("sync-paused").try_exists().ok(), "build": job,
            "securityUpdates": security,
            "processes": busy, "vpn": vpns(&s), "wifi": slow.wifi, "voice": slow.voice, "disks": slow.disks
        });
        drop(slow);
        if writeln!(out, "{line}").and_then(|_| out.flush()).is_err() {
            return;
        }
        std::thread::sleep(Duration::from_secs(2).saturating_sub(start.elapsed()));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn security_pause_expires_at_the_deadline_even_if_the_file_is_still_there() {
        let clear = json!({"paused":false, "until":null});
        assert_eq!(security_updates(Err(io::ErrorKind::NotFound.into()), 100), clear);
        assert_eq!(security_updates(Ok("101\n".into()), 100), json!({"paused":true, "until":101}));
        assert_eq!(security_updates(Ok("101\n".into()), 101), clear);
        assert_eq!(security_updates(Ok("101\n".into()), 102), clear);
    }

    #[test]
    fn invalid_or_unreadable_security_pause_is_unknown() {
        let unknown = json!({"paused":null, "until":null});
        for value in ["", "101", "0\n", "0101\n", "-1\n", "bad\n", "123456789012345\n"] {
            assert_eq!(security_updates(Ok(value.into()), 100), unknown);
        }
        assert_eq!(security_updates(Err(io::ErrorKind::PermissionDenied.into()), 100), unknown);
    }

    #[test]
    fn only_live_workers_report_a_job_for_the_target() {
        for action in ["build", "update", "security-update", "clean"] {
            let log = format!("/log\n{action}\nphone\n");
            assert_eq!(worker_job(&log, "42\n"), Some(json!({"action": action, "target": "phone"})));
            assert_eq!(worker_job(&log, ""), None);
        }
        assert_eq!(worker_job("/log\nbuild\n", "42"), None);
        assert_eq!(worker_job("/log\nother\nhost", "42"), None);
    }

    #[test]
    fn voice_routes_exclude_local_playback_and_addresses() {
        let v = json!({"host":"here","voice":true,"away":{"to":["here","there"]},"playersPaused":{}});
        assert_eq!(voice(&v), Some(json!({"from":null,"to":["there"],"paused":true})));
        let v = json!({"voice":true,"listen":{"host":"there","address":"private"}});
        assert_eq!(voice(&v), Some(json!({"from":"there","to":[],"paused":false})));
        assert_eq!(voice(&json!({"voice":false})), None);
    }

    #[test]
    fn only_addressed_tunnels_count_and_the_shield_name_wins() {
        let mut s = proto::Sys::default();
        s.privacy = Some(proto::Privacy { vpn:"office".into(), vpn_iface:"wg0".into(), ..Default::default() });
        for name in ["wg0","tun0","tailscale0","wg1"] {
            s.nets.push(proto::Iface { name:name.into(), kind:sys::iface_kind(name).into(),
                addrs: if name == "wg1" { vec![] } else { vec!["address".into()] }, ..Default::default() });
        }
        assert_eq!(vpns(&s), ["office","tun0"]);
    }

    #[test]
    fn missing_trust_data_does_not_raise_an_alert() {
        let fleet = crate::demo::fleet();
        assert_eq!(state::wifi_trust(&fleet, "cafe", None), None);
        assert_eq!(state::wifi_trust(&fleet, "cafe", Some(&[])), Some(false));
        assert_eq!(state::wifi_trust(&fleet, "cafe", Some(&[json!({"wifi":"cafe","trusted":true})])), Some(true));
    }
}
