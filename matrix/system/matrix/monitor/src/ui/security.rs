// security — how exposed each machine is, from `matrix security shield`
// run on that machine by its own agent: every machine side by side on top
// (what `shield general` and `shield system` say; a NixOS release that is
// deprecated is red, one with a newer release yellow), then:
//   Inside      what failed at the machines themselves and between the ones
//               that trust each other: wrong passwords and PINs, refused
//               sudo and logins, apps refused root, each with when and who
//   Outside     who tried from anywhere else: off the tailnet, or a machine
//               on it that may not reach the one it tried. SSH, and the
//               ports, networks and Ethernet addresses recorded for knocks
//   No fix yet  for one machine (←/→): the packages with a known security
//               problem that no update fixes (`shield packages`), and why
//               automatic updates are stuck when they are, then recent fixes
// attempts.rs decides what is inside and outside. The ports are on the
// Network tab.

use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::text::{Line, Span};
use ratatui::widgets::Paragraph;
use serde_json::Value;

use crate::app::App;
use crate::attempts;
use crate::services;
use crate::state::{Role, State};
use crate::ui::theme::{self, t};
use crate::ui::widgets::*;
use crate::ui::{empty, fit, fit_note, frame, network, place};
use crate::util::{self, field};

pub const NAMES: [&str; 4] = ["Every machine", "Inside", "Outside", "No fix yet"];

pub fn draw(f: &mut Frame, area: Rect, app: &mut App, st: &mut State) {
    st.events();
    let st: &State = st;
    let n = st.hosts.len().max(1);
    app.host = app.host.min(n - 1);
    if app.zoom {
        panel(f, area, app, st, app.focus);
        return;
    }
    // The table takes what it needs, but leaves the lists room: then it scrolls.
    let table = (ROWS.len() as u16 + 3).min(area.height * 3 / 5);
    let [top, bottom] = Layout::vertical([Constraint::Length(table), Constraint::Min(0)]).areas(area);
    let [a, b, c] = Layout::horizontal([Constraint::Percentage(36), Constraint::Percentage(36), Constraint::Percentage(28)]).areas(bottom);
    for (k, r) in [(0, top), (1, a), (2, b), (3, c)] {
        let r = place(app, k, r);
        panel(f, r, app, st, k);
    }
}

fn panel(f: &mut Frame, area: Rect, app: &mut App, st: &State, k: usize) {
    match k {
        0 => compare(f, area, app, st),
        1 => inside(f, area, app, st),
        2 => outside(f, area, app, st),
        _ => unfixed(f, area, app, st),
    }
}

fn general(st: &State, i: usize) -> Option<&Value> {
    st.hosts[i].shield.data.as_ref().and_then(|d| d.get("general"))
}

fn g_str(v: &Value, path: &[&str]) -> String {
    let mut cur = v;
    for p in path {
        match cur.get(p) {
            Some(x) => cur = x,
            None => return String::new(),
        }
    }
    match cur {
        Value::String(s) => s.clone(),
        Value::Null => String::new(),
        x => x.to_string(),
    }
}

