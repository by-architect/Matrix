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
//   Connections    a line per machine, with what its traffic to the internet
//                  goes through (Tor, a VPN, the DNS server it asks) and the
//                  network it is on, then one per two machines Tailscale
//                  links. Red: on a Wi-Fi nobody trusts (`matrix security
//                  network trust`) with neither a VPN nor Tor
//   Ports          what each machine listens on, and on which network cards
//                  it answers (lo, tailscale0, the Wi-Fi's…), new ones lit up,
//                  closed ones fading out
//   Local network  every device on the machines' Wi-Fi or cable networks, now
//                  and in the last hour: on which Wi-Fi, and which machines
//                  saw it (their neighbour tables, no scan, and
//                  security-manager's device lists, which also name them)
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
use crate::hub::LinkState;
use crate::proto::Iface;
use crate::state::{HostState, Role, State};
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

/// How Tailscale carries the link between machines a and b right now:
/// "direct", "relay", or "" while nothing goes over it.
fn tailscale_path(st: &State, a: usize, b: usize) -> &'static str {
    let path = |from: usize, to: usize| {
        let peers = &st.hosts[from].ts.as_ref()?.peers;
        peers.iter().find(|p| p.ip == st.hosts[to].dev.ip && p.online && p.active).map(|p| p.path.as_str())
    };
    // An idle peer has only its relay to name: the end that is busy knows.
    let paths = [path(a, b), path(b, a)];
    if paths.iter().flatten().any(|p| p.starts_with("direct")) {
        "direct"
    } else if paths.iter().flatten().any(|p| !p.is_empty()) {
        "relay"
    } else {
        ""
    }
}

/// A Wi-Fi nobody trusts, with nothing around the traffic on it.
const UNTRUSTED: &str = "untrusted";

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
        UNTRUSTED => th.fail,
        "tor" => th.magenta,
        "vpn" => th.accent2,
        _ => th.surface2,
    }
}

/// What a machine reaches the internet by, and a Wi-Fi's name: a cable
/// before Wi-Fi before mobile data, as NetworkManager and Android choose.
fn uplink(h: &HostState) -> (&'static str, &str) {
    // A phone does not send its cards' addresses: there, traffic tells.
    let up = |n: &&Iface| !n.ssid.is_empty() || !n.addrs.is_empty() || n.rx_bps + n.tx_bps > 0.0;
    let nets = h.sys.as_ref().map(|s| s.nets.as_slice()).unwrap_or_default();
    for (kind, word) in [("ethernet", "cable"), ("wifi", "wifi"), ("mobile", "mobile")] {
        if let Some(n) = nets.iter().find(|n| n.kind == kind && up(n)) {
            return (word, &n.ssid);
        }
    }
    // A phone that answers, on no Wi-Fi and quiet just now.
    (if h.android() && h.online() { "mobile" } else { "" }, "")
}

/// The machine a PC's internet traffic leaves from, when it uses a Tailscale
/// exit node. A phone's Tailscale carries the tailnet's traffic only.
fn exit_node(h: &HostState) -> Option<&str> {
    h.ts.as_ref()?.peers.iter().find(|p| p.exit && !h.android()).map(|p| p.name.as_str())
}

/// What a machine's traffic to the internet passes through, nearest it first:
/// Tor and the VPN in Tor's order, else a Tailscale exit node.
fn chain(h: &HostState) -> Vec<&'static str> {
    let p = h.sys.as_ref().and_then(|s| s.privacy.clone()).unwrap_or_default();
    match (p.tor == "on", !p.vpn.is_empty()) {
        (true, true) if p.tor_order == "last" => vec!["vpn", "tor"],
        (true, true) => vec!["tor", "vpn"],
        (true, false) => vec!["tor"],
        (false, true) => vec!["vpn"],
        _ if exit_node(h).is_some() => vec!["tailscale"],
        _ => Vec::new(),
    }
}

