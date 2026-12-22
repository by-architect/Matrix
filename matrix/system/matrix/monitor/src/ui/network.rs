// network — what the machines say to each other, to the internet and to
// the devices around them, right now.
//
//   Traffic map    every machine and the internet as a map; dots run along
//                  each link as fast and as thick as the traffic on it
//                  (Tailscale's own byte counts between machines, the Wi-Fi
//                  or cable counters for the internet)
//                  and how each machine reaches the internet: straight,
//                  through Tor, a VPN, or both in Tor's order; between
//                  machines, Tailscale direct or through a relay
//   Connections    who talks to whom: from which machine or address to which
//                  (a machine by name, a website by its name), the program,
//                  the port, speed each way, and whether Tor or a VPN carries it
//   Ports          what each machine listens on, and on which network cards
//                  it answers (lo, tailscale0, the Wi-Fi's…), new ones lit up,
//                  closed ones fading out
//   Local network  every device on the machines' Wi-Fi or cable networks:
//                  each machine's neighbour table (what it has talked to,
//                  no scan), named from security-manager's device list
//
// Alt+h/l moves the focus, Enter makes the focused panel fill the tab.

use std::collections::HashMap;

use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::{Color, Modifier, Style};
use ratatui::symbols::Marker;
use ratatui::text::{Line, Span};
use ratatui::widgets::Paragraph;
use ratatui::widgets::canvas::{Canvas, Context, Line as CLine, Points};

use crate::app::App;
use crate::state::{Role, State};
use crate::ui::theme::{self, t};
use crate::ui::widgets::*;
use crate::ui::{empty, frame, place, window};
use crate::util;

pub const NAMES: [&str; 4] = ["Traffic map", "Connections", "Ports", "Local network"];

pub fn draw(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    if app.zoom {
        panel(f, area, app, st, app.focus);
        return;
    }
    let [top, bot] = Layout::vertical([Constraint::Percentage(48), Constraint::Percentage(52)]).areas(area);
    let [a, b] = Layout::horizontal([Constraint::Percentage(44), Constraint::Percentage(56)]).areas(top);
    let [c, d] = Layout::horizontal([Constraint::Percentage(55), Constraint::Percentage(45)]).areas(bot);
    for (k, r) in [(0, a), (1, b), (2, c), (3, d)] {
        let r = place(app, k, r);
        panel(f, r, app, st, k);
    }
}

fn panel(f: &mut Frame, area: Rect, app: &mut App, st: &State, k: usize) {
    match k {
        0 => network(f, area, app, st),
        1 => connections(f, area, app, st),
        2 => ports(f, area, app, st),
        _ => devices(f, area, app, st),
    }
}

/// A panel's frame, and which machine it shows when H picked one.
pub fn title(app: &App, st: &State, k: usize, name: &str, extra: Vec<Span<'static>>) -> ratatui::widgets::Block<'static> {
    let mut block = frame(app, k, name, extra);
    if let Some(i) = app.only {
        block = block.title(right_title(vec![s(format!(" {} only ", st.name(i)), theme::host(i))]));
    }
    block
}

pub fn shown(app: &App, host: usize) -> bool {
    app.only.is_none_or(|o| o == host)
}

// --- the network map ---------------------------------------------------------------

/// Where each machine sits on the map, in 0..100 both ways, and where the
/// internet sits (above them all).
fn layout(n: usize) -> (Vec<(f64, f64)>, (f64, f64)) {
    let mut pts = Vec::new();
    match n {
        0 => {}
        1 => pts.push((50.0, 30.0)),
        2 => {
            pts.push((18.0, 28.0));
            pts.push((82.0, 28.0));
        }
        3 => {
            pts.push((12.0, 46.0));
            pts.push((88.0, 46.0));
            pts.push((50.0, 9.0));
        }
        _ => {
            for k in 0..n {
                let a = std::f64::consts::PI * (1.1 + 0.8 * k as f64 / (n - 1) as f64);
                pts.push((50.0 + 40.0 * a.cos(), 48.0 + 40.0 * a.sin()));
            }
        }
    }
    (pts, (50.0, 84.0))
}

/// How Tailscale carries the link between machines a and b, as a sees it:
/// "direct", "relay", or "" when a cannot say.
fn tailscale_path(st: &State, a: usize, b: usize) -> &'static str {
    let ip = &st.hosts[b].dev.ip;
    let Some(p) = st.hosts[a].ts.as_ref().and_then(|t| t.peers.iter().find(|p| &p.ip == ip)) else { return "" };
    if p.path.is_empty() || !p.online {
        ""
    } else if p.path.starts_with("direct") {
        "direct"
    } else {
        "relay"
    }
}

