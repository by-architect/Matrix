// units — this repo's systemd units (matrix-*, docker-matrix-*), system
// and user, every failed unit, and the matrix timers: what runs, what is
// mid-run, what broke, and what runs next.

use std::time::{Duration, Instant};

use serde_json::Value;

use crate::proto::{Timer, Unit, Units};
use crate::util;

pub struct UnitCollector {
    timers: Vec<Timer>,
    timers_at: Option<Instant>,
}

const LIMIT: Duration = Duration::from_secs(5);

fn systemctl(user: bool, args: &[&str]) -> Option<Value> {
    let mut a: Vec<&str> = Vec::new();
    if user {
        a.push("--user");
    }
    a.extend_from_slice(args);
    let out = util::run("systemctl", &a, LIMIT)?;
    serde_json::from_str(&out).ok()
}

fn list(user: bool, args: &[&str]) -> Vec<Unit> {
    let mut a = vec!["list-units", "-o", "json", "--no-pager", "--plain"];
    a.extend_from_slice(args);
    let scope = if user { "user" } else { "system" };
    systemctl(user, &a)
        .and_then(|v| v.as_array().cloned())
        .unwrap_or_default()
        .iter()
        .map(|u| Unit {
            unit: util::field(u, "unit"),
            scope: scope.into(),
            active: util::field(u, "active"),
            sub: util::field(u, "sub"),
            desc: util::field(u, "description"),
            since: None,
        })
        .filter(|u| !u.unit.is_empty())
        .collect()
}

/// When each activating unit left "inactive": how long it has been at it.
fn since(user: bool, units: &mut [Unit]) {
    let names: Vec<String> = units.iter().filter(|u| u.active == "activating").map(|u| u.unit.clone()).collect();
    if names.is_empty() {
        return;
    }
    let mut a: Vec<&str> = Vec::new();
    if user {
        a.push("--user");
    }
    a.extend_from_slice(&["show", "--timestamp=unix", "-p", "Id", "-p", "InactiveExitTimestamp"]);
    for n in &names {
        a.push(n);
    }
    let Some(out) = util::run("systemctl", &a, LIMIT) else { return };
    let mut id = String::new();
    for line in out.lines() {
        if let Some(v) = line.strip_prefix("Id=") {
            id = v.to_string();
        } else if let Some(v) = line.strip_prefix("InactiveExitTimestamp=") {
            let t = v.trim_start_matches('@').parse::<f64>().ok();
            if let Some(u) = units.iter_mut().find(|u| u.unit == id) {
                u.since = t;
            }
        }
    }
}

fn timers(user: bool) -> Vec<Timer> {
    let scope = if user { "user" } else { "system" };
    let usec = |v: &Value, k: &str| v.get(k).and_then(|x| x.as_f64()).filter(|x| *x > 0.0).map(|x| x / 1e6);
    systemctl(user, &["list-timers", "-o", "json", "--all", "--no-pager", "matrix-*"])
        .and_then(|v| v.as_array().cloned())
        .unwrap_or_default()
        .iter()
        .map(|t| Timer {
            unit: util::field(t, "unit"),
            activates: util::field(t, "activates"),
            scope: scope.into(),
            next: usec(t, "next"),
            last: usec(t, "last"),
        })
        .collect()
}

impl UnitCollector {
    pub fn new() -> Self {
        UnitCollector { timers: Vec::new(), timers_at: None }
    }

    pub fn sample(&mut self) -> Units {
        let mut sys = list(false, &["--all", "matrix-*", "docker-matrix-*"]);
        let mut user = list(true, &["--all", "matrix-*"]);
        since(false, &mut sys);
        since(true, &mut user);
        let mut units: Vec<Unit> = sys.into_iter().chain(user).filter(|u| u.unit.ends_with(".service")).collect();
        units.sort_by(|a, b| a.unit.cmp(&b.unit));

        let mut failed = list(false, &["--state=failed"]);
        failed.extend(list(true, &["--state=failed"]));

        if self.timers_at.map(|t| t.elapsed() > Duration::from_secs(15)).unwrap_or(true) {
            let mut t = timers(false);
            t.extend(timers(true));
            self.timers = t;
            self.timers_at = Some(Instant::now());
        }
        Units { units, failed, timers: self.timers.clone() }
    }
}
