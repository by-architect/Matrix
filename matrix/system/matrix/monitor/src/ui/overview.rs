// overview — every machine at a glance: one card each (CPU, memory, disk,
// network, temperature, battery, what runs, health), what needs a person
// in plain words, the last hour of events as one lane per machine, and
// what is moving right now. Every card is a panel: full screen, it adds
// every disk and network link, the busiest programs, what runs and the
// machine's newest records.

use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::Style;
use ratatui::text::{Line, Span};
use ratatui::widgets::{Paragraph, Wrap};

use crate::app::App;
use crate::hub::LinkState;
use crate::state::{Role, State, disk_label};
use crate::ui::theme::{self, t};
use crate::ui::widgets::*;
use crate::ui::{empty, frame, place, window};
use crate::util;

pub fn draw(f: &mut Frame, area: Rect, app: &mut App, st: &mut State) {
    let hosts = st.hosts.len();
    if app.zoom {
        match app.focus {
            k if k < hosts => card(f, area, app, st, k),
            k if k == hosts => attention(f, area, app, st),
            k if k == hosts + 1 => pulse_lanes(f, area, app, st),
            _ => now_panel(f, area, app, st),
        }
        return;
    }
    let n = st.hosts.len().max(1);
    let per_row = if area.width as usize / n >= 44 { n } else { (area.width as usize / 44).max(1) };
    let rows = n.div_ceil(per_row);
    let card_h = 13u16;
    let cards_h = (card_h * rows as u16).min(area.height.saturating_sub(8));
    let [cards, rest] = Layout::vertical([Constraint::Length(cards_h), Constraint::Min(0)]).areas(area);

    // Cards.
    let row_areas = Layout::vertical(vec![Constraint::Length(card_h); rows]).split(cards);
    for (r, row) in row_areas.iter().enumerate() {
        let cols = Layout::horizontal(vec![Constraint::Ratio(1, per_row as u32); per_row]).split(*row);
        for c in 0..per_row {
            let i = r * per_row + c;
            if i < st.hosts.len() {
                let r = place(app, i, cols[c]);
                card(f, r, app, st, i);
            }
        }
    }

    let [left, right] = Layout::horizontal([Constraint::Percentage(55), Constraint::Percentage(45)]).areas(rest);
    let pulse_h = (st.hosts.len() as u16 * 2 + 4).min(right.height / 2 + 2);
    let [top, bottom] = Layout::vertical([Constraint::Length(pulse_h), Constraint::Min(0)]).areas(right);
    let (left, top, bottom) = (place(app, hosts, left), place(app, hosts + 1, top), place(app, hosts + 2, bottom));
    attention(f, left, app, st);
    pulse_lanes(f, top, app, st);
    now_panel(f, bottom, app, st);
}