/// The colour of each way traffic is carried, the same on every link and in
/// the map's legend.
fn way_color(kind: &str) -> Color {
    let th = t();
    match kind {
        "tailscale" | "direct" => th.ok,
        "relay" => th.warn,
        "wifi" => th.accent,
        "cable" => th.ok2,
        "mobile" => theme::mix(th.warn, th.fail, 0.5),
        "tor" => th.magenta,
        "vpn" => th.accent2,
        _ => th.surface2,
    }
}

/// The network card a machine reaches the internet by: Wi-Fi, cable or
/// mobile data, the first one with an address.
fn uplink(h: &crate::state::HostState) -> &'static str {
    let Some(s_) = &h.sys else { return "" };
    for n in &s_.nets {
        let has = !n.addrs.is_empty() || n.rx_bps + n.tx_bps > 0.0;
        match n.kind.as_str() {
            "wifi" if has => return "wifi",
            "ethernet" if has => return "cable",
            "mobile" if has => return "mobile",
            _ => {}
        }
    }
    ""
}

/// What a machine's traffic to the internet passes through, nearest it first:
/// Tor and the VPN in Tor's order.
fn chain(h: &crate::state::HostState) -> Vec<&'static str> {
    let Some(p) = h.sys.as_ref().and_then(|s| s.privacy.as_ref()) else { return Vec::new() };
    match (p.tor == "on", !p.vpn.is_empty()) {
        (true, true) if p.tor_order == "last" => vec!["vpn", "tor"],
        (true, true) => vec!["tor", "vpn"],
        (true, false) => vec!["tor"],
        (false, true) => vec!["vpn"],
        _ => Vec::new(),
    }
}

