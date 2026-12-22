// security — how exposed each machine is, from `matrix security shield`
// run on that machine by its own agent: every machine side by side on top
// (the same rows as `matrix security compare`, Tor and the VPN included),
// then:
//   SSH logins          for one machine (←/→): every address that tried to
//                       log in over SSH this week, what it got, which users
//   Logins              every machine: who is logged in now and how, and
//                       the last day's logins, refusals, probes, sudo and
//                       wrong passwords, each with when, where and who
//   The machine itself  for one machine: disk encryption, Secure Boot, how
//                       old its packages are, a reboot it waits for, who may
//                       be root without a password, accounts, SSH keys, the
//                       antivirus, failed services (`shield system`); on a
//                       phone its patch level, verified boot and root apps
// The ports are on the Network tab.

use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::Color;
use ratatui::text::{Line, Span};
use ratatui::widgets::Paragraph;
use serde_json::Value;

use crate::app::App;
use crate::state::{Role, State};
use crate::ui::theme::{self, t};
use crate::ui::widgets::*;
use crate::ui::{empty, frame, place, window};
use crate::util::{self, field};

pub const NAMES: [&str; 4] = ["Every machine", "SSH logins", "Logins", "The machine itself"];

pub fn draw(f: &mut Frame, area: Rect, app: &mut App, st: &mut State) {
    st.events();
    let st: &State = st;
    let n = st.hosts.len().max(1);
    app.host = app.host.min(n - 1);
    if app.zoom {
        panel(f, area, app, st, app.focus);
        return;
    }
    let [top, bottom] = Layout::vertical([Constraint::Length(ROWS.len() as u16 + 3), Constraint::Min(0)]).areas(area);
    let [a, b, c] = Layout::horizontal([Constraint::Percentage(32), Constraint::Percentage(38), Constraint::Percentage(30)]).areas(bottom);
    for (k, r) in [(0, top), (1, a), (2, b), (3, c)] {
        let r = place(app, k, r);
        panel(f, r, app, st, k);
    }
}