fn card(f: &mut Frame, area: Rect, app: &App, st: &State, i: usize) {
    let th = t();
    let h = &st.hosts[i];
    let selected = app.host == i;
    let (dot_c, state_word) = match &h.link {
        LinkState::Online { agent, .. } if agent == "full" || agent == "android" => (pulse(app.frame + i as u64 * 5, th.ok), String::new()),
        LinkState::Online { .. } => (pulse(app.frame + i as u64 * 5, th.info), " basic".to_string()),
        LinkState::Connecting => (th.warn, format!(" {}", spinner(app.frame))),
        LinkState::Lost(_) => (th.fail, " offline".to_string()),
    };
    let up = h.sys.as_ref().map(|s| format!("up {}", util::dur(s.uptime))).unwrap_or_default();
    let focused = app.focus == i;
    let mut block = panel_spans(vec![s(" ● ", dot_c), sb(h.dev.name.clone(), theme::host(i)), s(format!("{state_word} "), th.dim)], focused)
        .title(right_title(vec![dim(format!(" {} {} ", h.display_kind(), up))]));
    if focused {
        block = block.title_bottom(Line::from(muted(if app.zoom { " esc: back " } else { " enter: full screen " })).right_aligned());
    } else if selected {
        block = block.border_style(Style::new().fg(theme::mix(th.border, th.accent, 0.5)));
    }
    let inner = block.inner(area);
    f.render_widget(block, area);

    if !h.online() || h.sys.is_none() {
        let mut lines = vec![Line::from("")];
        match &h.link {
            LinkState::Lost(why) => {
                lines.push(Line::from(sb("cannot be reached", th.fail)).centered());
                lines.push(Line::from(dim(why.clone())).centered());
                lines.push(Line::from(muted(format!("since {}", util::when(h.link_since)))).centered());
                // What the other machines' tailscale says about it.
                for (j, other) in st.hosts.iter().enumerate() {
                    if j == i || !other.online() {
                        continue;
                    }
                    if let Some(on) = st.peer_online(j, i) {
                        lines.push(Line::from(vec![
                            dim(format!("{}'s tailscale: ", other.dev.name)),
                            if on { s("online", th.ok) } else { s("offline", th.fail) },
                        ]).centered());
                        break;
                    }
                }
            }
            _ => {
                lines.push(Line::from(s(format!("{} connecting…", spinner(app.frame)), th.warn)).centered());
                lines.push(Line::from(muted(format!("ssh {}@{} -p {}", h.dev.user, h.dev.ip, h.dev.port))).centered());
            }
        }
        f.render_widget(Paragraph::new(lines).wrap(Wrap { trim: true }), inner);
        return;
    }

    let s_ = h.sys.as_ref().unwrap();
    let w = inner.width as usize;
    let barw = (w * 2 / 5).clamp(6, 24);
    let rest = w.saturating_sub(5 + barw + 6);
    let mut lines: Vec<Line> = Vec::new();

    // CPU
    let cpu = s_.cpu.unwrap_or(0.0) as f64 / 100.0;
    let mut l = vec![dim("CPU  ")];
    l.extend(bar(cpu, barw, theme::heat(cpu)));
    l.push(sb(format!("{:>5} ", util::trunc(&pct(cpu), 5)), theme::heat(cpu)));
    l.extend(spark_heat(&h.cpu.tail(rest), rest, 100.0));
    lines.push(Line::from(l));

    // Memory
    let mem = s_.mem_used as f64 / s_.mem_total.max(1) as f64;
    let mut l = vec![dim("RAM  ")];
    l.extend(bar(mem, barw, theme::heat(mem)));
    l.push(sb(format!("{:>5} ", pct(mem)), theme::heat(mem)));
    l.push(dim(util::trunc(&format!("{} of {}", util::gib(s_.mem_used), util::gib(s_.mem_total)), rest)));
    lines.push(Line::from(l));

    // The fullest disk.
    if let Some(d) = h.worst_disk() {
        let fr = d.used as f64 / d.total.max(1) as f64;
        let c = if fr > 0.9 { th.fail } else if fr > 0.8 { th.warn } else { th.ok };
        let mut l = vec![dim("DISK ")];
        l.extend(bar(fr, barw, c));
        l.push(sb(format!("{:>5} ", pct(fr)), c));
        let more = s_.disks.len().saturating_sub(1);
        l.push(dim(util::trunc(&format!("{}{}", disk_label(&d.mount), if more > 0 { format!(" +{more}") } else { String::new() }), rest)));
        lines.push(Line::from(l));
    }

    // Network out of the machine.
    let (rx, tx) = h.wan();
    let net_max = h.rx.values().iter().cloned().fold(1.0, f64::max).max(50_000.0);
    let mut l = vec![dim("NET  "), s("↓", th.ok), sb(format!("{:>9}", util::rate(rx)), th.fg), s("  ↑", th.accent2), sb(format!("{:>9}  ", util::rate(tx)), th.fg)];
    let sw = w.saturating_sub(5 + 10 + 13);
    l.push(s(spark(&h.rx.tail(sw), sw, Some(net_max)), th.ok));
    lines.push(Line::from(l));

    // Temperature, battery, load.
    let mut l: Vec<Span> = Vec::new();
    if let Some(tc) = s_.temp {
        l.push(dim("TEMP "));
        l.push(sb(format!("{tc:.0}°C"), if tc >= 85.0 { th.fail } else if tc >= 70.0 { th.warn } else { th.ok }));
        l.push(dim("   "));
    }
    if let Some(bt) = &s_.battery {
        l.push(dim("BAT "));
        let c = if bt.pct < 15.0 && !bt.ac { th.fail } else if bt.pct < 30.0 { th.warn } else { th.ok };
        l.push(sb(format!("{:.0}%", bt.pct), c));
        l.push(s(if bt.ac { " ⚡" } else { "" }, th.warn));
        l.push(dim(format!(" {}   ", bt.status)));
    }
    if !s_.load.is_empty() {
        l.push(dim("LOAD "));
        let l1 = s_.load[0] as f64;
        let c = theme::heat(l1 / s_.ncpu.max(1) as f64);
        l.push(sb(format!("{:.1}", l1), c));
        l.push(dim(format!(" /{} cores", s_.ncpu)));
    }
    lines.push(Line::from(l));
    // The busiest programs right now.
    if !h.procs.top.is_empty() {
        // One entry per program: five terminal windows are one "ghostty".
        let mut by_name: Vec<(String, f32)> = Vec::new();
        for p in &h.procs.top {
            match by_name.iter_mut().find(|(n, _)| *n == p.name) {
                Some(e) => e.1 += p.cpu,
                None => by_name.push((p.name.clone(), p.cpu)),
            }
        }
        by_name.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));
        let mut l = vec![dim("TOP  ")];
        let mut used = 5;
        for (name, cpu) in by_name {
            let piece = format!("{} {:.0}%  ", util::trunc(&name, 12), cpu);
            if used + util::width(&piece) > w {
                break;
            }
            used += util::width(&piece);
            let c = theme::heat((cpu as f64 / 100.0).clamp(0.0, 1.0));
            l.push(s(util::trunc(&name, 12), th.fg));
            l.push(s(format!(" {:.0}%  ", cpu), c));
        }
        lines.push(Line::from(l));
    }
    lines.push(Line::from(s("─".repeat(w), th.surface2)));

    // What runs, what broke.
    let running = h.running_units().len() + h.ops.len();
    let jobs = h.procs.jobs.len();
    let failed = h.units.failed.len();
    let mut l: Vec<Span> = Vec::new();
    if h.full() {
        l.push(if running > 0 { s(format!("{} ", spinner(app.frame)), th.accent2) } else { s("▶ ", th.muted) });
        l.push(sb(format!("{running}"), if running > 0 { th.accent2 } else { th.dim }));
        l.push(dim(" running  "));
        l.push(s("◆ ", th.muted));
        l.push(sb(format!("{jobs}"), if jobs > 0 { th.fg } else { th.dim }));
        l.push(dim(" jobs  "));
        l.push(s("✗ ", if failed > 0 { th.fail } else { th.muted }));
        l.push(sb(format!("{failed}"), if failed > 0 { th.fail } else { th.dim }));
        l.push(dim(" failed  "));
        l.push(s("⇄ ", th.muted));
        l.push(sb(format!("{}", h.conns.len()), th.dim));
        l.push(dim(" conns"));
    } else {
        l.push(muted(util::trunc(&h.agent_note(), w)));
    }
    lines.push(Line::from(l));

    // Health and shield.
    let mut l: Vec<Span> = vec![dim("health ")];
    if h.health.pending() && h.health.data.is_none() {
        l.push(s(format!("{} checking", spinner(app.frame)), th.accent2));
    } else if let Some((p, wn, fl, _)) = h.health_counts() {
        l.push(s(format!("✓{p} "), th.ok));
        l.push(s(format!("!{wn} "), if wn > 0 { th.warn } else { th.muted }));
        l.push(s(format!("✗{fl}"), if fl > 0 { th.fail } else { th.muted }));
        l.push(muted(format!(" {}", util::ago(h.health.at))));
    } else if !h.health.err.is_empty() {
        l.push(s(util::trunc(&h.health.err, 30), th.warn));
    } else {
        l.push(muted(if h.full() { "waiting" } else { "—" }));
    }
    l.push(dim("   shield "));
    if let Some(g) = h.shield.data.as_ref().and_then(|d| d.get("general")) {
        // A phone has no firewall: its exposure is its open ports.
        let android = g.get("platform").and_then(|p| p.as_str()) == Some("android");
        let fw = android || g.get("firewall").and_then(|f| f.get("enabled")).and_then(|v| v.as_bool()).unwrap_or(false);
        let open = crate::state::open_ports(g).len();
        let bad = g.get("logins24h").and_then(|x| x.get("outsideFailed")).and_then(|v| v.as_u64()).unwrap_or(0);
        if fw && open == 0 && bad == 0 {
            l.push(s("✓ closed", th.ok));
        } else {
            let mut what = Vec::new();
            if !fw {
                what.push("firewall off".to_string());
            }
            if open > 0 {
                what.push(format!("{open} open"));
            }
            if bad > 0 {
                what.push(format!("{bad} bad logins"));
            }
            l.push(s(format!("! {}", what.join(", ")), th.warn));
        }
    } else if h.shield.pending() {
        l.push(s(spinner(app.frame), th.accent2));
    } else {
        l.push(muted("—"));
    }
    lines.push(Line::from(l));

    // The newest thing it recorded.
    if let Some(e) = st.events.iter().rev().find(|e| e.host == i && e.status != "started" && e.kind != "syncthing") {
        let r = e.role();
        lines.push(Line::from(vec![
            dim("last "),
            s(format!("{} ", glyph(r)), theme::role(r)),
            s(util::trunc(&format!("{} {}", e.what(), e.label()), w.saturating_sub(16)), th.fg),
            muted(format!(" {}", util::ago(e.epoch))),
        ]));
    }
    // Full screen: the rest of what is known about it.
    if app.zoom {
        more(&mut lines, app, st, i, w);
    }
    let off = if app.zoom { app.sel(i).min(lines.len().saturating_sub(inner.height as usize)) } else { 0 };
    f.render_widget(Paragraph::new(lines).scroll((off as u16, 0)), inner);
}