/// The Wi-Fi a machine is on that nobody trusts, when nothing is around its
/// traffic there: no Tor, no VPN, no exit node.
fn exposed(st: &State, i: usize) -> Option<&str> {
    let h = &st.hosts[i];
    if !h.online() || !chain(h).is_empty() {
        return None;
    }
    h.sys.as_ref()?.nets.iter().map(|n| n.ssid.as_str()).find(|w| !w.is_empty() && st.trusts(w) == Some(false))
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
    let bare: Vec<bool> = (0..n).map(|i| exposed(st, i).is_some()).collect();
    let ways: Vec<Vec<&'static str>> = st.hosts.iter().zip(&bare).map(|(h, bare)| {
        let mut w = vec![if *bare { UNTRUSTED } else { uplink(h).0 }];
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

    // It goes on the bottom border, clear of the map and of the hint there.
    let mut room = (area.width as usize).saturating_sub(if app.focus == 0 { 24 } else { 4 });
    let mut legend = vec![s(" ", th.fg)];
    for w in used {
        let entry = format!("{w} ");
        if util::width(&entry) + 2 > room {
            break;
        }
        room -= util::width(&entry) + 2;
        legend.extend([s("━ ", way_color(w)), muted(entry)]);
    }

    let busy_total: f64 = edges.iter().chain(inet.iter()).map(|e| e.ab + e.ba).sum();
    let block = title(app, st, 0, NAMES[0], vec![muted(format!("{} between machines and out ", util::rate(busy_total)))]).title_bottom(Line::from(legend));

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
                ctx.print(x - 5.0, y + 5.0, Line::from(vec![s("● ", dot), sb(super::short(&h.dev.name), if bare[i] { th.fail } else if h.online() { c } else { th.muted })]));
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

enum End {
    Internet,
    Machine(usize),
    /// Not connected.
    Nowhere,
}

/// One line of the list: a machine, what its traffic goes through, and where.
struct Route {
    from: usize,
    to: End,
    /// Both ends may start talking, not only `from`.
    both: bool,
    through: Vec<(String, Color)>,
    note: (String, Color),
    /// On a Wi-Fi nobody trusts, with neither a VPN nor Tor.
    red: bool,
    /// Bytes per second to `from`, and from it.
    rate: (f64, f64),
}

/// The DNS server a machine asks, as a person knows it.
fn dns(st: &State, h: &HostState) -> Option<String> {
    let servers = &h.sys.as_ref()?.dns;
    // An IPv4 address says more to a person than its IPv6 twin.
    let ip = servers.iter().find(|a| !a.contains(':')).or(servers.first())?;
    Some(match ip.as_str() {
        "100.100.100.100" => "Tailscale".into(),
        "1.1.1.1" | "1.0.0.1" => "Cloudflare".into(),
        "8.8.8.8" | "8.8.4.4" => "Google".into(),
        "9.9.9.9" | "149.112.112.112" => "Quad9".into(),
        ip if util::is_loopback(ip) => "local".into(),
        ip if h.neigh.iter().any(|n| n.router && n.ip == ip) => "router".into(),
        ip => st.host_of_ip(ip).map(|k| st.name(k).to_string()).unwrap_or_else(|| util::trunc(ip, 24)),
    })
}

/// What stands between a machine and the internet, by name.
fn through(st: &State, h: &HostState) -> Vec<(String, Color)> {
    let ways = chain(h);
    let p = h.sys.as_ref().and_then(|s| s.privacy.as_ref());
    let mut out: Vec<(String, Color)> = ways
        .iter()
        .map(|way| {
            let name = match *way {
                "vpn" => p.filter(|p| p.vpn != p.vpn_iface).map(|p| p.vpn.clone()),
                "tailscale" => exit_node(h).map(|n| format!("via {n}")),
                _ => None,
            };
            (format!("{way} {}", name.unwrap_or_default()).trim_end().to_string(), way_color(way))
        })
        .collect();
    // Tor looks names up itself.
    if !ways.contains(&"tor") {
        out.extend(dns(st, h).map(|d| (format!("dns {d}"), t().info)));
    }
    out
}

/// Every machine's way to the internet, the red ones first, then every two
/// machines Tailscale links, then the machines that are not connected.
fn routes(app: &App, st: &State) -> Vec<Route> {
    let th = t();
    let n = st.hosts.len();
    let mut out = Vec::new();
    let mut away = Vec::new();
    for (i, h) in st.hosts.iter().enumerate().filter(|(i, _)| shown(app, *i)) {
        let route = Route { from: i, to: End::Internet, both: false, through: Vec::new(), note: (String::new(), th.muted), red: false, rate: (0.0, 0.0) };
        if !h.online() {
            let note = if let LinkState::Lost(why) = &h.link { format!("not connected: {why}") } else { "connecting…".into() };
            away.push(Route { to: End::Nowhere, note: (note, th.muted), ..route });
            continue;
        }
        let bare = exposed(st, i);
        let note = match (bare, uplink(h)) {
            (Some(wifi), _) => format!("Wi-Fi {wifi}: not trusted, no VPN or Tor"),
            (_, ("wifi", wifi)) if st.trusts(wifi) == Some(false) => format!("Wi-Fi {wifi} (not trusted)"),
            (_, ("wifi", wifi)) => format!("Wi-Fi {wifi}"),
            (_, ("mobile", _)) => "mobile data".into(),
            (_, (kind, _)) => kind.into(),
        };
        // Tailnet traffic rides inside the Wi-Fi or cable counters.
        let ((rx, tx), (trx, ttx)) = (h.wan(), h.tailnet_rate());
        out.push(Route { through: through(st, h), note: (note, th.dim), red: bare.is_some(), rate: ((rx - trx).max(0.0), (tx - ttx).max(0.0)), ..route });
    }
    out.sort_by_key(|r| !r.red);
    for i in 0..n {
        for j in (i + 1)..n {
            let up = st.hosts[i].online() && st.hosts[j].online() || st.peer_online(i, j).unwrap_or(false);
            let (there, back) = (st.fleet.may_reach(i, j), st.fleet.may_reach(j, i));
            if !up || !(there || back) || app.only.is_some_and(|o| o != i && o != j) {
                continue;
            }
            let (a, b) = if there { (i, j) } else { (j, i) };
            let note = match tailscale_path(st, i, j) {
                "direct" => ("direct".to_string(), th.ok),
                "relay" => ("through a relay".to_string(), th.warn),
                _ => ("idle".to_string(), th.muted),
            };
            out.push(Route { from: a, to: End::Machine(b), both: there && back, through: vec![("tailscale".into(), way_color("tailscale"))], note, red: false, rate: (st.flow(b, a), st.flow(a, b)) });
        }
    }
    out.append(&mut away);
    out
}

fn connections(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let rows = routes(app, st);
    let count = |what: fn(&Route) -> bool| rows.iter().filter(|r| what(r)).count();
    let red = count(|r| r.red);
    let mut block = title(app, st, 1, NAMES[1], vec![
        muted(format!("{} to the internet · {} between machines ", count(|r| matches!(r.to, End::Internet)), count(|r| matches!(r.to, End::Machine(_))))),
        if red > 0 { s(format!("· {red} on an untrusted Wi-Fi "), th.fail) } else { muted("") },
    ]);
    if red > 0 {
        block = block.title_bottom(Line::from(muted(" your own Wi-Fi? matrix security network trust ")));
    }
    let inner = block.inner(area);
    f.render_widget(block, area);
    let w = inner.width as usize;
    let height = inner.height as usize;
    let (sel, first) = window(app.sel(1), rows.len(), height);
    app.sel.insert((app.tab, 1), sel);
    // Three columns that line up: the machine, what is between, the far end.
    let name = |i: usize| if w < 70 { super::short(st.name(i)) } else { st.name(i).to_string() };
    let far = |r: &Route| if let End::Machine(k) = r.to { name(k) } else { "internet".to_string() };
    let between = |r: &Route| r.through.iter().map(|(x, _)| util::width(x) + 3).sum::<usize>().saturating_sub(3);
    let widest = |width: &dyn Fn(&Route) -> usize| rows.iter().map(width).max().unwrap_or(0);
    let from_w = widest(&|r| util::width(&name(r.from)));
    let far_w = widest(&|r| util::width(&far(r)));
    let between_w = widest(&between);
    let mut lines: Vec<Line> = Vec::new();
    for (k, r) in rows.iter().enumerate().skip(first).take(height) {
        let c = |c: Color| if r.red { th.fail } else { c };
        let arrow = |text: &str| s(text.to_string(), c(th.dim));
        let away = matches!(r.to, End::Nowhere);
        let mut l = vec![s(" ", th.fg), sb(util::pad(&name(r.from), from_w), if away { th.muted } else { c(theme::host(r.from)) })];
        if away {
            l.push(muted(format!("   {}", r.note.0)));
            lines.push(selected(Line::from(l), app.focus == 1 && k == sel));
            continue;
        }
        l.push(arrow(if r.through.is_empty() { "   " } else if r.both { " ← " } else { " → " }));
        for (j, (text, color)) in r.through.iter().enumerate() {
            if j > 0 {
                l.push(arrow(" → "));
            }
            l.push(s(text.clone(), c(*color)));
        }
        l.push(s(" ".repeat(between_w - between(r)), th.fg));
        l.push(arrow(" → "));
        l.push(sb(util::pad(&far(r), far_w), c(if let End::Machine(k) = r.to { theme::host(k) } else { th.info })));
        if app.zoom && w >= 100 {
            let speed = |mark: &str, bps: f64| format!(" {mark} {:>5}", if bps < 300.0 { "—".into() } else { util::rate_short(bps) });
            l.push(s(format!(" {}", speed("↓", r.rate.0)), c(th.ok)));
            l.push(s(speed("↑", r.rate.1), c(th.accent2)));
        }
        l.push(s(format!("  {}", r.note.0), c(r.note.1)));
        lines.push(selected(Line::from(l), app.focus == 1 && k == sel));
    }
    f.render_widget(Paragraph::new(lines), inner);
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
                s(format!(" {}", util::pad(&name, name_w)), theme::host(i)),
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
                s(format!(" {}", util::pad(&name, name_w)), theme::host(i)),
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

/// A device on a local network, as every machine that saw it says.
#[derive(Default)]
struct Dev {
    mac: String,
    ip: String,
    name: String,
    /// The machines that saw it, and when each did.
    seen_by: Vec<(usize, f64)>,
    /// One of them has it in its neighbour table now.
    here: bool,
    router: bool,
    /// One of ours (its address is a machine's own).
    ours: Option<usize>,
    first_seen: f64,
    /// The Wi-Fi it was seen on, and when. CABLE when nobody can name one.
    wifi: String,
    wifi_at: f64,
}

/// What security-manager writes for a network that is no Wi-Fi.
pub(super) const CABLE: &str = "unknown";

impl Dev {
    fn seen(&mut self, host: usize, at: f64, wifi: &str) {
        match self.seen_by.iter_mut().find(|(h, _)| *h == host) {
            Some(s) => s.1 = s.1.max(at),
            None => self.seen_by.push((host, at)),
        }
        // A machine that knows the Wi-Fi's name counts more than one on a
        // cable, then the last one.
        let says = |w: &str| match w {
            "" => 0,
            CABLE => 1,
            _ => 2,
        };
        if (says(wifi), at) > (says(&self.wifi), self.wifi_at) {
            (self.wifi, self.wifi_at) = (wifi.to_string(), at);
        }
    }

    fn last_seen(&self) -> f64 {
        self.seen_by.iter().map(|s| s.1).fold(0.0, f64::max)
    }
}

fn rfc3339(s: &str) -> f64 {
    chrono::DateTime::parse_from_rfc3339(s).map(|d| d.timestamp() as f64).unwrap_or(0.0)
}

/// Every device in security-manager's lists, from each machine's answer.
fn recorded(st: &State) -> impl Iterator<Item = &serde_json::Value> {
    st.hosts.iter().filter_map(|h| h.shield.data.as_ref()?.get("devices")?.as_array()).flatten()
}

/// Who saw a recorded device, when, and on which Wi-Fi. A machine not rebuilt
/// yet names only the last one.
fn sightings(st: &State, v: &serde_json::Value) -> Vec<(usize, f64, String)> {
    let one = |v: &serde_json::Value, host: &str| Some((st.fleet.by_name(&util::field(v, host))?, rfc3339(&util::field(v, "last_seen")), util::field(v, "wifi")));
    match v.get("seen_by").and_then(|s| s.as_array()) {
        Some(all) => all.iter().filter_map(|x| one(x, "host")).collect(),
        None => one(v, "last_host").into_iter().collect(),
    }
}

/// The Wi-Fi of the network each machine's card is on, by (machine, card). A
/// cable has no name, but its router does: the Wi-Fi another machine saw that
/// router on.
pub(super) fn networks(st: &State) -> HashMap<(usize, String), String> {
    let mut out = HashMap::new();
    for (i, h) in st.hosts.iter().enumerate() {
        for n in h.sys.iter().flat_map(|s| &s.nets).filter(|n| matches!(n.kind.as_str(), "wifi" | "ethernet")) {
            let router = h.neigh.iter().find(|x| x.router && x.dev == n.name).map(|x| x.mac.as_str());
            let by_router = || {
                let seen = recorded(st).filter(|v| router.is_some_and(|r| util::field(v, "mac").eq_ignore_ascii_case(r))).flat_map(|v| sightings(st, v));
                seen.filter(|s| !s.2.is_empty() && s.2 != CABLE).max_by(|a, b| a.1.total_cmp(&b.1)).map(|s| s.2)
            };
            let name = if !n.ssid.is_empty() { Some(n.ssid.clone()) } else { by_router() };
            // A Wi-Fi card whose Wi-Fi nobody knows stays without a name.
            let name = name.unwrap_or_else(|| if n.kind == "wifi" { String::new() } else { CABLE.to_string() });
            out.insert((i, n.name.clone()), name);
        }
    }
    out
}

/// Every device: the neighbour tables now, then what security-manager's
/// device lists saw in the last hour, which also name them.
fn devices_now(app: &App, st: &State) -> Vec<Dev> {
    // Each machine's own local addresses, from its cards and its sockets.
    let mut own: HashMap<&str, usize> = HashMap::new();
    for (i, h) in st.hosts.iter().enumerate() {
        let cards = h.sys.iter().flat_map(|s| &s.nets).filter(|n| matches!(n.kind.as_str(), "wifi" | "ethernet")).flat_map(|n| &n.addrs);
        own.extend(cards.chain(h.conns.iter().map(|c| &c.c.lip)).filter(|a| util::is_private(a)).map(|a| (a.as_str(), i)));
    }
    let networks = networks(st);
    let mut devs: HashMap<String, Dev> = HashMap::new();
    let (now, hour_ago) = (util::now(), util::now() - 3600.0);
    for (i, h) in st.hosts.iter().enumerate().filter(|(i, _)| shown(app, *i)) {
        for n in &h.neigh {
            let d = devs.entry(n.mac.clone()).or_default();
            // An IPv4 address says more to a person than a link-local IPv6 one.
            if d.ip.is_empty() || d.ip.contains(':') && !n.ip.contains(':') {
                d.ip = n.ip.clone();
            }
            d.here = true;
            d.router |= n.router;
            d.seen(i, now, networks.get(&(i, n.dev.clone())).map(String::as_str).unwrap_or(""));
        }
    }
    for v in recorded(st) {
        let mac = util::field(v, "mac").to_lowercase();
        let mut seen = sightings(st, v);
        seen.retain(|(host, at, _)| *at >= hour_ago && shown(app, *host));
        if mac.is_empty() || seen.is_empty() && !devs.contains_key(&mac) {
            continue;
        }
        let d = devs.entry(mac).or_default();
        for (host, at, wifi) in seen {
            // One on a cable: the network its cable is on now.
            let mut cables = st.hosts[host].sys.iter().flat_map(|s| &s.nets).filter(|n| n.kind == "ethernet").filter_map(|n| networks.get(&(host, n.name.clone())));
            let named = if wifi == CABLE { cables.find(|w| *w != CABLE) } else { None };
            d.seen(host, at, named.unwrap_or(&wifi));
        }
        let name = util::field(v, "name");
        if !name.is_empty() {
            d.name = name;
        }
        if d.ip.is_empty() {
            d.ip = util::field(v, "ip");
        }
        let first = rfc3339(&util::field(v, "first_seen"));
        if first > 0.0 && (d.first_seen == 0.0 || first < d.first_seen) {
            d.first_seen = first;
        }
    }
    let mut devs: Vec<Dev> = devs.into_iter().map(|(mac, d)| Dev { ours: own.get(d.ip.as_str()).copied(), mac, ..d }).collect();
    for d in devs.iter_mut() {
        d.seen_by.sort_by(|a, b| b.1.total_cmp(&a.1).then(a.0.cmp(&b.0)));
    }
    // A network's devices together, this machine's network first: its router,
    // our machines, then the rest, the ones that are gone last.
    let mine = |wifi: &str| networks.iter().any(|((host, _), name)| *host == 0 && name == wifi);
    devs.sort_by(|a, b| {
        let rank = |d: &Dev| (!mine(&d.wifi), d.wifi == CABLE || d.wifi.is_empty(), d.wifi.clone(), !d.router, !d.here, d.ours.is_none(), d.name.is_empty());
        rank(a).cmp(&rank(b)).then_with(|| ip_key(&a.ip).cmp(&ip_key(&b.ip))).then_with(|| a.mac.cmp(&b.mac))
    });
    devs
}

/// The machines' names, each in its colour, `w` wide: in full when they fit,
/// else short, and the ones there is no room for counted.
fn names<'a>(st: &State, hosts: &[usize], w: usize) -> Vec<Span<'a>> {
    let whole = hosts.iter().map(|i| util::width(st.name(*i)) + 1).sum::<usize>() <= w + 1;
    let mut out = Vec::new();
    let mut used = 0;
    for (k, i) in hosts.iter().enumerate() {
        let name = if whole { st.name(*i).to_string() } else { super::short(st.name(*i)) };
        let left = hosts.len() - k;
        if k > 0 && used + util::width(&name) + if left > 1 { 4 } else { 0 } > w {
            out.push(muted(format!("+{left}")));
            used += 1 + left.to_string().len();
            break;
        }
        let name = util::trunc(&name, w.saturating_sub(used));
        used += util::width(&name) + 1;
        out.push(s(format!("{name} "), theme::host(*i)));
    }
    out.push(s(" ".repeat(w.saturating_sub(used)), t().fg));
    out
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
    let name = |d: &Dev| match (d.ours, d.router, d.name.is_empty()) {
        (Some(i), _, _) => st.name(i).to_string(),
        (None, true, true) => "router".to_string(),
        (None, _, true) => "—".to_string(),
        _ => d.name.clone(),
    };
    let wifi = |d: &Dev| match d.wifi.as_str() {
        CABLE => "cable".to_string(),
        "" => "—".to_string(),
        w => w.to_string(),
    };
    let newish = |d: &Dev| d.first_seen > 0.0 && now - d.first_seen < 86400.0;
    // What a narrow panel leaves out: the mac, then the address, then when.
    let w = inner.width as usize;
    let (mac_w, ip_w, when_w) = (if w >= 110 { 18 } else { 0 }, if w >= 56 { 16 } else { 0 }, if w < 40 { 0 } else if w >= 82 && new > 0 { 18 } else { 8 });
    let widest = |text: &dyn Fn(&Dev) -> String, least: usize, most: usize| devs.iter().map(|d| util::width(&text(d))).max().unwrap_or(0).clamp(least, most);
    let name_w = widest(&name, 4, (w / 4).max(8));
    let wifi_w = widest(&wifi, 5, (w / 5).clamp(7, 24));
    let by_w = w.saturating_sub(2 + name_w + 1 + ip_w + mac_w + wifi_w + 1 + when_w).min(60);
    let mut lines: Vec<Line> = vec![Line::from(muted(format!(
        "  {} {}{}{} {}{}",
        util::pad("name", name_w),
        util::pad("address", ip_w),
        util::pad("mac", mac_w),
        util::pad("wi-fi", wifi_w),
        util::pad("seen by", by_w),
        util::pad("seen", when_w)
    )))];
    let rows = (inner.height as usize).saturating_sub(1);
    let (sel, first) = window(app.sel(3), devs.len(), rows);
    app.sel.insert((app.tab, 3), sel);
    for (k, d) in devs.iter().enumerate().skip(first).take(rows) {
        let (dot, dc) = if d.router && d.here {
            ("◈ ", th.info)
        } else if d.here {
            ("● ", if newish(d) { th.warn } else { th.ok })
        } else {
            ("○ ", th.muted)
        };
        let nc = match d.ours {
            Some(i) if exposed(st, i).is_some() => th.fail,
            Some(i) => theme::host(i),
            None => if d.name.is_empty() && !d.router { th.dim } else { th.fg },
        };
        let mut l = vec![s(dot, dc), sb(util::pad(&name(d), name_w), nc), s(format!(" {}", util::pad(&d.ip, ip_w)), th.fg), muted(util::pad(&d.mac, mac_w))];
        l.push(s(format!("{} ", util::pad(&wifi(d), wifi_w)), th.dim));
        l.extend(names(st, &d.seen_by.iter().map(|x| x.0).collect::<Vec<_>>(), by_w));
        let when = if d.here { "now".to_string() } else { util::ago(d.last_seen()) };
        l.push(s(util::pad(&when, when_w.min(8)), if d.here { th.ok } else { th.muted }));
        if newish(d) && when_w > 8 {
            l.push(s(" new today", th.warn));
        }
        lines.push(selected(Line::from(l), app.focus == 3 && k == sel));
    }
    f.render_widget(Paragraph::new(lines), inner);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::{Tab, tests::filled};
    use crate::proto::*;
    use ratatui::{Terminal, backend::TestBackend};
    use serde_json::{Value, json};

    const DAY: i64 = 86400;

    fn ago(secs: i64) -> String {
        (chrono::Local::now() - chrono::Duration::seconds(secs)).to_rfc3339()
    }

    /// nebuchadnezzar on Home through Tor and a VPN, mjolnir on the cable of
    /// the same network, the phone on a café's Wi-Fi.
    fn home_and_away(devices: Value) -> State {
        let mut st = filled();
        let card = |name: &str, kind: &str, ssid: &str, addr: &str| Iface { name: name.into(), kind: kind.into(), ssid: ssid.into(), addrs: vec![addr.into()], ..Default::default() };
        let mut sys = |i: usize, card: Iface, dns: &[&str]| {
            let s = st.hosts[i].sys.as_mut().unwrap();
            s.nets = vec![card];
            s.dns = dns.iter().map(|d| d.to_string()).collect();
        };
        sys(0, card("wlp1s0", "wifi", "Home", "192.168.1.149"), &["100.100.100.100"]);
        sys(1, card("enp3s0", "ethernet", "", "192.168.1.150"), &["fe80::1", "192.168.1.1"]);
        sys(2, card("wlan0", "wifi", "Cafe", ""), &["203.0.113.53"]);
        // A second port with nothing in it.
        st.hosts[1].sys.as_mut().unwrap().nets.insert(0, Iface { name: "enp2s0".into(), kind: "ethernet".into(), ..Default::default() });
        st.hosts[0].sys.as_mut().unwrap().privacy = Some(Privacy { tor: "on".into(), tor_order: "first".into(), vpn: "work".into(), vpn_iface: "tunvpn0".into(), ..Default::default() });
        let neigh = |dev: &str, list: &[(&str, &str, bool)]| list.iter().map(|(ip, mac, router)| Neigh { ip: ip.to_string(), mac: mac.to_string(), dev: dev.into(), router: *router, ..Default::default() }).collect();
        st.hosts[0].neigh = neigh("wlp1s0", &[("192.168.1.1", "aa:01", true), ("192.168.1.89", "aa:89", false)]);
        st.hosts[1].neigh = neigh("enp3s0", &[("192.168.1.1", "aa:01", true), ("192.168.1.50", "aa:50", false)]);
        st.hosts[2].neigh = neigh("wlan0", &[("10.0.0.1", "cc:01", true)]);
        let peer = |to: usize, active: bool, path: &str| Peer { ip: st.hosts[to].dev.ip.clone(), online: true, active, path: path.into(), ..Default::default() };
        let peers = [vec![peer(1, true, "direct 192.0.2.1:41641"), peer(2, true, "relay fra")], vec![peer(0, true, "relay fra"), peer(2, false, "relay fra")], vec![]];
        for (h, peers) in st.hosts.iter_mut().zip(peers) {
            h.ts = Some(Tailscale { state: "Running".into(), peers, ..Default::default() });
        }
        st.hosts[0].shield.data = Some(json!({"devices": devices, "wifi": [{"wifi": "Home", "trusted": true}, {"wifi": "Cafe", "trusted": false}]}));
        st
    }

    /// The tab, showing every machine or one.
    fn app(only: Option<usize>) -> App {
        let mut app = App::new(Tab::Network, 3);
        app.only = only;
        app
    }

    /// The Connections list, one string per line.
    fn listed(app: &App, st: &State) -> Vec<String> {
        let line = |r: &Route| {
            let far = match r.to {
                End::Internet => "internet",
                End::Machine(k) => st.name(k),
                End::Nowhere => return format!("{} {}", st.name(r.from), r.note.0),
            };
            let through: String = r.through.iter().map(|(x, _)| format!("{x} → ")).collect();
            format!("{}{} {} {through}{far} | {}", if r.red { "RED " } else { "" }, st.name(r.from), if r.both { "←" } else { "→" }, r.note.0)
        };
        routes(app, st).iter().map(line).collect()
    }

    #[test]
    fn connections_are_each_way_out_and_each_tailscale_link() {
        let mut st = home_and_away(json!([]));
        assert_eq!(listed(&app(None), &st), [
            "RED logos → dns 203.0.113.53 → internet | Wi-Fi Cafe: not trusted, no VPN or Tor",
            "nebuchadnezzar → tor → vpn work → internet | Wi-Fi Home",
            "mjolnir → dns router → internet | cable",
            "nebuchadnezzar ← tailscale → mjolnir | direct",
            "nebuchadnezzar ← tailscale → logos | through a relay",
            "mjolnir ← tailscale → logos | idle",
        ]);
        // One machine only: its own lines.
        assert_eq!(listed(&app(Some(1)), &st).len(), 3);
        // Tor last, then the VPN alone, which leaves the names to its DNS server.
        st.hosts[0].sys.as_mut().unwrap().privacy.as_mut().unwrap().tor_order = "last".into();
        assert!(listed(&app(None), &st)[1].contains("→ vpn work → tor → internet"));
        st.hosts[0].sys.as_mut().unwrap().privacy.as_mut().unwrap().tor.clear();
        assert!(listed(&app(None), &st)[1].contains("→ vpn work → dns Tailscale → internet"));
        // Two machines that may not reach each other are not linked, and one
        // that may only be reached is on the right.
        st.fleet.devices[0].reaches = Some(vec![]);
        st.fleet.devices[1].reaches = Some(vec!["nebuchadnezzar".into()]);
        let list = listed(&app(None), &st);
        assert!(list.contains(&"mjolnir → tailscale → nebuchadnezzar | direct".to_string()) && list.contains(&"logos → tailscale → nebuchadnezzar | through a relay".to_string()), "{list:?}");
        st.fleet.devices[2].reaches = Some(vec![]);
        assert!(!listed(&app(None), &st).iter().any(|l| l.contains("tailscale") && l.contains("logos")));
        // A machine that is away is one line at the end.
        st.apply(crate::hub::Event::Link(1, crate::hub::LinkState::Lost("SSH is not running there".into())));
        assert_eq!(listed(&app(None), &st).last().unwrap(), "mjolnir not connected: SSH is not running there");
    }

    #[test]
    fn mobile_data_and_ethernet_need_no_wifi_trust_mark() {
        let mut st = home_and_away(json!([]));
        let phone = &mut st.hosts[2].sys.as_mut().unwrap().nets[0];
        phone.name = "rmnet0".into();
        phone.kind = "mobile".into();
        phone.ssid.clear();
        phone.rx_bps = 1.0;
        assert_eq!((exposed(&st, 1), exposed(&st, 2)), (None, None));
        assert!(listed(&app(None), &st).iter().any(|line| line.starts_with("logos →") && line.ends_with("mobile data")));
    }

    #[test]
    fn an_untrusted_wifi_is_red_until_something_covers_the_traffic() {
        let mut st = home_and_away(json!([]));
        assert_eq!((exposed(&st, 0), exposed(&st, 1), exposed(&st, 2)), (None, None, Some("Cafe")));
        // The laptop there, with nothing on, a VPN, or an exit node.
        let go = |st: &mut State, wifi: &str| st.hosts[0].sys.as_mut().unwrap().nets[0].ssid = wifi.into();
        go(&mut st, "Cafe");
        assert_eq!(exposed(&st, 0), None, "Tor and the VPN are on");
        let privacy = st.hosts[0].sys.as_mut().unwrap().privacy.take();
        assert_eq!(exposed(&st, 0), Some("Cafe"));
        st.hosts[0].ts.as_mut().unwrap().peers[0].exit = true;
        assert_eq!(exposed(&st, 0), None);
        assert!(listed(&app(None), &st).iter().any(|l| l.contains("tailscale via") && l.contains("Wi-Fi Cafe (not trusted)")), "{:?}", listed(&app(None), &st));
        st.hosts[0].ts.as_mut().unwrap().peers[0].exit = false;
        // Our own hotspots need no mark; an unknown Wi-Fi is not trusted.
        for (wifi, bare) in [("Home", false), ("Logos", false), ("mjolnir-hotspot", false), ("Logos 2", true), ("home", true)] {
            go(&mut st, wifi);
            assert_eq!(exposed(&st, 0).is_some(), bare, "{wifi}");
        }
        // Nothing is red before a machine has said which ones are trusted.
        st.hosts[0].shield.data = None;
        assert_eq!((exposed(&st, 0), exposed(&st, 2)), (None, None));
        st.hosts[0].sys.as_mut().unwrap().privacy = privacy;
    }

    #[test]
    fn every_device_says_who_saw_it_and_on_which_wifi() {
        let at = |host: &str, secs: i64, wifi: &str| json!({"host": host, "last_seen": ago(secs), "wifi": wifi});
        let st = home_and_away(json!([
            // The router, by which the cable's network is Home too.
            {"mac": "AA:01", "ip": "192.168.1.1", "first_seen": ago(90 * DAY), "seen_by": [at("mjolnir", 60, "unknown"), at("nebuchadnezzar", 9 * DAY, "Home")]},
            {"mac": "aa:89", "name": "printer", "ip": "192.168.1.89", "first_seen": ago(90 * DAY), "seen_by": [at("mjolnir", 60, "unknown"), at("nebuchadnezzar", 120, "Home")]},
            {"mac": "aa:20", "name": "tablet", "ip": "192.168.1.20", "first_seen": ago(1500), "seen_by": [at("mjolnir", 1500, "unknown"), at("nebuchadnezzar", 2 * DAY, "Office")]},
            // From a machine not rebuilt yet, and from one that is gone.
            {"mac": "aa:21", "name": "old form", "ip": "192.168.1.21", "last_seen": ago(600), "last_host": "nebuchadnezzar", "wifi": "Home"},
            {"mac": "aa:22", "name": "yesterday", "ip": "192.168.1.22", "seen_by": [at("mjolnir", DAY, "unknown")]},
            {"mac": "aa:23", "name": "stranger", "ip": "192.168.1.23", "seen_by": [at("no-such-machine", 60, "Home")]}
        ]));
        let seen = |app: &App| -> Vec<(String, String, Vec<usize>, bool)> {
            devices_now(app, &st).into_iter().map(|d| (if d.name.is_empty() { d.ip } else { d.name }, d.wifi, d.seen_by.iter().map(|s| s.0).collect(), d.here)).collect()
        };
        let row = |name: &str, wifi: &str, by: &[usize], here: bool| (name.to_string(), wifi.to_string(), by.to_vec(), here);
        assert_eq!(seen(&app(None)), [
            row("192.168.1.1", "Home", &[0, 1], true),
            row("printer", "Home", &[0, 1], true),
            row("192.168.1.50", "Home", &[1], true),
            row("tablet", "Home", &[1], false),
            row("old form", "Home", &[0], false),
            row("10.0.0.1", "Cafe", &[2], true),
        ]);
        assert_eq!(seen(&app(Some(0))).iter().map(|d| d.0.as_str()).collect::<Vec<_>>(), ["192.168.1.1", "printer", "old form"]);

        let mut st = st;
        let mut show = |w: u16, zoom: bool| {
            let mut app = app(None);
            (app.focus, app.zoom, app.ticker) = (3, zoom, false);
            crate::app::print_frame(&mut app, &mut st, w, 43)
        };
        for (w, zoom) in [(195, false), (195, true), (120, true), (80, true)] {
            let text = show(w, zoom);
            let line = |name: &str| text.lines().find(|l| l.contains(name)).unwrap_or_else(|| panic!("no {name} at {w}\n{text}")).to_string();
            assert!(line("○ tablet").contains("Home") && line("○ tablet").contains("mjolnir") && line("○ tablet").contains("25m ago"), "{w}\n{text}");
            assert!(line("● printer").contains("Home") && line("● printer").contains("nebuchadn") && line("● printer").contains("now"), "{w}\n{text}");
        }
        let text = show(195, false);
        assert!(!text.contains('▌'), "no bar before a row\n{text}");
        assert!(text.contains("25m ago  new today") && text.contains("━ untrusted"), "{text}");
    }

    #[test]
    fn the_red_ones_are_drawn_in_red() {
        let mut st = home_and_away(json!([]));
        let mut app = app(None);
        (app.focus, app.zoom) = (1, true);
        let mut term = Terminal::new(TestBackend::new(120, 20)).unwrap();
        term.draw(|f| crate::ui::draw(f, &mut app, &mut st)).unwrap();
        let buf = term.backend().buffer();
        // The colours of a row's words, by what the row starts with.
        let colors = |name: &str| -> Vec<Color> {
            let y = (0..20).find(|y| (3..3 + name.len() as u16).map(|x| buf[(x, *y)].symbol()).collect::<String>() == name).unwrap_or_else(|| panic!("no {name}"));
            (3..118).filter(|x| buf[(*x, y)].symbol() != " ").map(|x| buf[(x, y)].fg).collect()
        };
        assert!(colors("logos").iter().all(|c| *c == t().fail));
        assert!(colors("mjolnir").iter().all(|c| *c != t().fail));
    }

    #[test]
    fn names_that_do_not_fit_are_counted() {
        let st = filled();
        let shown = |hosts: &[usize], w: usize| {
            let text: String = names(&st, hosts, w).iter().map(|s| s.content.to_string()).collect();
            assert_eq!(util::width(&text), w.max(util::width(&text)), "{text:?}");
            text.trim_end().to_string()
        };
        assert_eq!(shown(&[0, 1], 22), "nebuchadnezzar mjolnir");
        assert_eq!(shown(&[0, 1], 18), "nebuchadn… mjolnir");
        assert_eq!(shown(&[0, 1, 2], 20), "nebuchadn… +2");
        assert_eq!(shown(&[0], 6), "nebuc…");
        assert_eq!(shown(&[], 6), "");
    }
}
