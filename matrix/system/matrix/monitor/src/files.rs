// A panel needs the machine running a job and both endpoints. A laptop can
// start a copy from one remote machine to another without owning either path.
use std::io::{self, Write};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use crate::config::Fleet;
use crate::hub::{Event, Hub, LinkState, Mode};
use crate::proto::{FctOp, Msg, Rec};
use crate::util::field;

fn endpoint(fleet: &Fleet, owner: &str, path: &str) -> String {
    let remote = if let Some(rest) = path.strip_prefix("/mnt/ssh-") {
        rest.split('/').next()
    } else if let Some((_, rest)) = path.split_once("/matrix-path-picker/machines/") {
        rest.split('/').next()
    } else if let Some((scheme, rest)) = path.split_once("://") {
        if !matches!(scheme, "ssh" | "sftp" | "scp" | "rsync") {
            return if scheme == "file" { owner.into() } else { "web".into() };
        }
        rest.split('/').next()
    } else if path.starts_with("magnet:") {
        return "web".into();
    } else {
        path.split_once(':').map(|(host, _)| host).filter(|host| !host.contains('/'))
    };
    let Some(remote) = remote else { return owner.into() };
    let login = remote.rsplit('@').next().unwrap_or_default();
    let name = login.split(':').next().unwrap_or_default();
    if let Some(i) = fleet.by_name(name).or_else(|| fleet.by_ip(name)) {
        return fleet.devices[i].name.clone();
    }
    if name.is_empty() || name.parse::<std::net::IpAddr>().is_ok() || !name.chars().all(|c| c.is_ascii_alphanumeric() || "-_.".contains(c)) {
        return "remote".into();
    }
    name.chars().take(64).collect()
}

fn basename(path: &str) -> String {
    if path.contains("://") || path.starts_with("magnet:") {
        return String::new();
    }
    let path = path.split(['?', '#']).next().unwrap_or_default().trim_end_matches('/');
    let leaf = path.rsplit('/').next().unwrap_or_default();
    let name = if path.contains('/') { leaf } else { leaf.rsplit(':').next().unwrap_or_default() };
    name.chars().filter(|c| !c.is_control()).take(128).collect()
}

fn operation(fleet: &Fleet, owner: &str, op: &FctOp) -> Value {
    let from = endpoint(fleet, owner, &op.source);
    let to = endpoint(fleet, owner, &op.target);
    let file = [&op.current_file, &op.source, &op.target].into_iter()
        .map(|s| basename(s)).find(|s| !s.is_empty()).unwrap_or_default();
    // Native scp and some downloads report no percentage at all.
    let percent = if op.percent > 0.0 {
        Some(op.percent.min(100.0))
    } else if op.bytes_total > 0 {
        Some((100.0 * op.bytes_done as f64 / op.bytes_total as f64).min(100.0))
    } else {
        None
    };
    json!({"host":owner, "from":from, "to":to, "file":file, "command":op.command,
           "percent":percent, "rate":op.rate, "eta":op.eta})
}

fn change(fleet: &Fleet, owner: &str, rec: &Rec) -> Option<Value> {
    if rec.backlog || !matches!(rec.kind.as_str(), "file" | "file-changes" | "file-watch") {
        return None;
    }
    let r = &rec.r;
    let status = field(r, "status");
    if matches!(status.as_str(), "started" | "running") {
        return None;
    }
    let command = if rec.kind == "file-watch" {
        let data = field(r, "data");
        data.split_whitespace().find_map(|w| w.strip_prefix("action=")).unwrap_or("changed").to_owned()
    } else {
        field(r, "command")
    };
    let op = FctOp { command, source: field(r, "source"), target: field(r, "target"),
                     current_file: field(r, "name"), ..Default::default() };
    let mut item = operation(fleet, owner, &op);
    item["status"] = json!(status);
    Some(item)
}

#[derive(Clone, Default)]
struct Host {
    active: Vec<Value>,
    updated: Option<Instant>,
    recent: Option<(Instant, Value)>,
}

impl Host {
    fn receive(&mut self, fleet: &Fleet, event: Event, now: Instant) {
        match event {
            Event::Msg(i, Msg::Ops(ops)) => {
                let owner = &fleet.devices[i].name;
                self.active = ops.items.iter().filter(|op| matches!(op.status.as_str(), "" | "running" | "started"))
                    .map(|op| operation(fleet, owner, op)).collect();
                self.updated = Some(now);
            }
            Event::Msg(i, Msg::Rec(rec)) => {
                if let Some(item) = change(fleet, &fleet.devices[i].name, &rec) {
                    self.recent = Some((now, item));
                }
            }
            Event::Link(_, LinkState::Lost(_) | LinkState::Connecting) => *self = Self::default(),
            _ => {}
        }
    }
}