/// A card's full-screen part: every disk, every link out, the busiest
/// programs, what runs, its newest records.
fn more(lines: &mut Vec<Line<'static>>, app: &App, st: &State, i: usize, w: usize) {
    let th = t();
    let h = &st.hosts[i];
    let head = |text: &str| Line::from(sb(text.to_string(), th.accent2));
    let bw = (w / 4).clamp(8, 30);
    if let Some(s_) = &h.sys {
        lines.push(Line::from(""));
        lines.push(head("Disks"));
        for d in &s_.disks {
            let fr = d.used as f64 / d.total.max(1) as f64;
            let c = if fr > 0.9 { th.fail } else if fr > 0.8 { th.warn } else { th.ok };
            let mut l = vec![s(format!("  {:<24}", util::trunc(&disk_label(&d.mount), 24)), th.fg)];
            l.extend(bar(fr, bw, c));
            l.push(sb(format!(" {}", pct(fr)), c));
            l.push(dim(format!("  {} free of {}", util::bytes(d.total - d.used), util::bytes(d.total))));
            lines.push(Line::from(l));
        }
        lines.push(Line::from(""));
        lines.push(head("Network links"));
        for n in s_.nets.iter().filter(|n| n.kind != "virtual") {
            lines.push(Line::from(vec![
                s(format!("  {:<16}", util::trunc(&n.name, 16)), th.fg),
                dim(format!("{:<9}", n.kind)),
                s(format!("↓{:>10}", util::rate(n.rx_bps)), th.ok),
                s(format!("  ↑{:>10}", util::rate(n.tx_bps)), th.accent2),
                muted(format!("   {} down, {} up since start", util::bytes(n.rx), util::bytes(n.tx))),
            ]));
        }
    }
    let list = h.proc_list();
    if !list.is_empty() {
        lines.push(Line::from(""));
        lines.push(head("Busiest programs"));
        for p in list.iter().take(10) {
            let cpu = (p.cpu as f64 / 100.0).clamp(0.0, 1.0);
            lines.push(Line::from(vec![
                s(format!("  {:<18}", util::trunc(&p.name, 18)), th.fg),
                s(format!("{:>5.0}%", p.cpu), theme::heat(cpu)),
                dim(format!(" {:>7}", util::gib(p.rss))),
                muted(format!("  {}", util::trunc(&p.unit, 20))),
            ]));
        }
    }
    let acts = st.activities(Some(i));
    if !acts.is_empty() || !h.procs.jobs.is_empty() {
        lines.push(Line::from(""));
        lines.push(head("Running now"));
        for a in &acts {
            lines.push(Line::from(vec![s(format!("  {} ", spinner(app.frame)), th.accent2), s(a.title.clone(), th.fg), muted(format!("  {} → {}", a.from, a.to))]));
        }
        for j in &h.procs.jobs {
            lines.push(Line::from(vec![s("  ◆ ", th.muted), dim(format!("{:<9}", j.kind)), s(j.label.clone(), th.fg)]));
        }
    }
    let recent: Vec<&crate::state::Ev> = st.events.iter().rev().filter(|e| e.host == i && e.status != "started").take(12).collect();
    if !recent.is_empty() {
        lines.push(Line::from(""));
        lines.push(head("Newest records"));
        for e in recent {
            let r = e.role();
            lines.push(Line::from(vec![
                s(format!("  {} ", glyph(r)), theme::role(r)),
                muted(format!("{:<11}", util::when(e.epoch))),
                s(format!("{:<12} ", util::trunc(&e.what(), 12)), th.fg),
                dim(util::trunc(&e.label(), w.saturating_sub(30))),
            ]));
        }
    }
}