fn panel(f: &mut Frame, area: Rect, app: &mut App, st: &State, k: usize) {
    match k {
        0 => compare(f, area, app, st),
        1 => ssh_sources(f, area, app, st),
        2 => logins(f, area, app, st),
        _ => machine(f, area, app, st),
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
fn cell(row: &str, g: &Value, h: &crate::state::HostState, shield: &Value) -> (Role, String) {
    let b = |p: &[&str]| g_str(g, p) == "true";
    let android = g_str(g, &["platform"]) == "android";
    let a = |k: &str| g_str(g, &["android", k]);
    // A phone has none of these; said once, plainly, rather than as faults.
    if android && matches!(row, "file watching" | "antivirus" | "docker") {
        return (Role::Muted, "not on a phone".into());
    }
    match row {
        "system" => {
            if android {
                let days: i64 = a("patchDays").parse().unwrap_or(-1);
                let r = if days < 0 { Role::Muted } else if days <= 90 { Role::Ok } else if days <= 180 { Role::Warn } else { Role::Fail };
                let boot = a("verifiedBoot");
                return (r, format!("Android {}, patch {}{}{}", a("release"), if days >= 0 { format!("{days}d old") } else { "?".into() }, if boot.is_empty() { String::new() } else { format!(", boot {boot}") }, if a("encrypted") == "true" { ", encrypted" } else { "" }));
            }
            return match &h.hello {
                Some(he) if !he.generation.is_empty() => (Role::Ok, format!("{} · gen {}", he.os.replace(" (Yarara)", ""), he.generation)),
                Some(he) => (Role::Ok, he.os.clone()),
                None => (Role::Muted, "—".into()),
            };
        }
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
            "active" => (Role::Ok, "clamav".into()),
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

const ROWS: [&str; 13] = ["system", "root & admin", "firewall", "open ports", "ssh server", "logins, 24h", "vpn", "tor", "tailscale", "watchers", "file watching", "antivirus", "docker"];

fn compare(f: &mut Frame, area: Rect, app: &App, st: &State) {
    let th = t();
    let block = frame(app, 0, "Every machine", vec![muted("how exposed each one is, checked on itself ")]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    let n = st.hosts.len();
    let label_w = 14usize;
    let col_w = ((inner.width as usize).saturating_sub(label_w) / n.max(1)).max(10);
    let mut head: Vec<Span> = vec![s(" ".repeat(label_w), th.fg)];
    for (i, h) in st.hosts.iter().enumerate() {
        let mark = if app.host == i { "▸ " } else { "  " };
        head.push(sb(util::pad(&format!("{mark}{}", h.dev.name), col_w), theme::host(i)));
    }
    let mut lines: Vec<Line> = vec![Line::from(head)];
    for row in ROWS {
        let mut l: Vec<Span> = vec![dim(util::pad(row, label_w))];
        for (i, h) in st.hosts.iter().enumerate() {
            let text = match general(st, i) {
                Some(g) => {
                    let (r, words) = cell(row, g, h, h.shield.data.as_ref().unwrap_or(&Value::Null));
                    vec![s(format!("{} ", glyph_of(r)), theme::role(r)), s(util::pad(&words, col_w.saturating_sub(3)), if r == Role::Muted { th.muted } else { th.fg })]
                }
                None => {
                    let words = if row != "firewall" {
                        String::new()
                    } else if h.shield.pending() {
                        format!("{} checking", spinner(app.frame))
                    } else if !h.dev.nixos {
                        "phone: SSH only".into()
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
    f.render_widget(Paragraph::new(lines), inner);
}

fn glyph_of(r: Role) -> &'static str {
    match r {
        Role::Ok => "●",
        Role::Warn => "◐",
        Role::Fail => "○",
        _ => "·",
    }
}

fn host_title<'a>(app: &App, st: &State, k: usize, what: &str, extra: Vec<Span<'a>>) -> ratatui::widgets::Block<'a> {
    let mut spans = vec![sb(format!("{} ", st.name(app.host)), theme::host(app.host))];
    spans.extend(extra);
    frame(app, k, what, spans)
}

/// An SSH source's class in words: where an address is.
fn class_words(class: &str) -> (&'static str, Color) {
    let th = t();
    match class {
        "outside" => ("OUTSIDE", th.fail),
        "tailnet" => ("tailnet", th.info),
        "lan" => ("local net", th.accent),
        "loopback" => ("itself", th.muted),
        _ => ("?", th.muted),
    }
}

fn ssh_sources(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let i = app.host;
    let data = st.hosts[i].shield.data.as_ref();
    let sources: Vec<Value> = data.and_then(|d| d.get("logins")).and_then(|l| l.get("sources")).and_then(|s| s.as_array()).cloned().unwrap_or_default();
    let outside = sources.iter().filter(|s| field(s, "class") == "outside").count();
    let block = host_title(app, st, 1, "SSH logins, 7 days, on", vec![
        muted(format!("{} sources ", sources.len())),
        if outside > 0 { s(format!("{outside} outside "), th.fail) } else { s("none outside ", th.ok) },
    ]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    if sources.is_empty() {
        let msg = if data.is_none() { "Waiting for security-manager…" } else { "No SSH connections in the last 7 days." };
        empty(f, inner, msg);
        return;
    }
    let w = inner.width as usize;
    // Two lines a source: who and where from, then what it got.
    let mut lines: Vec<Line> = vec![Line::from(muted("from                  where       last seen")), Line::from(muted("  in · refused · no such user · knocks · users tried"))];
    let per = 2usize;
    let rows = (inner.height as usize).saturating_sub(2) / per;
    let (sel, first) = window(app.sel(1), sources.len(), rows.max(1));
    app.set_sel(1, sel);
    for (k, src) in sources.iter().enumerate().skip(first).take(rows.max(1)) {
        let ip = field(src, "ip");
        let class = field(src, "class");
        let (where_, wc) = class_words(&class);
        let (who, c) = match st.host_of_ip(&ip) {
            Some(m) => (format!("{} ({ip})", st.name(m)), theme::host(m)),
            None => (ip.clone(), if class == "outside" { th.fail } else { th.fg }),
        };
        let n = |k: &str| src.get(k).and_then(|x| x.as_u64()).unwrap_or(0);
        let users: Vec<String> = src.get("users").and_then(|u| u.as_array()).map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect()).unwrap_or_default();
        let last = src.get("last").and_then(|x| x.as_f64()).unwrap_or(0.0);
        let on = app.focus == 1 && k == sel;
        lines.push(selected(Line::from(vec![
            sb(util::pad(&who, 22), c),
            s(util::pad(where_, 12), wc),
            muted(if last > 0.0 { util::ago(last) } else { "earlier".into() }),
        ]), on));
        let num = |v: u64, c: Color| s(format!("{v}"), if v > 0 { c } else { th.muted });
        let mut l = vec![
            s("  ", th.fg),
            num(n("accepted"), th.ok), muted(" in · "),
            num(n("failed"), th.fail), muted(" refused · "),
            num(n("invalid"), th.fail), muted(" no such user · "),
            num(n("probes"), th.warn), muted(" knocks"),
        ];
        if !users.is_empty() {
            let used: usize = l.iter().map(|x| util::width(&x.content)).sum();
            l.push(dim(util::trunc(&format!(" · {}", users.join(", ")), w.saturating_sub(used))));
        }
        lines.push(selected(Line::from(l), on));
    }
    f.render_widget(Paragraph::new(lines), inner);
}

/// Every machine's logins: who is on now, then the last day's events, each
/// with its machine, when, what happened, who and from where.
fn logins(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let w = area.width.saturating_sub(4) as usize;
    let name_w = 12usize;
    let mut lines: Vec<Line> = Vec::new();
    let mut sessions = 0;
    lines.push(Line::from(muted("logged in now")));
    for (i, h) in st.hosts.iter().enumerate() {
        for x in &h.sessions.items {
            sessions += 1;
            let how = if x.remote {
                let from = st.host_of_ip(&x.from).map(|k| format!("{} ({})", st.name(k), x.from)).unwrap_or(x.from.clone());
                format!("over {} from {from}", if x.service.is_empty() { "the network".to_string() } else { x.service.clone() })
            } else if !x.seat.is_empty() {
                format!("at the screen ({}{})", x.seat, if x.service.is_empty() { String::new() } else { format!(", {}", x.service) })
            } else {
                x.class.clone()
            };
            lines.push(Line::from(vec![
                s("▌", theme::host(i)),
                s(util::pad(&super::short(st.name(i)), name_w), theme::host(i)),
                s(if x.state == "active" { "● " } else { "○ " }, if x.state == "active" { th.ok } else { th.muted }),
                sb(util::pad(&x.user, 9), th.fg),
                dim(util::trunc(&how, w.saturating_sub(name_w + 22))),
                muted(x.since.map(|t| format!(" {}", util::dur_short(util::now() - t))).unwrap_or_default()),
            ]));
        }
    }
    if sessions == 0 {
        lines.push(Line::from(muted("  nobody")));
    }
    lines.push(Line::from(""));
    lines.push(Line::from(muted(format!(" {:<nw$}  {:<6}{:<14}{}", "last 24 hours", "when", "what", "who, from where", nw = name_w))));
    let mut recent = 0;
    let mut bad = 0;
    for e in st.events.iter().rev() {
        if util::now() - e.epoch > 86400.0 {
            break;
        }
        if !matches!(e.kind.as_str(), "login" | "password") {
            continue;
        }
        let (word, who, r) = if e.kind == "password" {
            let word = if e.data_field("via") == "fingerprint" { "wrong finger" } else { "wrong password" };
            (word.to_string(), e.log.clone(), e.role())
        } else {
            let Some((kind, user, from)) = e.login() else { continue };
            if kind == "session" {
                continue;
            }
            let from_named = if kind.starts_with("sudo") { from.clone() } else { st.host_of_ip(&from).map(|k| format!("{} ({from})", st.name(k))).unwrap_or(from.clone()) };
            let word = match kind {
                "accepted" => "ssh in",
                "failed" => "ssh refused",
                "invalid" => "no such user",
                "probe" => "ssh knock",
                "sudo" => "sudo",
                "sudo-refused" => "sudo refused",
                k => k,
            };
            let who = match kind {
                "sudo" | "sudo-refused" => format!("{user} ran {from_named}"),
                "probe" => format!("from {from_named}, gave no user"),
                _ if from_named.is_empty() => user.clone(),
                _ => format!("{user} from {from_named}"),
            };
            (word.to_string(), who, e.role())
        };
        recent += 1;
        if r == Role::Fail {
            bad += 1;
        }
        if lines.len() > 300 {
            continue;
        }
        lines.push(Line::from(vec![
            s("▌", theme::host(e.host)),
            s(util::pad(&super::short(st.name(e.host)), name_w), theme::host(e.host)),
            s(format!("{} ", glyph(r)), theme::role(r)),
            muted(format!("{} ", util::when(e.epoch))),
            s(format!("{:<14}", word), theme::role(r)),
            glow(util::trunc(&who, w.saturating_sub(name_w + 26)), e.arrived, if e.live { 8.0 } else { 0.0 }, th.warn, th.fg),
        ]));
    }
    if recent == 0 {
        lines.push(Line::from(muted("  no logins, refusals or wrong passwords")));
    }
    let block = frame(app, 2, NAMES[2], vec![s(format!("{sessions} in now "), th.fg), muted(format!("· {recent} in 24h ")), if bad > 0 { s(format!("{bad} refused "), th.fail) } else { muted("") }]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    let rows = inner.height as usize;
    let max = lines.len().saturating_sub(rows);
    let off = app.sel(2).min(max);
    app.set_sel(2, off);
    f.render_widget(Paragraph::new(lines).scroll((off as u16, 0)), inner);
}

fn fact_line<'a>(r: Role, what: &str, detail: String, w: usize) -> Line<'a> {
    let th = t();
    Line::from(vec![
        s(format!("{} ", glyph_of(r)), theme::role(r)),
        s(util::pad(what, 16), th.dim),
        s(util::trunc(&detail, w.saturating_sub(19)), if r == Role::Muted { th.muted } else { th.fg }),
    ])
}

/// The machine itself, apart from its network (`matrix security shield
/// system`), and who may log in with a key; a phone's own facts.
fn machine(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let i = app.host;
    let h = &st.hosts[i];
    let block = host_title(app, st, 3, "The machine itself:", vec![]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    let w = inner.width as usize;
    let mut lines: Vec<Line> = Vec::new();
    let data = h.shield.data.as_ref();
    let now = util::now();

    if h.android() {
        if let Some(g) = data.and_then(|d| d.get("general")) {
            let a = |k: &str| g_str(g, &["android", k]);
            let days: i64 = a("patchDays").parse().unwrap_or(-1);
            let r = if days < 0 { Role::Muted } else if days <= 90 { Role::Ok } else if days <= 180 { Role::Warn } else { Role::Fail };
            lines.push(fact_line(r, "security patch", if days >= 0 { format!("{days} days old (Android {})", a("release")) } else { "unknown".into() }, w));
            let boot = a("verifiedBoot");
            lines.push(fact_line(if boot == "green" { Role::Ok } else if boot.is_empty() { Role::Muted } else { Role::Warn }, "verified boot", if boot.is_empty() { "unknown".into() } else { boot }, w));
            lines.push(fact_line(if a("encrypted") == "true" { Role::Ok } else { Role::Warn }, "storage", if a("encrypted") == "true" { "encrypted".into() } else { "not known to be encrypted".into() }, w));
            let selinux = a("selinux");
            lines.push(fact_line(if selinux == "Enforcing" { Role::Ok } else { Role::Fail }, "SELinux", selinux.to_lowercase(), w));
        }
        if let Some(root) = data.and_then(|d| d.get("root")).and_then(|r| r.as_array()).filter(|r| !r.is_empty()) {
            let allowed: Vec<String> = root.iter().filter(|r| r.get("allowed").and_then(|x| x.as_bool()) == Some(true)).map(|r| field(r, "app")).collect();
            lines.push(fact_line(if allowed.len() > 3 { Role::Warn } else { Role::Info }, "root (Magisk)", format!("{} of {} apps allowed: {}", allowed.len(), root.len(), allowed.join(", ")), w));
        }
    } else if let Some(sys) = data.and_then(|d| d.get("system")) {
        let b = |k: &str| sys.get(k).cloned().unwrap_or(Value::Null);
        lines.push(match b("diskEncrypted") {
            Value::Bool(true) => fact_line(Role::Ok, "disk", "encrypted (LUKS)".into(), w),
            Value::Bool(false) => fact_line(Role::Warn, "disk", "NOT encrypted: whoever has the disk reads it".into(), w),
            _ => fact_line(Role::Muted, "disk", "could not tell".into(), w),
        });
        let sb_ = field(sys, "secureBoot");
        lines.push(fact_line(match sb_.as_str() { "on" => Role::Ok, "off" => Role::Warn, _ => Role::Muted }, "secure boot", if sb_ == "off" { "off: any boot loader would start".into() } else { sb_ }, w));
        if let Some(d) = sys.get("packagesDate").and_then(|x| x.as_f64()) {
            let days = ((now - d) / 86400.0).max(0.0) as i64;
            lines.push(fact_line(if days > 60 { Role::Warn } else { Role::Ok }, "packages", format!("{days} days old ({})", field(sys, "version")), w));
        }
        let reboot = sys.get("rebootNeeded").and_then(|x| x.as_bool()) == Some(true);
        lines.push(fact_line(if reboot { Role::Warn } else { Role::Ok }, "reboot", if reboot { format!("waits for one: the new kernel is not running ({})", field(sys, "kernel")) } else { format!("none needed, kernel {}", field(sys, "kernel")) }, w));
        if let Some(t) = sys.get("generationTime").and_then(|x| x.as_f64()) {
            lines.push(fact_line(Role::Muted, "generation", format!("{} built {}", field(sys, "generation"), util::ago(t)), w));
        }
        let sudo: Vec<String> = sys.get("passwordlessSudo").and_then(|x| x.as_array()).map(|a| a.iter().filter_map(|x| x.as_str()).map(|c| util::base(c.split_whitespace().next().unwrap_or("")).to_string() + &c.split_whitespace().skip(1).map(|w| format!(" {w}")).collect::<String>()).collect()).unwrap_or_default();
        lines.push(fact_line(if sudo.is_empty() { Role::Ok } else { Role::Info }, "root, no pass", if sudo.is_empty() { "nothing".into() } else { sudo.join(", ") }, w));
        let accounts: Vec<String> = sys.get("accounts").and_then(|x| x.as_array()).map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect()).unwrap_or_default();
        lines.push(fact_line(Role::Muted, "accounts", accounts.join(", "), w));
        let av = sys.get("antivirus").cloned().unwrap_or(Value::Null);
        lines.push(match field(&av, "state").as_str() {
            "off" | "" => fact_line(Role::Muted, "antivirus", "none".into(), w),
            "active" => {
                let found = av.get("found7d").and_then(|x| x.as_u64());
                let db = av.get("databaseTime").and_then(|x| x.as_f64()).map(util::ago).unwrap_or("?".into());
                fact_line(if found.unwrap_or(0) > 0 { Role::Fail } else { Role::Ok }, "antivirus", format!("clamav, database {db}, {} found in 7 days", found.map(|n| n.to_string()).unwrap_or("?".into())), w)
            }
            other => fact_line(Role::Fail, "antivirus", format!("clamav {other}"), w),
        });
        let failed: Vec<String> = sys.get("failedUnits").and_then(|x| x.as_array()).map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect()).unwrap_or_default();
        lines.push(fact_line(if failed.is_empty() { Role::Ok } else { Role::Fail }, "failed services", if failed.is_empty() { "none".into() } else { failed.join(", ") }, w));
    } else if h.shield.pending() {
        lines.push(Line::from(muted(format!("{} checking…", spinner(app.frame)))));
    } else if data.is_some() {
        lines.push(Line::from(muted("this machine's matrix has no `shield system` yet: rebuild it")));
    } else {
        lines.push(Line::from(muted("Waiting for security-manager…")));
    }

    if !h.sessions.keys.is_empty() {
        lines.push(Line::from(""));
        lines.push(Line::from(muted("SSH keys that may log in")));
        for k in &h.sessions.keys {
            let fresh = now - k.mtime < 86400.0;
            lines.push(fact_line(if fresh { Role::Warn } else { Role::Info }, &format!("{} key(s)", k.count), format!("{} · changed {}", util::tilde(&k.path), util::ago(k.mtime)), w));
        }
    }
    let rows = inner.height as usize;
    let off = app.sel(3).min(lines.len().saturating_sub(rows));
    app.set_sel(3, off);
    f.render_widget(Paragraph::new(lines).scroll((off as u16, 0)), inner);
}