/// One row of the comparison for one machine: (role, words).
fn cell(row: &str, g: &Value, h: &crate::state::HostState, shield: &Value, release: Option<(Role, String)>) -> (Role, String) {
    let b = |p: &[&str]| g_str(g, p) == "true";
    let android = g_str(g, &["platform"]) == "android";
    let a = |k: &str| g_str(g, &["android", k]);
    // A phone has none of these; said once, plainly, rather than as faults.
    if android && matches!(row, "file watching" | "antivirus" | "docker" | "accounts") {
        return (Role::Muted, "not on a phone".into());
    }
    // `shield system`: the machine itself.
    let sys = shield.get("system").filter(|s| s.is_object());
    let fact = |k: &str| sys.map(|s| field(s, k)).unwrap_or_default();
    let words = |k: &str| -> Option<Vec<String>> { Some(sys?.get(k)?.as_array()?.iter().filter_map(|x| x.as_str().map(String::from)).collect()) };
    let unknown = || (Role::Muted, "not known".to_string());
    match row {
        "system" => {
            if android {
                return (Role::Ok, format!("Android {}", a("release")));
            }
            let Some(he) = &h.hello else { return (Role::Muted, "—".into()) };
            let (r, note) = release.unwrap_or((Role::Ok, String::new()));
            return (r, format!("{} {note}", crate::state::os_name(&he.os)).trim_end().to_string());
        }
        "generation" => {
            let n = Some(fact("generation")).filter(|n| !n.is_empty()).or_else(|| h.hello.as_ref().map(|x| x.generation.clone())).unwrap_or_default();
            if n.is_empty() {
                return unknown();
            }
            let built = if android { g.get("android").and_then(|x| x.get("builtAt")) } else { sys.and_then(|x| x.get("generationTime")) };
            let mut text = n;
            if let Some(t) = built.and_then(|t| t.as_f64()) {
                text += &format!(", built {}", util::ago(t));
            }
            if fact("rebootNeeded") == "true" {
                return (Role::Warn, format!("{text}, needs a reboot"));
            }
            return (Role::Ok, text);
        }
        "packages" => {
            if android {
                let Some(days) = a("patchDays").parse::<i64>().ok().filter(|d| *d >= 0) else { return unknown() };
                return (if days <= 90 { Role::Ok } else if days <= 180 { Role::Warn } else { Role::Fail }, format!("security patch {days} days old"));
            }
            let Some(date) = sys.and_then(|x| x.get("packagesDate")).and_then(|x| x.as_f64()) else { return unknown() };
            let days = ((util::now() - date) / 86400.0).max(0.0) as i64;
            return (if days > 60 { Role::Warn } else { Role::Ok }, format!("{days} days old ({})", fact("version")));
        }
        "no fix yet" => {
            if android {
                return (Role::Muted, "not checked on a phone".into());
            }
            let Some(info) = shield.get("packages") else {
                return (Role::Warn, "report unavailable".into());
            };
            let checked = info.get("checked").and_then(Value::as_f64).is_some();
            let (open, held) = open_packages(shield);
            let worst = open.iter().map(|p| score_of(p)).fold(0.0, f64::max);
            let mut text = match open.len() {
                _ if !checked => "not checked yet".to_string(),
                0 if !held.is_empty() => format!("{} held back", held.len()),
                0 => "nothing".to_string(),
                1 if worst == 0.0 => "1 package, no score".to_string(),
                1 => format!("1 package, severity {worst:.1}"),
                n if worst == 0.0 => format!("{n} packages, no score"),
                n => format!("{n} packages, worst {worst:.1}"),
            };
            if stuck(shield).is_some() {
                text += ", updates stuck";
                return (Role::Fail, text);
            }
            if checked && info.get("current") == Some(&Value::Bool(false)) {
                return (Role::Warn, format!("previous system, {text}"));
            }
            return (if !checked { Role::Muted } else if open.is_empty() && held.is_empty() { Role::Ok } else if worst >= 9.0 { Role::Fail } else { Role::Warn }, text);
        }
        "failed services" => {
            // The live list knows at once when one is fixed.
            let failed: Vec<String> = if h.units_at > 0.0 {
                h.units.failed.iter().map(|u| services::name(&u.unit)).collect()
            } else {
                let Some(list) = words("failedUnits") else { return unknown() };
                list.iter().map(|u| services::name(u)).collect()
            };
            return if failed.is_empty() { (Role::Ok, "none".into()) } else { (Role::Fail, failed.join(", ")) };
        }
        "disk" => {
            return match if android { a("encrypted") } else { fact("diskEncrypted") }.as_str() {
                "true" => (Role::Ok, "encrypted".into()),
                "false" => (Role::Warn, "NOT encrypted".into()),
                _ => unknown(),
            };
        }
        "secure boot" => {
            return match if android { a("verifiedBoot") } else { fact("secureBoot") }.as_str() {
                "" => unknown(),
                "green" => (Role::Ok, "verified boot green".into()),
                state if android => (Role::Warn, format!("verified boot {state}")),
                "on" => (Role::Ok, "on".into()),
                "off" => (Role::Warn, "off: any boot loader would start".into()),
                other => (Role::Muted, other.to_string()),
            };
        }
        "root, no pass" => {
            if android {
                let apps: Vec<String> = g.get("android").and_then(|x| x.get("rootApps")).and_then(|x| x.as_array()).into_iter().flatten().filter_map(|x| x.as_str().map(String::from)).collect();
                return if apps.is_empty() { (Role::Ok, "no app".into()) } else { (if apps.len() > 3 { Role::Warn } else { Role::Info }, apps.join(", ")) };
            }
            return match words("passwordlessSudo") {
                None => unknown(),
                Some(rules) if rules.is_empty() => (Role::Ok, "nothing".into()),
                Some(rules) => (Role::Info, root_words(&rules, &h.dev.name)),
            };
        }
        "accounts" => return words("accounts").map_or_else(unknown, |a| (Role::Info, a.join(", "))),
        "root & admin" => {
            if android {
                let apps: Vec<String> = g.get("android").and_then(|x| x.get("rootApps")).and_then(|x| x.as_array()).map(|v| v.iter().filter_map(|s| s.as_str().map(String::from)).collect()).unwrap_or_default();
                let selinux = a("selinux");
                let r = if selinux != "Enforcing" && !selinux.is_empty() { Role::Fail } else if apps.len() > 3 { Role::Warn } else { Role::Ok };
                return (r, format!("Magisk {}, root for {} apps, SELinux {}", a("magisk"), apps.len(), selinux.to_lowercase()));
            }
            let uses = shield.get("sudo").and_then(|s| s.get("uses")).and_then(|u| u.as_array()).cloned().unwrap_or_default();
            let refused = uses.iter().filter(|u| u.get("ok").and_then(|x| x.as_bool()) == Some(false)).count();
            return if uses.is_empty() {
                (Role::Ok, "sudo not used this week".into())
            } else if refused > 0 {
                (Role::Warn, format!("sudo {}× this week, {refused} refused", uses.len()))
            } else {
                (Role::Ok, format!("sudo {}× this week", uses.len()))
            };
        }
        "firewall" if android => return (Role::Muted, "none on Android: see ports".into()),
        "watchers" if android => {
            let ws = g.get("watchers").and_then(|w| w.as_array()).cloned().unwrap_or_default();
            let bad: Vec<String> = ws.iter().filter(|w| field(w, "state") == "failed").map(|w| field(w, "unit")).collect();
            return if bad.is_empty() { (Role::Ok, format!("{} Nixup services fine", ws.len())) } else { (Role::Fail, format!("failed: {}", bad.join(", "))) };
        }
        "tor" if android => return (Role::Muted, "not on a phone".into()),
        "vpn" if android => {
            return match g_str(g, &["vpn", "mode"]).as_str() {
                "app" => (Role::Ok, format!("an app's VPN ({})", g_str(g, &["vpn", "interface"]))),
                _ => (Role::Muted, "no VPN app on".into()),
            };
        }
        "ssh server" if android => {
            let state = g_str(g, &["ssh", "state"]);
            let listen = g_str(g, &["ssh", "listen"]);
            let ports = g.get("ssh").and_then(|s| s.get("ports")).and_then(|p| p.as_array()).map(|a| a.iter().map(|x| x.to_string()).collect::<Vec<_>>().join(",")).unwrap_or_default();
            let where_ = if listen.starts_with("127.") { "tailnet only" } else { "every network" };
            return if state != "active" {
                (Role::Fail, format!("sshd {state}"))
            } else if b(&["ssh", "passwordLogin"]) {
                (Role::Warn, format!("port {ports}, {where_}, passwords on"))
            } else {
                (Role::Ok, format!("port {ports}, {where_}, keys only"))
            };
        }
        "logins, 24h" if android => {
            let acc = g_str(g, &["logins24h", "accepted"]);
            let fl = g_str(g, &["logins24h", "failed"]);
            return (Role::Ok, format!("{acc} in, {fl} refused (log)"));
        }
        _ => {}
    }
    match row {
        "firewall" => {
            if b(&["firewall", "enabled"]) {
                let state = g_str(g, &["firewall", "state"]);
                if state == "active" { (Role::Ok, "on".into()) } else { (Role::Fail, format!("on, but {state}")) }
            } else {
                (Role::Fail, "OFF".into())
            }
        }
        "open ports" => {
            let open = crate::state::open_ports(g);
            let listening = g_str(g, &["ports", "listening"]);
            if open.is_empty() { (Role::Ok, format!("only tailscale's ({listening} listen)")) } else { (Role::Warn, open.join(", ")) }
        }
        "ssh server" => {
            if !b(&["ssh", "enabled"]) {
                return (Role::Muted, "not set up".into());
            }
            let ports = g.get("ssh").and_then(|s| s.get("ports")).and_then(|p| p.as_array()).map(|a| a.iter().map(|x| x.to_string()).collect::<Vec<_>>().join(",")).unwrap_or_default();
            let pw = b(&["ssh", "passwordLogin"]);
            let state = g_str(g, &["ssh", "state"]);
            if state != "active" {
                (Role::Fail, format!("{state}"))
            } else if pw {
                (Role::Warn, format!("port {ports}, passwords on"))
            } else {
                (Role::Ok, format!("port {ports}, keys only"))
            }
        }
        "logins, 24h" => match g.get("logins24h") {
            None | Some(Value::Null) => (Role::Muted, "cannot read".into()),
            Some(l) => {
                let of = l.get("outsideFailed").and_then(|x| x.as_u64()).unwrap_or(0);
                let acc = l.get("accepted").and_then(|x| x.as_u64()).unwrap_or(0);
                let fl = l.get("failed").and_then(|x| x.as_u64()).unwrap_or(0);
                if of > 0 { (Role::Fail, format!("{of} bad from outside")) } else { (Role::Ok, format!("{acc} in, {fl} refused")) }
            }
        },
        "vpn" => match g_str(g, &["vpn", "state"]).as_str() {
            "" | "none" => (Role::Muted, "not set up".into()),
            "on" => (Role::Ok, g_str(g, &["vpn", "name"])),
            "connecting" => (Role::Warn, format!("{} connecting", g_str(g, &["vpn", "name"]))),
            "blocked" => (Role::Warn, "VPN off, direct Wi-Fi blocked".into()),
            "missing" => (Role::Fail, "Proton profile missing".into()),
            "error" => (Role::Fail, "VPN check failed".into()),
            "off" => (Role::Muted, "off".into()),
            m => (Role::Warn, m.to_string()),
        },
        "tor" => match g_str(g, &["tor", "state"]).as_str() {
            "" | "none" => (Role::Muted, "not set up".into()),
            "on" => (Role::Ok, format!("on, {}", g_str(g, &["tor", "order"]))),
            "starting" => (Role::Warn, format!("starting {}%", g_str(g, &["tor", "bootstrap"]))),
            "off" => (Role::Muted, "off".into()),
            m => (Role::Fail, format!("{m}: nothing gets out")),
        },
        "tailscale" => {
            let state = g_str(g, &["tailscale", "state"]);
            match state.as_str() {
                "" => (Role::Muted, "not set up".into()),
                "Running" => {
                    let exit = g_str(g, &["tailscale", "exitNode"]);
                    (Role::Ok, if exit.is_empty() { g_str(g, &["tailscale", "ip"]) } else { format!("via {exit}") })
                }
                s => (Role::Fail, s.to_string()),
            }
        }
        "watchers" => {
            let ws = g.get("watchers").and_then(|w| w.as_array()).cloned().unwrap_or_default();
            if ws.is_empty() {
                return (Role::Muted, "none".into());
            }
            let bad: Vec<String> = ws.iter().filter(|w| field(w, "state") != "active").map(|w| field(w, "unit").replace("matrix-security-manager-", "").replace("-watch", "")).collect();
            if bad.is_empty() { (Role::Ok, format!("{} running", ws.len())) } else { (Role::Fail, format!("down: {}", bad.join(", "))) }
        }
        "file watching" => {
            let a = g_str(g, &["fileWatch", "auditd"]);
            let w = g_str(g, &["fileWatch", "fctWatch"]);
            if a == "off" && w == "off" {
                (Role::Muted, "off".into())
            } else if (a == "off" || a == "active") && (w == "off" || w == "active") {
                (Role::Ok, "fct-watch on".into())
            } else {
                (Role::Fail, format!("auditd {a}, fct-watch {w}"))
            }
        }
        "antivirus" => match g_str(g, &["antivirus"]).as_str() {
            "off" | "" => (Role::Muted, "none".into()),
            "active" => {
                let av = sys.and_then(|x| x.get("antivirus"));
                let found = av.and_then(|v| v.get("found7d")).and_then(|x| x.as_u64());
                let mut text = match found {
                    Some(0) => "clamav, nothing found".to_string(),
                    Some(n) => format!("clamav FOUND {n} this week"),
                    None => "clamav".to_string(),
                };
                if let Some(t) = av.and_then(|v| v.get("databaseTime")).and_then(|x| x.as_f64()) {
                    text += &format!(", list from {}", util::ago(t));
                }
                (if found.unwrap_or(0) > 0 { Role::Fail } else { Role::Ok }, text)
            }
            s => (Role::Fail, format!("clamav {s}")),
        },
        "docker" => {
            if !b(&["docker", "enabled"]) {
                return (Role::Muted, "no docker".into());
            }
            let p: Vec<String> = g.get("docker").and_then(|d| d.get("published")).and_then(|o| o.as_array()).map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect()).unwrap_or_default();
            if p.is_empty() { (Role::Ok, "publishes nothing".into()) } else { (Role::Warn, format!("publishes {}", p.join(", "))) }
        }
        _ => (Role::Muted, String::new()),
    }
}