fn attention(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let k = st.hosts.len();
    let items = st.attention();
    let fails = items.iter().filter(|x| x.0 == Role::Fail).count();
    let warns = items.iter().filter(|x| x.0 == Role::Warn).count();
    let title = if items.is_empty() {
        vec![s("nothing ", th.ok)]
    } else {
        vec![s(format!("{fails} problems "), if fails > 0 { th.fail } else { th.muted }), s(format!("{warns} warnings "), if warns > 0 { th.warn } else { th.muted })]
    };
    let block = frame(app, k, "Needs attention", title);
    let inner = block.inner(area);
    f.render_widget(block, area);
    if items.is_empty() {
        let lines = vec![
            Line::from(""),
            Line::from(sb("✓  All good", th.ok)).centered(),
            Line::from(dim("Nothing needs you right now: every machine answers, nothing failed,")).centered(),
            Line::from(dim("no disk is nearly full and nobody is knocking from outside.")).centered(),
        ];
        f.render_widget(Paragraph::new(lines), inner);
        return;
    }
    let rows = inner.height as usize;
    let (sel, first) = window(app.sel(k), items.len(), rows);
    app.set_sel(k, sel);
    let w = inner.width as usize;
    let lines: Vec<Line> = items
        .iter()
        .skip(first)
        .take(rows)
        .map(|(r, i, text)| {
            Line::from(vec![
                s(format!("{} ", glyph(*r)), theme::role(*r)),
                s("▌", theme::host(*i)),
                s(util::trunc(text, w.saturating_sub(4)), if *r == Role::Fail { th.fg } else { th.dim }),
            ])
        })
        .collect();
    f.render_widget(Paragraph::new(lines), inner);
}