fn network(f: &mut Frame, area: Rect, app: &App, st: &State) {
    let th = t();
    let n = st.hosts.len();
    let (pts, net) = layout(n);
    let frame = app.frame;

    // Links between machines and the bytes per second each way.
    struct Edge {
        a: (f64, f64),
        b: (f64, f64),
        ab: f64,
        ba: f64,
        ca: Color,
        cb: Color,
        label: String,
        /// How the link is carried: Tailscale direct or through a relay.
        how: &'static str,
        up: bool,
    }
    let mut edges: Vec<Edge> = Vec::new();
    let acts = st.activities(None);
    for i in 0..n {
        for j in (i + 1)..n {
            let ab = st.flow(i, j);
            let ba = st.flow(j, i);
            // What is moving along this link, in words.
            let label = acts
                .iter()
                .filter(|a| matches!((a.from_host, a.to_host), (Some(x), Some(y)) if (x == i && y == j) || (x == j && y == i)))
                .map(|a| a.title.clone())
                .next()
                .unwrap_or_default();
            let up = st.hosts[i].online() && st.hosts[j].online() || st.peer_online(i, j).unwrap_or(false);
            let how = tailscale_path(st, i, j);
            edges.push(Edge { a: pts[i], b: pts[j], ab, ba, ca: theme::host(i), cb: theme::host(j), label, how, up });
        }
    }
    let mut inet: Vec<Edge> = Vec::new();
    for (i, h) in st.hosts.iter().enumerate() {
        let (rx, tx) = h.wan();
        let (trx, ttx) = h.tailnet_rate();
        // Tailnet traffic rides inside the Wi-Fi or cable counters.
        let (rx, tx) = ((rx - trx).max(0.0), (tx - ttx).max(0.0));
        inet.push(Edge { a: net, b: pts[i], ab: rx, ba: tx, ca: th.info, cb: theme::host(i), label: String::new(), how: "", up: h.online() });
    }
    // Each machine's way to the internet, nearest the machine first: its
    // card (Wi-Fi, cable, mobile), then Tor and the VPN in their order. Each
    // stretch of the line takes the colour of what carries it there.
    let ways: Vec<Vec<&'static str>> = st.hosts.iter().map(|h| {
        let mut w = vec![uplink(h)];
        w.extend(chain(h));
        w
    }).collect();
    // The legend: only the colours the map uses now.
    let mut used: Vec<&'static str> = Vec::new();
    for w in ways.iter().flatten().copied().chain(edges.iter().map(|e| e.how)) {
        let w = if w == "direct" { "tailscale" } else { w };
        if !w.is_empty() && !used.contains(&w) {
            used.push(w);
        }
    }

    let busy_total: f64 = edges.iter().chain(inet.iter()).map(|e| e.ab + e.ba).sum();
    let block = title(app, st, 0, NAMES[0], vec![muted(format!("{} between machines and out ", util::rate(busy_total)))]);

    let canvas = Canvas::default()
        .block(block)
        .marker(Marker::Braille)
        .x_bounds([0.0, 100.0])
        .y_bounds([0.0, 100.0])
        .paint(move |ctx: &mut Context| {
            let draw_edge = |ctx: &mut Context, e: &Edge, dashed: bool| {
                let base = if e.up { th.surface2 } else { theme::mix(th.surface, th.fail, 0.35) };
                if dashed {
                    // A dotted line: the internet is not a machine of ours.
                    let steps = 40;
                    for s_ in 0..steps {
                        if s_ % 2 == 0 {
                            let f0 = s_ as f64 / steps as f64;
                            let f1 = (s_ + 1) as f64 / steps as f64;
                            ctx.draw(&CLine::new(e.a.0 + (e.b.0 - e.a.0) * f0, e.a.1 + (e.b.1 - e.a.1) * f0, e.a.0 + (e.b.0 - e.a.0) * f1, e.a.1 + (e.b.1 - e.a.1) * f1, base));
                        }
                    }
                } else {
                    ctx.draw(&CLine::new(e.a.0, e.a.1, e.b.0, e.b.1, base));
                }
            };
            // Between machines: Tailscale's colour, direct or through a relay.
            for e in &edges {
                let c = if !e.up { theme::mix(th.surface, th.fail, 0.35) } else if e.how.is_empty() { th.surface2 } else { theme::mix(th.surface, way_color(e.how), 0.75) };
                ctx.draw(&CLine::new(e.a.0, e.a.1, e.b.0, e.b.1, c));
            }
            // To the internet: dotted, a stretch per carrier.
            for (i, e) in inet.iter().enumerate() {
                if !e.up {
                    draw_edge(ctx, e, true);
                    continue;
                }
                let w = &ways[i];
                let n_ = w.len() as f64;
                let steps = 40;
                for s_ in 0..steps {
                    if s_ % 2 != 0 {
                        continue;
                    }
                    let f0 = s_ as f64 / steps as f64;
                    let f1 = (s_ + 1) as f64 / steps as f64;
                    // From the machine (b) towards the internet (a).
                    let k = ((f0 * n_) as usize).min(w.len() - 1);
                    let c = if w[k].is_empty() { th.surface2 } else { theme::mix(th.surface, way_color(w[k]), 0.75) };
                    ctx.draw(&CLine::new(e.b.0 + (e.a.0 - e.b.0) * f0, e.b.1 + (e.a.1 - e.b.1) * f0, e.b.0 + (e.a.0 - e.b.0) * f1, e.b.1 + (e.a.1 - e.b.1) * f1, c));
                }
            }
            ctx.layer();
            // The traffic: comets from one end to the other.
            let comets = |ctx: &mut Context, from: (f64, f64), to: (f64, f64), rate: f64, color: Color, seed: f64| {
                if rate < 300.0 {
                    return;
                }
                let count = (1.0 + (rate / 1000.0).log10().max(0.0) * 1.6).clamp(1.0, 7.0) as usize;
                let speed = 0.008 + 0.004 * count as f64;
                for k in 0..count {
                    let p = ((frame as f64 * speed) + k as f64 / count as f64 + seed).fract();
                    for (back, fade) in [(0.0, 1.0), (0.025, 0.6), (0.05, 0.3)] {
                        let q = p - back;
                        if q < 0.0 {
                            continue;
                        }
                        let x = from.0 + (to.0 - from.0) * q;
                        let y = from.1 + (to.1 - from.1) * q;
                        ctx.draw(&Points { coords: &[(x, y), (x + 0.4, y), (x, y + 0.6)], color: theme::mix(th.surface, color, fade) });
                    }
                }
            };
            for (k, e) in edges.iter().enumerate() {
                comets(ctx, e.a, e.b, e.ab, e.ca, k as f64 * 0.13);
                comets(ctx, e.b, e.a, e.ba, e.cb, k as f64 * 0.29 + 0.5);
            }
            for (k, e) in inet.iter().enumerate() {
                comets(ctx, e.a, e.b, e.ab, th.info, k as f64 * 0.17);
                comets(ctx, e.b, e.a, e.ba, e.cb, k as f64 * 0.31 + 0.5);
            }
            ctx.layer();
            // Labels on busy links between machines: how much moves, and what.
            for e in &edges {
                let mid = ((e.a.0 + e.b.0) / 2.0, (e.a.1 + e.b.1) / 2.0);
                let total = e.ab + e.ba;
                let mut spans = Vec::new();
                if total >= 300.0 || !e.label.is_empty() {
                    spans.push(s(util::rate_short(total), th.fg));
                    if !e.label.is_empty() {
                        spans.push(muted(format!(" {}", util::trunc(&e.label, 18))));
                    }
                }
                if !spans.is_empty() {
                    ctx.print(mid.0 - 6.0, mid.1 + 2.0, Line::from(spans));
                }
            }
            // Where one carrier hands over to the next on a way out: a dot in
            // the next one's colour.
            for (i, w) in ways.iter().enumerate() {
                if !inet[i].up {
                    continue;
                }
                let (x0, y0) = pts[i];
                for k in 1..w.len() {
                    let f = k as f64 / w.len() as f64;
                    ctx.print(x0 + (net.0 - x0) * f - 0.5, y0 + (net.1 - y0) * f, Line::from(s("◆", way_color(w[k]))));
                }
            }
            // The legend.
            let mut legend: Vec<Span> = Vec::new();
            for w in &used {
                legend.push(s("━━ ", way_color(w)));
                legend.push(muted(format!("{w}  ")));
            }
            if !legend.is_empty() {
                ctx.print(1.0, 2.0, Line::from(legend));
            }
            // The internet.
            let down: f64 = inet.iter().map(|e| e.ab).sum();
            let up: f64 = inet.iter().map(|e| e.ba).sum();
            ctx.print(net.0 - 6.0, net.1 + 6.0, Line::from(vec![s("◌ ", th.info), sb("internet", th.info)]));
            ctx.print(net.0 - 7.0, net.1 - 1.0, Line::from(vec![s(format!("↓{} ", util::rate_short(down)), th.ok), s(format!("↑{}", util::rate_short(up)), th.accent2)]));
            // The machines.
            for (i, h) in st.hosts.iter().enumerate() {
                let (x, y) = pts[i];
                // Stats under the node, clear of the links; a node at the
                // bottom has no room for that gap.
                let below = if y < 20.0 { y - 5.0 } else { y - 11.0 };
                let c = theme::host(i);
                let dot = if h.online() { pulse(frame + i as u64 * 6, c) } else { th.fail };
                ctx.print(x - 5.0, y + 5.0, Line::from(vec![s("● ", dot), sb(super::short(&h.dev.name), if h.online() { c } else { th.muted })]));
                if let Some(s_) = &h.sys {
                    let cpu = s_.cpu.unwrap_or(0.0) as f64 / 100.0;
                    ctx.print(x - 5.0, below, Line::from(vec![muted("cpu "), s(format!("{:.0}% ", cpu * 100.0), theme::heat(cpu)), muted(format!("{}", h.conns.len())), muted(" conns")]));
                } else if !h.online() {
                    ctx.print(x - 5.0, below, Line::from(s("offline", th.fail)));
                }
            }
        });
    f.render_widget(canvas, area);
}