/// The machine itself first, then who may do what on it, then its network.
const ROWS: [&str; 21] = [
    "system", "generation", "packages", "no fix yet", "failed services", "disk", "secure boot", "antivirus",
    "root & admin", "root, no pass", "accounts",
    "firewall", "open ports", "ssh server", "logins, 24h", "vpn", "tor", "tailscale", "docker", "watchers", "file watching",
];

/// The narrowest a machine's column stays readable.
const COLUMN: usize = 28;

fn compare(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let label_w = 16usize;
    // Inside the frame's border and padding, after the rows' names.
    let room = (area.width as usize).saturating_sub(4 + label_w);
    let shown = fit(st.hosts.len(), app.host, room, COLUMN);
    let col_w = (room / shown.len().max(1)).max(10);
    let mut about = fit_note(st, &shown, &|i| {
        let h = &st.hosts[i];
        general(st, i).is_some_and(|g| ROWS.iter().any(|row| cell(row, g, h, h.shield.data.as_ref().unwrap_or(&Value::Null), st.release(i)).0 == Role::Fail))
    });
    if about.is_empty() {
        about.push(muted("how exposed each one is, checked on itself "));
    }
    let hidden = (ROWS.len() + 3).saturating_sub(area.height as usize);
    if hidden > 0 {
        about.push(muted(format!("· {hidden} more rows with ↑↓ ")));
    }
    let block = frame(app, 0, "Every machine", about);
    let inner = block.inner(area);
    f.render_widget(block, area);
    let here = || st.hosts.iter().enumerate().take(shown.end).skip(shown.start);
    let mut head: Vec<Span> = vec![s(" ".repeat(label_w), th.fg)];
    for (i, h) in here() {
        let mark = if app.host == i { "▸ " } else { "  " };
        head.push(sb(util::pad(&format!("{mark}{}", h.dev.name), col_w), theme::host(i)));
    }
    // The machines' names stay while the rows below them scroll.
    let [names, body] = Layout::vertical([Constraint::Length(1), Constraint::Min(0)]).areas(inner);
    f.render_widget(Paragraph::new(Line::from(head)), names);
    let mut lines: Vec<Line> = Vec::new();
    for row in ROWS {
        let mut l: Vec<Span> = vec![dim(util::pad(row, label_w))];
        for (i, h) in here() {
            let text = match general(st, i) {
                Some(g) => {
                    let (r, words) = cell(row, g, h, h.shield.data.as_ref().unwrap_or(&Value::Null), st.release(i));
                    vec![s(format!("{} ", glyph_of(r)), theme::role(r)), s(format!("{} ", util::pad(&words, col_w.saturating_sub(3))), match r {
                        Role::Muted => th.muted,
                        Role::Fail => th.fail,
                        Role::Warn if row == "system" => th.warn,
                        _ => th.fg,
                    })]
                }
                None => {
                    let words = if row != "firewall" {
                        String::new()
                    } else if h.shield.pending() {
                        format!("{} checking", spinner(app.frame))
                    } else if let crate::hub::LinkState::Lost(why) = &h.link {
                        util::trunc(why, col_w - 1)
                    } else if !h.full() {
                        "needs the full agent".into()
                    } else if !h.shield.err.is_empty() {
                        util::trunc(&h.shield.err, col_w)
                    } else {
                        "waiting".into()
                    };
                    vec![muted(util::pad(&words, col_w))]
                }
            };
            l.extend(text);
        }
        lines.push(Line::from(l));
    }
    scrolled(f, body, app, 0, lines);
}