/// The last hour, one lane per machine: a mark for every few minutes
/// that had events, colored by the worst of them.
fn pulse_lanes(f: &mut Frame, area: Rect, app: &App, st: &State) {
    let th = t();
    let block = frame(app, st.hosts.len() + 1, "Last hour", vec![muted("events per machine ")]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    let name_w = 10usize;
    let cols = (inner.width as usize).saturating_sub(name_w + 1).max(10);
    let span = 3600.0;
    let now = util::now();
    let bucket = span / cols as f64;
    let mut lines: Vec<Line> = Vec::new();
    for (i, h) in st.hosts.iter().enumerate() {
        let mut counts = vec![(0u32, Role::Muted); cols];
        for e in st.events.iter().rev() {
            if e.epoch < now - span {
                break;
            }
            if e.host != i || e.kind == "syncthing" {
                continue;
            }
            let k = (((e.epoch - (now - span)) / bucket) as usize).min(cols - 1);
            let r = e.role();
            let c = &mut counts[k];
            c.0 += 1;
            let rank = |r: Role| match r {
                Role::Fail => 3,
                Role::Warn => 2,
                Role::Ok | Role::Run | Role::Info => 1,
                Role::Muted => 0,
            };
            if rank(r) > rank(c.1) {
                c.1 = r;
            }
        }
        let peak = counts.iter().map(|c| c.0).max().unwrap_or(0).max(1) as f64;
        let mut l = vec![host_tag(i, &h.dev.name, name_w), s(" ", th.fg)];
        for (k, (n, r)) in counts.iter().enumerate() {
            if *n == 0 {
                l.push(s(if k == cols - 1 && app.frame % 10 < 5 { "▏" } else { "·" }, th.surface2));
            } else {
                let lvl = ((*n as f64 / peak) * 3.0).ceil() as usize;
                let ch = ["▂", "▄", "▆", "█"][lvl.min(3)];
                let c = match r {
                    Role::Fail => th.fail,
                    Role::Warn => th.warn,
                    _ => theme::mix(th.surface2, theme::host(i), 0.5 + 0.5 * (*n as f64 / peak)),
                };
                l.push(s(ch, c));
            }
        }
        lines.push(Line::from(l));
        lines.push(Line::from(""));
    }
    let axis_pad = " ".repeat(name_w + 1);
    let mid = cols / 2;
    let mut axis = format!("{axis_pad}60m ago");
    let target = name_w + 1 + mid - 3;
    while util::width(&axis) < target {
        axis.push(' ');
    }
    axis.push_str("30m");
    while util::width(&axis) < name_w + 1 + cols - 3 {
        axis.push(' ');
    }
    axis.push_str("now");
    lines.push(Line::from(muted(axis)));
    f.render_widget(Paragraph::new(lines), inner);
}

fn now_panel(f: &mut Frame, area: Rect, app: &App, st: &State) {
    let th = t();
    let acts = st.activities(None);
    let block = frame(app, st.hosts.len() + 2, "Moving now", vec![if acts.is_empty() { muted("quiet ") } else { s(format!("{} ", acts.len()), th.accent2) }]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    let w = inner.width as usize;
    let mut lines: Vec<Line> = Vec::new();
    for a in acts.iter().take(inner.height as usize) {
        let tw = (w / 3).clamp(16, 40);
        let mut l = vec![
            s(format!("{} ", spinner(app.frame + a.host as u64)), theme::host(a.host)),
            sb(util::pad(&a.title, tw), th.fg),
            s(util::pad(&format!(" {}", st.name(a.host)), 16), theme::host(a.host)),
        ];
        let bw = w.saturating_sub(tw + 16 + 16).clamp(6, 30);
        match a.progress {
            Some(p) => {
                l.extend(bar(p, bw, th.accent2));
                l.push(sb(format!(" {}", pct(p)), th.accent2));
            }
            None => l.extend(sweep(bw, app.frame, th.accent2)),
        }
        if let Some(t0) = a.since {
            l.push(muted(format!("  {}", util::dur(util::now() - t0))));
        }
        lines.push(Line::from(l));
    }
    // Then the busiest connections, when nothing is being copied.
    if lines.is_empty() {
        let mut conns: Vec<(usize, &crate::state::ConnView)> =
            st.hosts.iter().enumerate().flat_map(|(i, h)| h.conns.iter().map(move |c| (i, c))).filter(|(_, c)| c.rx_bps + c.tx_bps > 2000.0).collect();
        conns.sort_by(|a, b| (b.1.rx_bps + b.1.tx_bps).partial_cmp(&(a.1.rx_bps + a.1.tx_bps)).unwrap_or(std::cmp::Ordering::Equal));
        if conns.is_empty() {
            empty(f, inner, "nothing is being copied, synced or downloaded on any machine");
            return;
        }
        lines.push(Line::from(muted("nothing is being copied — busiest connections:")));
        for (i, c) in conns.iter().take(inner.height as usize - 1) {
            let who = if c.c.process.is_empty() { "?".to_string() } else { c.c.process.clone() };
            let to = if c.c.rname.is_empty() { c.c.rip.clone() } else { c.c.rname.clone() };
            lines.push(Line::from(vec![
                s("▌", theme::host(*i)),
                sb(util::pad(&who, 12), th.fg),
                dim(format!(" {} ", util::trunc(&to, w.saturating_sub(40)))),
                s(format!("↓{} ", util::rate_short(c.rx_bps)), th.ok),
                s(format!("↑{}", util::rate_short(c.tx_bps)), th.accent2),
            ]));
        }
    }
    f.render_widget(Paragraph::new(lines).style(Style::new()), inner);
}