fn snapshot(hosts: &[Host], now: Instant) -> Value {
    let mut active: Vec<&Value> = Vec::new();
    let mut changes = Vec::new();
    for h in hosts {
        if h.updated.is_some_and(|t| now.duration_since(t) < Duration::from_secs(8)) {
            active.extend(&h.active);
        }
        if let Some((at, item)) = &h.recent {
            if now.duration_since(*at) < Duration::from_secs(4) {
                changes.push(item);
            }
        }
    }
    json!({"running":active, "changes":changes})
}

pub fn stream(fleet: Fleet, mode: Mode) {
    let mut hosts = vec![Host::default(); fleet.devices.len()];
    let (hub, rx) = Hub::files(&fleet, mode);
    let mut out = io::stdout().lock();
    loop {
        let until = Instant::now() + Duration::from_millis(500);
        while Instant::now() < until {
            let Ok(event) = rx.recv_timeout(until.saturating_duration_since(Instant::now())) else { break };
            let i = match &event { Event::Msg(i, _) | Event::Link(i, _) => *i };
            hosts[i].receive(&fleet, event, Instant::now());
        }
        if writeln!(out, "{}", snapshot(&hosts, Instant::now())).and_then(|_| out.flush()).is_err() {
            break;
        }
    }
    hub.shutdown();
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::proto::Ops;

    #[test]
    fn relay_has_three_distinct_machines_and_no_private_paths() {
        let op = FctOp {
            command: "scp".into(), source: "sam@100.64.0.13:/private/file name.txt".into(),
            target: "mjolnir:/home/riley/".into(), ..Default::default()
        };
        let item = operation(&crate::demo::fleet(), "nebuchadnezzar", &op);
        assert_eq!(item["host"], "nebuchadnezzar");
        assert_eq!(item["from"], "logos");
        assert_eq!(item["to"], "mjolnir");
        assert_eq!(item["file"], "file name.txt");
        assert!(item["percent"].is_null());
        assert!(!item.to_string().contains("private"));
    }

    #[test]
    fn local_mounts_downloads_and_ssh_urls() {
        let fleet = crate::demo::fleet();
        for path in ["/mnt/ssh-logos/a", "/run/user/1/matrix-path-picker/machines/logos/a",
                     "ssh://casey@logos:2422/a", "logos::Music/song"] {
            assert_eq!(endpoint(&fleet, "here", path), "logos");
        }
        assert_eq!(endpoint(&fleet, "here", "./a:b"), "here");
        let op = FctOp { source: "https://example.invalid/key?token=secret".into(), target: "/music/song".into(),
                         bytes_total: 200, bytes_done: 52, ..Default::default() };
        let item = operation(&fleet, "here", &op);
        assert_eq!(item["file"], "song");
        assert_eq!(item["percent"], 26.0);
        assert!(!item.to_string().contains("secret"));
    }

    #[test]
    fn jobs_clear_on_completion_disconnect_or_timeout() {
        let fleet = crate::demo::fleet();
        let mut hosts = vec![Host::default(); 2];
        let now = Instant::now();
        let job = || Event::Msg(1, Msg::Ops(Ops { items: vec![FctOp::default()] }));
        for event in [Event::Msg(1, Msg::Ops(Ops::default())), Event::Link(1, LinkState::Lost("offline".into()))] {
            hosts[1].receive(&fleet, job(), now);
            assert_eq!(snapshot(&hosts, now)["running"][0]["host"], "mjolnir");
            assert_eq!(snapshot(&hosts, now + Duration::from_secs(9))["running"], json!([]));
            hosts[1].receive(&fleet, event, now);
            assert_eq!(snapshot(&hosts, now)["running"], json!([]));
        }
    }

    #[test]
    fn only_new_changes_show_briefly() {
        let fleet = crate::demo::fleet();
        let mut rec = Rec { kind:"file-watch".into(), backlog:true,
            r:json!({"data":"action=created pid=123", "target":"/a/b.txt", "status":"success"}) };
        assert!(change(&fleet, "here", &rec).is_none());
        rec.backlog = false;
        let mut hosts = [Host::default()];
        let now = Instant::now();
        hosts[0].receive(&fleet, Event::Msg(0, Msg::Rec(rec)), now);
        assert_eq!(snapshot(&hosts, now)["changes"][0]["command"], "created");
        assert_eq!(snapshot(&hosts, now + Duration::from_secs(4))["changes"], json!([]));
    }
}