fn glyph_of(r: Role) -> &'static str {
    match r {
        Role::Ok => "●",
        Role::Warn => "◐",
        Role::Fail => "○",
        _ => "·",
    }
}

/// What failed at the machines themselves and between the trusted ones:
/// wrong passwords and PINs, refused sudo and logins, apps refused root.
fn inside(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let list = attempts::inside(st);
    let tries: usize = list.iter().map(|x| x.times).sum();
    let block = frame(app, 1, NAMES[1], vec![
        if tries > 0 { s(format!("{tries} failed "), th.fail) } else { s("nothing failed ", th.ok) },
        muted("· passwords, logins, root · 2 days "),
    ]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    if list.is_empty() {
        empty(f, inner, "No wrong password, refused login or refused root request.");
        return;
    }
    let w = inner.width as usize;
    let who_w = if app.zoom { 20 } else { 10 };
    let mut lines: Vec<Line> = Vec::new();
    for x in list.iter().take(500) {
        let what = if x.times > 1 { format!("{} ×{}", x.what, x.times) } else { x.what.clone() };
        lines.push(Line::from(vec![
            s("▌", theme::host(x.host)),
            s(util::pad(&super::short(st.name(x.host)), 11), theme::host(x.host)),
            s(format!("{} ", glyph(x.role)), theme::role(x.role)),
            muted(format!("{:<10}", util::when(x.at))),
            sb(format!("{} ", util::pad(&x.who, who_w)), th.fg),
            glow(util::trunc(&what, w.saturating_sub(25 + who_w)), x.arrived, if x.live { 8.0 } else { 0.0 }, th.warn, theme::role(x.role)),
        ]));
    }
    scrolled(f, inner, app, 1, lines);
}

/// SSH and older firewall records have no Ethernet header. A neighbour or
/// inventory match is a separate sighting, since DHCP can reassign addresses.
fn last_seen_mac(st: &State, o: &attempts::Outside) -> Option<String> {
    if !util::is_private(&o.ip) || util::is_tailnet(&o.ip) || o.links.iter().any(|l| !l.src_mac.is_empty()) {
        return None;
    }
    let h = &st.hosts[o.host];
    let mut neighbours = h.neigh.iter().filter(|n| n.ip == o.ip && !n.mac.is_empty()
        && (o.links.is_empty() || o.links.iter().any(|l| l.via == n.dev)));
    if let Some(n) = neighbours.next() {
        return neighbours.next().is_none().then(|| format!("neighbour MAC {} on {}", n.mac, n.dev));
    }
    let mut devices = h.shield.data.as_ref()?.get("devices")?.as_array()?.iter()
        .filter(|d| field(d, "ip") == o.ip && !field(d, "mac").is_empty());
    let d = devices.next()?;
    if devices.next().is_some() {
        return None;
    }
    let wifi = field(d, "wifi");
    let on = if wifi.is_empty() || wifi == network::CABLE { String::new() } else { format!(" on {wifi}") };
    Some(format!("last seen MAC {}{on}", field(d, "mac")))
}

/// Who tried from anywhere that is not trusted, on every machine: over SSH,
/// and at the ports the firewall keeps shut.
fn outside(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let list = attempts::outside(st);
    let block = frame(app, 2, NAMES[2], vec![
        if list.is_empty() { s("nobody ", th.ok) } else { s(format!("{} tried ", list.len()), th.fail) },
        muted("· SSH and port knocks · 7 days "),
    ]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    let w = inner.width as usize;
    let mut lines: Vec<Line> = Vec::new();
    if st.hosts.iter().all(|h| h.shield.data.is_none()) {
        lines.push(Line::from(muted("waiting for security-manager…")));
    } else if list.is_empty() {
        lines.push(Line::from(s("✓ nobody from outside knocked or tried to log in", th.ok)));
    }
    let networks = network::networks(st);
    for o in &list {
        let c = theme::role(o.role());
        let who = if o.who.is_empty() { o.ip.clone() } else { format!("{} ({})", o.who, o.ip) };
        let when = if o.last > 0.0 { util::ago(o.last) } else { "earlier".into() };
        let who_w = w.saturating_sub(12 + 20 + util::width(&when)).max(8);
        lines.push(Line::from(vec![
            s("▌", theme::host(o.host)),
            s(util::pad(&super::short(st.name(o.host)), 11), theme::host(o.host)),
            sb(util::pad(&who, who_w), c),
            dim(format!(" {:<18} ", o.place)),
            muted(when),
        ]));
        lines.push(Line::from(vec![
            s("▌", theme::host(o.host)),
            s(format!("  {} ", glyph(o.role())), c),
            s(util::trunc(&o.did(), w.saturating_sub(5)), th.fg),
        ]));
        let mut detail = |text: String| {
            for line in folded(&text, w.saturating_sub(5)) {
                lines.push(Line::from(vec![s("▌", theme::host(o.host)), dim(format!("    {line}"))]));
            }
        };
        for link in &o.links {
            let mut parts = Vec::new();
            if !link.dst.is_empty() {
                parts.push(format!("to {}", link.dst));
            }
            if !link.via.is_empty() {
                parts.push(format!("via {}", link.via));
            }
            // This card may have changed networks since the knock.
            if let Some(name) = networks.get(&(o.host, link.via.clone())).filter(|n| !n.is_empty()) {
                let name = if name == network::CABLE { "cable" } else { name.as_str() };
                parts.push(format!("· now {name}"));
            }
            detail(parts.join(" "));
            if !link.src_mac.is_empty() && !link.dst_mac.is_empty() {
                detail(format!("hop MAC {} → {}", link.src_mac, link.dst_mac));
            }
        }
        if let Some(seen) = last_seen_mac(st, o) {
            detail(seen);
        }
    }
    let deaf = attempts::deaf(st);
    if !deaf.is_empty() {
        lines.push(Line::from(""));
        let mut l = vec![s("! ", th.warn), dim("port knocks are not recorded until a rebuild on ")];
        l.extend(deaf.into_iter().map(|i| s(format!("{} ", st.name(i)), theme::host(i))));
        lines.push(Line::from(l));
    }
    scrolled(f, inner, app, 2, lines);
}

/// A panel's lines from where ↑/↓ left it, never past their end.
fn scrolled(f: &mut Frame, inner: Rect, app: &mut App, k: usize, lines: Vec<Line>) {
    let off = app.sel(k).min(lines.len().saturating_sub(inner.height as usize));
    app.set_sel(k, off);
    f.render_widget(Paragraph::new(lines).scroll((off as u16, 0)), inner);
}

/// A problem's severity, from the scanner's score of 0 to 10.
fn severity(score: f64) -> (&'static str, Role) {
    match score {
        s if s >= 9.0 => ("critical", Role::Fail),
        s if s >= 7.0 => ("high", Role::Fail),
        s if s >= 4.0 => ("medium", Role::Warn),
        s if s > 0.0 => ("low", Role::Info),
        _ => ("no score", Role::Muted),
    }
}

fn score_of(v: &Value) -> f64 {
    v.get("score").and_then(|s| s.as_f64()).unwrap_or(0.0)
}

/// A machine's packages with a known problem: the ones with no fix, and the
/// ones whose fix is out but was held back. Worst first, as they came.
fn open_packages(shield: &Value) -> (Vec<&Value>, Vec<&Value>) {
    let all = shield.get("packages").and_then(|p| p.get("packages")).and_then(|p| p.as_array());
    all.into_iter().flatten().partition(|p| p.get("held").and_then(|h| h.as_bool()) != Some(true))
}

/// Why the last security update of a machine failed, when it did: nothing is
/// installed by itself until that is put right.
fn stuck(shield: &Value) -> Option<String> {
    let run = shield.get("packages")?.get("run")?;
    (run.get("ok")?.as_bool() == Some(false)).then(|| field(run, "why"))
}

/// The packages of one machine (←/→) with a known security problem and no
/// fix to install yet: how bad, how many reports, since when. Full screen,
/// what each report says.
fn unfixed(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let h = &st.hosts[app.host];
    let none = Value::Null;
    let shield = h.shield.data.as_ref().unwrap_or(&none);
    let (open, held) = open_packages(shield);
    let info = shield.get("packages");
    let checked = info.and_then(|p| p.get("checked")).and_then(|c| c.as_f64());
    let count = match open.len() {
        0 => muted(""),
        1 => s("1 package ", th.warn),
        n => s(format!("{n} packages "), th.warn),
    };
    let block = frame(app, 3, "No fix yet on", vec![sb(format!("{} ", h.dev.name), theme::host(app.host)), count]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    let w = inner.width as usize;
    let mut lines: Vec<Line> = Vec::new();

    if h.android() {
        empty(f, inner, "A phone's packages are not checked. Its security patch is in the table above.");
        return;
    }
    if info.is_none() {
        let error = shield.get("errors").and_then(|e| e.get("packages")).and_then(Value::as_str).unwrap_or(&h.shield.err);
        if !error.is_empty() {
            lines.push(Line::from(sb("Package report unavailable", th.warn)));
            lines.extend(folded(error, w).into_iter().map(|l| Line::from(s(l, th.warn))));
            scrolled(f, inner, app, 3, lines);
        } else if h.shield.data.is_none() {
            empty(f, inner, &format!("Waiting for {}…", h.dev.name));
        } else {
            empty(f, inner, "This machine did not send a package report.");
        }
        return;
    }
    if let Some(why) = stuck(shield) {
        lines.push(Line::from(sb("✗ automatic security updates are stuck here", th.fail)));
        lines.extend(folded(&why, w.saturating_sub(2)).into_iter().map(|l| Line::from(s(format!("  {l}"), th.fail))));
        lines.push(Line::from(""));
    }
    let Some(checked) = checked else {
        lines.push(Line::from(muted("Not checked yet.")));
        scrolled(f, inner, app, 3, lines);
        return;
    };
    let current = info.and_then(|p| p.get("current")).and_then(|c| c.as_bool()) != Some(false);
    let age = format!("checked {}", util::ago(checked));
    lines.push(Line::from(if current { muted(age) } else { s(format!("{age}, before the last switch"), th.warn) }));
    if open.is_empty() && held.is_empty() {
        lines.push(Line::from(s("✓ no known problem is waiting for a fix", th.ok)));
    }
    for (held_back, packages) in [(false, open), (true, held)] {
        if held_back && !packages.is_empty() {
            lines.push(Line::from(""));
            lines.push(Line::from(muted("fix held back · not installed yet")));
        }
        let icon = if held_back { "◐ " } else { "● " };
        for p in packages {
            let (word, role) = severity(score_of(p));
            let reports = p.get("problems").and_then(Value::as_array).map(Vec::as_slice).unwrap_or_default();
            let score = if score_of(p) > 0.0 { format!("{:.1}", score_of(p)) } else { "?".into() };
            let since = p.get("since").and_then(|t| t.as_f64()).map(|t| util::dur_short(util::now() - t)).unwrap_or_default();
            let name = format!("{} {}", field(p, "name"), field(p, "version"));
            let c = theme::role(role);
            if app.zoom {
                lines.push(Line::from(vec![s(icon, c), sb(util::pad(&name, 36), th.fg), s(format!("{score:>4} {word:<9}"), c), muted(format!("known for {since}"))]));
                for r in reports {
                    let (_, role) = severity(score_of(r));
                    let score = if score_of(r) > 0.0 { format!("{:.1}", score_of(r)) } else { "?".into() };
                    lines.push(Line::from(vec![dim(format!("    {:<18}", field(r, "cve"))), s(format!("{score:>4}  "), theme::role(role)), muted(util::trunc(&field(r, "text"), w.saturating_sub(28)))]));
                }
            } else {
                // Keep the package name visible on small screens and leave
                // room for counts wider than the usual one or two digits.
                let count = if w >= 33 {
                    let n = if reports.len() == 1 { "1 report".to_string() } else { format!("{} reports", reports.len()) };
                    format!("  {n:<10}")
                } else { String::new() };
                let age = if w >= 40 { format!(" {since:>4}") } else { String::new() };
                let name_w = w.saturating_sub(7 + count.len() + age.len());
                lines.push(Line::from(vec![s(icon, c), s(util::pad(&name, name_w), th.fg), sb(format!(" {score:>4}"), c), dim(count), muted(age)]));
            }
        }
    }
    if let Some(updates) = info.and_then(|p| p.get("updated")).and_then(Value::as_array).filter(|a| !a.is_empty()) {
        lines.push(Line::from(""));
        lines.push(Line::from(sb("Last updated", th.ok)));
        for p in updates {
            let Some(at) = p.get("at").and_then(Value::as_f64) else { continue };
            let age = util::ago(at);
            let when = if app.zoom { format!("{} · {age}", util::when(at)) } else { age };
            let name_w = w.saturating_sub(util::width(&when) + 3);
            let name = field(p, "name");
            let version = field(p, "version");
            let change = format!("{name} {} → {version}", field(p, "previous"));
            let label = if util::width(&change) <= name_w { change } else { format!("{name} {version}") };
            lines.push(Line::from(s(format!("✓ {} {when}", util::pad(&label, name_w)), th.ok)));
        }
    }
    scrolled(f, inner, app, 3, lines);
}

/// Text broken at spaces into lines of at most `w` columns.
fn folded(text: &str, w: usize) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for word in text.split_whitespace() {
        match out.last_mut() {
            Some(l) if util::width(l) + 1 + util::width(word) <= w => {
                l.push(' ');
                l.push_str(word);
            }
            _ => out.push(word.to_string()),
        }
    }
    out
}

/// What may run as root without a password, program by program, without the
/// store's hash and the machine's own name: "matrix-system build/switch".
fn root_words(rules: &[String], host: &str) -> String {
    let mut by: Vec<(String, Vec<String>)> = Vec::new();
    for rule in rules {
        let mut words = rule.split_whitespace();
        let program = util::base(words.next().unwrap_or("")).to_string();
        let program = program.split_once('-').filter(|(hash, _)| hash.len() == 32).map_or(program.as_str(), |x| x.1);
        let program = program.strip_suffix(&format!("-{host}")).unwrap_or(program);
        let args = words.collect::<Vec<_>>().join(" ");
        match by.iter_mut().find(|(p, _)| p == program) {
            Some((_, a)) => a.push(args),
            None => by.push((program.to_string(), vec![args])),
        }
    }
    let one = |(program, args): (String, Vec<String>)| format!("{program} {}", args.iter().filter(|a| !a.is_empty()).cloned().collect::<Vec<_>>().join("/")).trim_end().to_string();
    by.into_iter().map(one).collect::<Vec<_>>().join(", ")
}
