// security — how exposed each machine is, from `matrix security shield`
// run on that machine by its own agent: every machine side by side on top
// (the same rows as `matrix security compare`, Tor and the VPN included; a
// NixOS release that is deprecated is red, one with a newer release yellow),
// then:
//   Inside              what failed at the machines themselves and between
//                       the ones that trust each other: wrong passwords and
//                       PINs, refused sudo and logins, apps refused root,
//                       each with when and who
//   Outside             who tried from anywhere else: off the tailnet, or a
//                       machine on it that may not reach the one it tried.
//                       SSH, and the ports the firewall turned it away from
//   The machine itself  for one machine (←/→): disk encryption, Secure Boot,
//                       how old its packages are, a reboot it waits for, who
//                       may be root without a password, accounts, SSH keys,
//                       the antivirus, failed services (`shield system`), who
//                       is logged in now; on a phone its patch level,
//                       verified boot and root apps
// attempts.rs decides what is inside and outside. The ports are on the
// Network tab.

use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::text::{Line, Span};
use ratatui::widgets::Paragraph;
use serde_json::Value;

use crate::app::App;
use crate::attempts;
use crate::state::{Role, State};
use crate::ui::theme::{self, t};
use crate::ui::widgets::*;
use crate::ui::{empty, fit, fit_note, frame, place};
use crate::util::{self, field};

pub const NAMES: [&str; 4] = ["Every machine", "Inside", "Outside", "The machine itself"];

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
fn cell(row: &str, g: &Value, h: &crate::state::HostState, shield: &Value, release: Option<(Role, String)>) -> (Role, String) {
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
            let Some(he) = &h.hello else { return (Role::Muted, "—".into()) };
            let (r, note) = release.unwrap_or((Role::Ok, String::new()));
            let mut words = crate::state::os_name(&he.os);
            if !note.is_empty() {
                words += &format!(" {note}");
            }
            if !he.generation.is_empty() {
                words += &format!(" · gen {}", he.generation);
            }
            return (r, words);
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

/// The narrowest a machine's column stays readable.
const COLUMN: usize = 28;

fn compare(f: &mut Frame, area: Rect, app: &App, st: &State) {
    let th = t();
    let label_w = 14usize;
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
    let block = frame(app, 0, "Every machine", about);
    let inner = block.inner(area);
    f.render_widget(block, area);
    let here = || st.hosts.iter().enumerate().take(shown.end).skip(shown.start);
    let mut head: Vec<Span> = vec![s(" ".repeat(label_w), th.fg)];
    for (i, h) in here() {
        let mark = if app.host == i { "▸ " } else { "  " };
        head.push(sb(util::pad(&format!("{mark}{}", h.dev.name), col_w), theme::host(i)));
    }
    let mut lines: Vec<Line> = vec![Line::from(head)];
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
    // Two lines each: who and from where, then what it tried.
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
    if h.online() {
        lines.push(Line::from(""));
        lines.push(Line::from(muted("Logged in now")));
        for x in &h.sessions.items {
            let how = if x.remote {
                let from = st.host_of_ip(&x.from).map(|k| st.name(k).to_string()).unwrap_or(x.from.clone());
                format!("over {} from {from}", if x.service.is_empty() { "the network" } else { &x.service })
            } else if !x.seat.is_empty() {
                "at the screen".to_string()
            } else {
                x.class.clone()
            };
            let since = x.since.map(|t| format!(", {}", util::dur_short(now - t))).unwrap_or_default();
            lines.push(fact_line(if x.state == "active" { Role::Ok } else { Role::Muted }, &x.user, format!("{how}{since}"), w));
        }
        if h.sessions.items.is_empty() {
            lines.push(Line::from(muted("  nobody")));
        }
    }
    scrolled(f, inner, app, 3, lines);
}