// --- connections ----------------------------------------------------------------------

fn connections(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    // One row per program and far end: ten sockets of one browser to one
    // site are one row with ×10. Each end is a machine by its name, a
    // website by its name, or else an address.
    struct Row {
        host: usize,
        process: String,
        from: String,
        from_c: Color,
        to: String,
        to_c: Color,
        port: u16,
        via: &'static str,
        rx: f64,
        tx: f64,
        count: usize,
        first: f64,
    }
    let mut rows: HashMap<(usize, String, String, u16, String), Row> = HashMap::new();
    for (i, h) in st.hosts.iter().enumerate() {
        if !shown(app, i) {
            continue;
        }
        let privacy = h.sys.as_ref().and_then(|s| s.privacy.as_ref());
        let tor_on = privacy.is_some_and(|p| p.tor == "on");
        let vpn_addrs: Vec<&String> = h.sys.as_ref().map(|s| s.nets.iter().filter(|n| n.kind == "vpn").flat_map(|n| n.addrs.iter()).collect()).unwrap_or_default();
        for c in &h.conns {
            let local_only = util::is_loopback(&c.c.rip);
            if local_only && !app.show_local {
                continue;
            }
            let (remote, rc) = if let Some(k) = st.host_of_ip(&c.c.rip) {
                (st.name(k).to_string(), theme::host(k))
            } else if !c.c.rname.is_empty() {
                (short_host(&c.c.rname), th.fg)
            } else if util::is_tailnet(&c.c.rip) {
                (format!("{} (tailnet)", c.c.rip), th.info)
            } else if util::is_private(&c.c.rip) {
                (format!("{} (lan)", c.c.rip), th.dim)
            } else {
                (c.c.rip.clone(), th.dim)
            };
            let me = (st.name(i).to_string(), theme::host(i));
            let outside = !util::is_tailnet(&c.c.rip) && !util::is_private(&c.c.rip) && !local_only;
            // What carries it: the VPN when it leaves from the VPN's own
            // address, Tor when Tor is on and it goes to the internet.
            let via = if vpn_addrs.iter().any(|a| **a == c.c.lip) {
                "vpn"
            } else if tor_on && outside && c.c.process != "tor" {
                "tor"
            } else {
                ""
            };
            let inbound = c.c.dir == "in";
            let port = if inbound { c.c.lport } else { c.c.rport };
            let process = if c.c.process.is_empty() { "—".to_string() } else { c.c.process.clone() };
            let ((from, from_c), (to, to_c)) = if inbound { ((remote.clone(), rc), me) } else { (me, (remote.clone(), rc)) };
            let key = (i, process.clone(), remote, port, c.c.dir.clone());
            let e = rows.entry(key).or_insert(Row { host: i, process, from, from_c, to, to_c, port, via, rx: 0.0, tx: 0.0, count: 0, first: c.first });
            e.rx += c.rx_bps;
            e.tx += c.tx_bps;
            e.count += 1;
            e.first = e.first.max(c.first);
        }
    }
    let mut rows: Vec<Row> = rows.into_values().collect();
    rows.sort_by(|a, b| {
        (b.rx + b.tx).partial_cmp(&(a.rx + a.tx)).unwrap_or(std::cmp::Ordering::Equal).then(b.first.partial_cmp(&a.first).unwrap_or(std::cmp::Ordering::Equal))
    });
    let web = rows.iter().filter(|r| matches!(r.port, 80 | 443 | 8080 | 8443)).count();
    let total: f64 = rows.iter().map(|r| r.rx + r.tx).sum();
    let block = title(app, st, 1, NAMES[1], vec![s(format!("{} ", rows.len()), th.fg), muted(format!("· {web} web · {} ", util::rate(total)))]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    if rows.is_empty() {
        empty(f, inner, "No open connections.");
        return;
    }
    let w = inner.width as usize;
    let peak = rows.iter().map(|r| r.rx + r.tx).fold(1.0, f64::max);
    let height = (inner.height as usize).saturating_sub(1);
    let (sel, first) = window(app.sel(1), rows.len(), height);
    app.sel.insert((app.tab, 1), sel);
    let from_w = 15usize;
    let proc_w = 11usize;
    let to_w = w.saturating_sub(from_w + 3 + proc_w + 1 + 4 + 7 + 18).max(10);
    let mut lines: Vec<Line> = vec![Line::from(muted(format!(
        " {:<fw$} {:<tw$} {:<pw$} {:<3} {:>7}",
        "from", "  to", "program", "via", "port",
        fw = from_w, tw = to_w + 2, pw = proc_w
    )))];
    for (k, r) in rows.iter().enumerate().skip(first).take(height) {
        let active = r.rx + r.tx > 100.0;
        let pname = util::port_name(r.port);
        let label = if pname.is_empty() { format!(":{}", r.port) } else { pname.to_string() };
        let fade = |c: Color| if active { c } else { theme::mix(th.surface2, c, 0.6) };
        let to = if r.count > 1 { format!("{} ×{}", r.to, r.count) } else { r.to.clone() };
        let mut l = vec![s("▌", theme::host(r.host))];
        l.push(s(util::pad(&r.from, from_w), fade(r.from_c)));
        l.push(s(" → ", th.dim));
        l.push(s(util::pad(&to, to_w), fade(r.to_c)));
        l.push(s(" ", th.fg));
        l.push(glow(util::pad(&r.process, proc_w), r.first, 5.0, th.accent2, if active { th.fg } else { th.dim }));
        l.push(s(format!(" {:<3}", r.via), if r.via == "tor" { th.magenta } else { th.info }));
        l.push(s(util::pad_left(&label, 7), if matches!(r.port, 80 | 443 | 8080 | 8443) { th.info } else { th.muted }));
        if active {
            l.push(s(format!(" ↓{:>5}", util::rate_short(r.rx)), th.ok));
            l.push(s(format!(" ↑{:>5} ", util::rate_short(r.tx)), th.accent2));
            l.extend(line_bar((r.rx + r.tx) / peak, 4, th.accent2));
        } else {
            l.push(muted("   idle"));
        }
        lines.push(selected(Line::from(l), app.focus == 1 && k == sel));
    }
    f.render_widget(Paragraph::new(lines), inner);
}

/// lb-140-82-114-25-iad.github.com -> github.com; keeps the part a person
/// recognises.
fn short_host(name: &str) -> String {
    let parts: Vec<&str> = name.trim_end_matches('.').split('.').collect();
    if parts.len() <= 2 {
        return parts.join(".");
    }
    let tail2 = parts[parts.len() - 2..].join(".");
    // co.uk, com.tr, …: three parts.
    if ["co", "com", "net", "org", "gov", "ac", "edu"].contains(&parts[parts.len() - 2]) && parts.len() >= 3 {
        return parts[parts.len() - 3..].join(".");
    }
    tail2
}

// --- ports ------------------------------------------------------------------------------

/// The network cards a port answers on, in words, and how much that is to
/// worry about: security-manager's answer (the firewall counted) when it is
/// here, else the card its address belongs to.
fn cards(st: &State, i: usize, l: &crate::proto::Listen) -> (String, Role) {
    if l.scope == "local" {
        return ("lo".into(), Role::Muted);
    }
    let shield: Option<Vec<String>> = st.hosts[i]
        .shield
        .data
        .as_ref()
        .and_then(|d| d.get("ports"))
        .and_then(|p| p.as_array())
        .and_then(|ports| {
            let same = |p: &&serde_json::Value| util::field(p, "proto") == l.proto && p.get("port").and_then(|x| x.as_u64()) == Some(l.port as u64);
            let found = ports.iter().filter(same).find(|p| util::field(p, "scope") == l.scope).or_else(|| ports.iter().find(same))?;
            Some(found.get("reach")?.as_array()?.iter().filter_map(|x| x.as_str().map(String::from)).collect())
        });
    let list = match shield {
        Some(r) if !r.is_empty() => r,
        _ if !l.iface.is_empty() => vec![l.iface.clone()],
        _ => vec!["every card".to_string()],
    };
    let risky = list.iter().any(|c| c == "every card" || ["wl", "en", "eth", "usb", "ww"].iter().any(|p| c.starts_with(p)));
    let tailnet = list.iter().all(|c| c.starts_with("tailscale") || c == "lo");
    let role = if risky { Role::Warn } else if tailnet { Role::Ok } else { Role::Info };
    (list.join(", "), role)
}

fn ports(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let mut lines: Vec<(f64, Line)> = Vec::new();
    let w_inner = area.width.saturating_sub(4) as usize;
    let name_w = 12usize;
    let what_w = 16usize;
    let mut count = 0;
    let mut new = 0;
    for (i, h) in st.hosts.iter().enumerate() {
        if !shown(app, i) {
            continue;
        }
        let name = super::short(st.name(i));
        for p in &h.ports {
            if p.l.scope == "local" && !app.show_local {
                continue;
            }
            count += 1;
            if p.new {
                new += 1;
            }
            let (where_, role) = cards(st, i, &p.l);
            let what = if !p.l.process.is_empty() { p.l.process.clone() } else { util::port_name(p.l.port).to_string() };
            let mut l = vec![
                s("▌", theme::host(i)),
                s(util::pad(&name, name_w), theme::host(i)),
                s(format!("{:<3} ", p.l.proto), th.muted),
                glow(format!("{:>5} ", p.l.port), p.first, 10.0, th.warn, th.fg),
                s(util::pad(&what, what_w), th.fg),
                s(util::trunc(&format!(" {where_}"), w_inner.saturating_sub(name_w + what_w + 12)), theme::role(role)),
            ];
            if p.new {
                l.push(Span::styled(" NEW ", Style::new().fg(th.surface).bg(pulse(app.frame, th.warn)).add_modifier(Modifier::BOLD)));
            }
            let rank = if p.new { 3.0 } else { 0.0 } + if role == Role::Warn { 1.0 } else { 0.0 } + if p.l.scope == "local" { -1.0 } else { 0.0 };
            lines.push((rank, Line::from(l)));
        }
        for g in h.ports_gone.iter().filter(|g| util::now() - g.at < 120.0) {
            if g.l.scope == "local" && !app.show_local {
                continue;
            }
            let what = if !g.l.process.is_empty() { g.l.process.clone() } else { util::port_name(g.l.port).to_string() };
            lines.push((2.0, Line::from(vec![
                s("▌", theme::host(i)),
                s(util::pad(&name, name_w), theme::host(i)),
                muted(format!("{:<3} {:>5} ", g.l.proto, g.l.port)),
                Span::styled(util::pad(&what, what_w), Style::new().fg(th.muted).add_modifier(Modifier::CROSSED_OUT)),
                muted(format!(" closed {}", util::ago(g.at))),
            ])));
        }
    }
    lines.sort_by(|a, b| b.0.partial_cmp(&a.0).unwrap_or(std::cmp::Ordering::Equal));
    let block = title(app, st, 2, NAMES[2], vec![s(format!("{count} listening "), th.fg), if new > 0 { s(format!("{new} new "), th.warn) } else { muted("") }]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    if lines.is_empty() {
        empty(f, inner, "Nothing listens beyond this machine (a: show local ones).");
        return;
    }
    let mut out: Vec<Line> = vec![Line::from(muted(format!(" {:<nw$}{:<10}{:<what_w$} answers on", "machine", "port", "program", nw = name_w)))];
    let rows = (inner.height as usize).saturating_sub(1);
    let (sel, first) = window(app.sel(2), lines.len(), rows);
    app.sel.insert((app.tab, 2), sel);
    out.extend(lines.into_iter().enumerate().skip(first).take(rows).map(|(k, (_, l))| selected(l, app.focus == 2 && k == sel)));
    f.render_widget(Paragraph::new(out), inner);
}

// --- the local network ---------------------------------------------------------------

/// A device on a local network, as every machine that sees it says.
struct Dev {
    mac: String,
    ip: String,
    name: String,
    /// The machines whose neighbour table has it now.
    seen_by: Vec<usize>,
    router: bool,
    /// One of ours (its address is a machine's own).
    ours: Option<usize>,
    first_seen: f64,
    last_seen: f64,
    wifi: String,
}

fn rfc3339(s: &str) -> f64 {
    chrono::DateTime::parse_from_rfc3339(s).map(|d| d.timestamp() as f64).unwrap_or(0.0)
}

/// Every device: the neighbour tables now, then what security-manager's
/// device list saw in the last hour, named from that list.
fn devices_now(app: &App, st: &State) -> Vec<Dev> {
    // Each machine's own local addresses, from its sockets.
    let mut own: HashMap<String, usize> = HashMap::new();
    for (i, h) in st.hosts.iter().enumerate() {
        for c in &h.conns {
            if util::is_private(&c.c.lip) {
                own.insert(c.c.lip.clone(), i);
            }
        }
    }
    let mut devs: Vec<Dev> = Vec::new();
    let mut at: HashMap<String, usize> = HashMap::new();
    let mut add = |devs: &mut Vec<Dev>, mac: &str, ip: &str| -> usize {
        *at.entry(mac.to_string()).or_insert_with(|| {
            devs.push(Dev { mac: mac.to_string(), ip: ip.to_string(), name: String::new(), seen_by: Vec::new(), router: false, ours: None, first_seen: 0.0, last_seen: 0.0, wifi: String::new() });
            devs.len() - 1
        })
    };
    for (i, h) in st.hosts.iter().enumerate() {
        if !shown(app, i) {
            continue;
        }
        for n in &h.neigh {
            let k = add(&mut devs, &n.mac, &n.ip);
            let d = &mut devs[k];
            // An IPv4 address says more to a person than a link-local IPv6 one.
            if d.ip.contains(':') && !n.ip.contains(':') {
                d.ip = n.ip.clone();
            }
            if !d.seen_by.contains(&i) {
                d.seen_by.push(i);
            }
            d.router |= n.router;
            d.last_seen = util::now();
        }
    }
    let hour_ago = util::now() - 3600.0;
    for (i, h) in st.hosts.iter().enumerate() {
        let Some(list) = h.shield.data.as_ref().and_then(|d| d.get("devices")).and_then(|v| v.as_array()) else { continue };
        for v in list {
            let mac = util::field(v, "mac").to_lowercase();
            if mac.is_empty() {
                continue;
            }
            let seen = rfc3339(&util::field(v, "last_seen"));
            let known = devs.iter().any(|d| d.mac == mac);
            if !known && (seen < hour_ago || !shown(app, i)) {
                continue;
            }
            let k = add(&mut devs, &mac, &util::field(v, "ip"));
            let d = &mut devs[k];
            let name = util::field(v, "name");
            if !name.is_empty() {
                d.name = name;
            }
            let first = rfc3339(&util::field(v, "first_seen"));
            if first > 0.0 && (d.first_seen == 0.0 || first < d.first_seen) {
                d.first_seen = first;
            }
            d.last_seen = d.last_seen.max(seen);
            if d.wifi.is_empty() {
                d.wifi = util::field(v, "wifi");
            }
        }
    }
    for d in devs.iter_mut() {
        d.ours = own.get(&d.ip).copied();
    }
    devs.sort_by(|a, b| {
        let rank = |d: &Dev| (!d.router, d.ours.is_none(), d.seen_by.is_empty(), d.name.is_empty());
        rank(a).cmp(&rank(b)).then_with(|| ip_key(&a.ip).cmp(&ip_key(&b.ip)))
    });
    devs
}

/// 192.168.1.20 before 192.168.1.148: addresses in their number order.
fn ip_key(ip: &str) -> Vec<u32> {
    ip.split(['.', ':']).map(|p| p.parse().unwrap_or(u32::MAX)).collect()
}

fn devices(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let devs = devices_now(app, st);
    let now = util::now();
    let new = devs.iter().filter(|d| d.first_seen > 0.0 && now - d.first_seen < 86400.0).count();
    let block = title(app, st, 3, NAMES[3], vec![
        s(format!("{} devices ", devs.len()), th.fg),
        if new > 0 { s(format!("{new} new today "), th.warn) } else { muted("") },
    ]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    if devs.is_empty() {
        empty(f, inner, "No device seen on any machine's Wi-Fi or cable network (their neighbour tables are empty).");
        return;
    }
    let w = inner.width as usize;
    let name_w = (w / 4).clamp(10, 24);
    let wide = w >= 70;
    let mut lines: Vec<Line> = Vec::new();
    lines.push(Line::from(muted(format!(
        "  {:<nw$} {:<15} {}{}",
        "name",
        "address",
        if wide { format!("{:<18}", "mac") } else { String::new() },
        "seen by",
        nw = name_w
    ))));
    let rows = (inner.height as usize).saturating_sub(1);
    let (sel, first) = window(app.sel(3), devs.len(), rows);
    app.sel.insert((app.tab, 3), sel);
    for (k, d) in devs.iter().enumerate().skip(first).take(rows) {
        let here = !d.seen_by.is_empty();
        let newish = d.first_seen > 0.0 && now - d.first_seen < 86400.0;
        let (dot, dc) = if d.router {
            ("◈ ", th.info)
        } else if here {
            ("● ", if newish { th.warn } else { th.ok })
        } else {
            ("○ ", th.muted)
        };
        let name = match (d.ours, d.router, d.name.is_empty()) {
            (Some(i), _, _) => st.name(i).to_string(),
            (None, true, true) => "router".to_string(),
            (None, _, true) => "—".to_string(),
            _ => d.name.clone(),
        };
        let nc = d.ours.map(theme::host).unwrap_or(if d.name.is_empty() && !d.router { th.dim } else { th.fg });
        let mut l = vec![s(dot, dc), sb(util::pad(&name, name_w), nc), s(" ", th.fg), s(format!("{:<15} ", util::trunc(&d.ip, 15)), th.fg)];
        if wide {
            l.push(muted(format!("{:<18}", d.mac)));
        }
        if here {
            for i in &d.seen_by {
                l.push(s("▌", theme::host(*i)));
                l.push(s(format!("{} ", super::short(st.name(*i))), theme::host(*i)));
            }
        } else {
            l.push(muted(format!("seen {}", util::ago(d.last_seen))));
        }
        if newish {
            l.push(s(" new today", th.warn));
        } else if !d.wifi.is_empty() && app.zoom {
            l.push(muted(format!(" on {}", d.wifi)));
        }
        lines.push(selected(Line::from(l), app.focus == 3 && k == sel));
    }
    f.render_widget(Paragraph::new(lines), inner);
}
