// machines — one machine in depth (←/→ picks it): five minutes of CPU,
// memory and network as graphs, each core, every disk, every process,
// this repo's services and timers, and Docker's containers. The services go
// by area and job (services.rs); full screen says what each one does.
//
// The processes are every process of the machine while it is on screen
// (the agent sends them all when asked; a phone's always come whole):
// c and m sort them by CPU or by memory, / searches their names, command
// lines, users and services, i (or Enter, full screen) tells everything
// about the selected one, and x stops it (after a yes).

use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::Style;
use ratatui::symbols::Marker;
use ratatui::text::{Line, Span};
use ratatui::widgets::{Axis, Chart, Dataset, GraphType, Paragraph};

use crate::app::{App, Detail, ProcSort};
use crate::hub::LinkState;
use crate::proto::{Proc, Unit};
use crate::services;
use crate::state::{HostState, State, disk_label};
use crate::ui::theme::{self, t};
use crate::ui::widgets::*;
use crate::ui::{empty, frame, place, window};
use crate::util;

pub const NAMES: [&str; 7] = ["Machines", "CPU", "Memory", "Network", "Cores and disks", "Processes", "Services"];
pub const LIST: usize = 0;
const CPU: usize = 1;
const MEM: usize = 2;
const NET: usize = 3;
const STRIP: usize = 4;
pub const PROCS: usize = 5;
const SERVICES: usize = 6;

pub fn draw(f: &mut Frame, area: Rect, app: &mut App, st: &mut State) {
    let n = st.hosts.len();
    if n == 0 {
        return;
    }
    app.host = app.host.min(n - 1);
    let i = app.host;
    if app.zoom {
        panel(f, area, app, st, app.focus);
        return;
    }
    let [list, main] = Layout::horizontal([Constraint::Length(24), Constraint::Min(0)]).areas(area);
    panel(f, place(app, LIST, list), app, st, LIST);

    let [info, rest] = Layout::vertical([Constraint::Length(1), Constraint::Min(0)]).areas(main);
    info_line(f, info, st, i);
    let h = &st.hosts[i];
    if h.sys.is_none() {
        let why = match &h.link {
            LinkState::Lost(w) => format!("{} cannot be reached: {w}", h.dev.name),
            _ => format!("{} waiting for {}…", spinner(app.frame), h.dev.name),
        };
        empty(f, rest, &why);
        return;
    }
    let disks = h.sys.as_ref().map(|s| s.disks.len() as u16).unwrap_or(0).min(4);
    let [charts, strip, lower] = Layout::vertical([Constraint::Percentage(36), Constraint::Length(4 + disks), Constraint::Min(0)]).areas(rest);
    let [c1, c2, c3] = Layout::horizontal([Constraint::Ratio(1, 3), Constraint::Ratio(1, 3), Constraint::Ratio(1, 3)]).areas(charts);
    let [procs, side] = Layout::horizontal([Constraint::Percentage(65), Constraint::Percentage(35)]).areas(lower);
    for (k, r) in [(CPU, c1), (MEM, c2), (NET, c3), (STRIP, strip), (PROCS, procs), (SERVICES, side)] {
        panel(f, place(app, k, r), app, st, k);
    }
}

fn panel(f: &mut Frame, area: Rect, app: &mut App, st: &State, k: usize) {
    let i = app.host;
    let th = t();
    match k {
        LIST => host_list(f, area, app, st),
        CPU | MEM | NET | STRIP if st.hosts[i].sys.is_none() => {
            let block = frame(app, k, NAMES[k], vec![]);
            let inner = block.inner(area);
            f.render_widget(block, area);
            empty(f, inner, &format!("{}: nothing measured yet", st.name(i)));
        }
        CPU => chart_pct(f, area, app, k, &st.hosts[i].cpu.values(), th.accent2),
        MEM => chart_pct(f, area, app, k, &st.hosts[i].mem.values(), th.magenta),
        NET => chart_net(f, area, app, &st.hosts[i]),
        STRIP => middle(f, area, app, &st.hosts[i]),
        PROCS => processes(f, area, app, &st.hosts[i]),
        _ => services(f, area, app, &st.hosts[i]),
    }
}

fn info_line(f: &mut Frame, area: Rect, st: &State, i: usize) {
    let th = t();
    let h = &st.hosts[i];
    let mut info: Vec<Span> = vec![sb(format!(" {} ", h.dev.name), theme::host(i)), dim(format!("{} ", h.display_kind()))];
    if let Some(sys) = h.sys.as_ref().filter(|_| h.online()) {
        for (label, value, warn, hot) in [
            ("CPU", sys.temp, 70.0, 85.0),
            ("GPU", sys.gpu_temp, 75.0, 90.0),
            ("Battery", sys.battery_temp, 45.0, 50.0),
        ] {
            if let Some(c) = value {
                info.push(dim(format!("· {label} ")));
                info.push(sb(format!("{c:.0}°C "), if c >= hot { th.fail } else if c >= warn { th.warn } else { th.ok }));
            }
        }
    }
    if let Some(he) = h.hello.as_ref() {
        info.push(muted(format!("· {} · kernel {} ", he.os, he.kernel)));
        if !he.generation.is_empty() {
            info.push(muted(format!("· generation {} ", he.generation)));
        }
        info.push(muted(format!("· {}@{} ", he.user, h.dev.ip)));
    }
    let agent = if h.android() && h.online() { "android" } else if h.full() { "full" } else if h.online() { "basic" } else { "no" };
    info.push(s(format!("· {agent} agent"), if h.full() { th.ok } else { th.warn }));
    f.render_widget(Paragraph::new(Line::from(info)), area);
}

fn host_list(f: &mut Frame, area: Rect, app: &App, st: &State) {
    let th = t();
    let n = st.hosts.len();
    // Each machine with its graph while they all fit, else a line each, and
    // when even those are too many, the ones around the picked one.
    let height = area.height.saturating_sub(2) as usize;
    let graphs = n * 4 < height;
    let rows = (height.saturating_sub(1) / if graphs { 4 } else { 1 }).max(1);
    let (_, first) = window(app.host, n, rows);
    let last = (first + rows).min(n);
    let extra = if last - first < n { vec![muted(format!("{}–{last} of {n} ", first + 1))] } else { vec![] };
    let block = frame(app, LIST, "Machines", extra);
    let inner = block.inner(area);
    f.render_widget(block, area);
    let mut lines: Vec<Line> = Vec::new();
    let w = inner.width.saturating_sub(2) as usize;
    for (i, h) in st.hosts.iter().enumerate().take(last).skip(first) {
        let on = i == app.host;
        let dot = if h.online() { s("● ", pulse(app.frame + i as u64 * 4, if h.full() { th.ok } else { th.info })) } else { s("○ ", th.fail) };
        let load = h.sys.as_ref().map(|x| (x.cpu.unwrap_or(0.0) as f64, x.mem_used as f64 / x.mem_total.max(1) as f64 * 100.0));
        if !graphs {
            let mut l = vec![dot, sb(util::pad(&h.dev.name, w.saturating_sub(8)), theme::host(i))];
            match load.filter(|_| h.online()) {
                Some((cpu, mem)) => l.extend([s(format!("{cpu:>3.0}%"), theme::heat(cpu / 100.0)), s(format!("{mem:>3.0}%"), theme::heat(mem / 100.0))]),
                None => l.push(muted(format!("{:>8}", "away"))),
            }
            lines.push(selected(Line::from(l), on));
            continue;
        }
        lines.push(selected(Line::from(vec![dot, sb(util::trunc(&h.dev.name, w), theme::host(i))]), on));
        if let Some((cpu, mem)) = load {
            lines.push(selected(Line::from(vec![muted("  cpu "), s(format!("{cpu:>3.0}%"), theme::heat(cpu / 100.0)), muted(" mem "), s(format!("{mem:>3.0}%"), theme::heat(mem / 100.0))]), on));
            let mut l = vec![s("  ", th.fg)];
            l.extend(spark_heat(&h.cpu.tail(w), w, 100.0));
            lines.push(selected(Line::from(l), on));
        } else {
            lines.push(selected(Line::from(muted(format!("  {}", util::trunc(&h.agent_note(), w)))), on));
            lines.push(selected(Line::from(""), on));
        }
        lines.push(Line::from(""));
    }
    lines.push(Line::from(muted(if !graphs {
        "cpu % · memory %"
    } else if app.focus == LIST {
        "↑↓ or ←→ pick a machine"
    } else {
        "←/→ pick a machine"
    })));
    f.render_widget(Paragraph::new(lines), inner);
}

fn series(values: &[f64]) -> Vec<(f64, f64)> {
    let n = values.len();
    values.iter().enumerate().map(|(k, v)| ((crate::state::HIST - n + k) as f64, *v)).collect()
}

fn chart_pct(f: &mut Frame, area: Rect, app: &App, k: usize, values: &[f64], color: ratatui::style::Color) {
    let th = t();
    let data = series(values);
    let last = values.last().copied().unwrap_or(0.0);
    let avg = if values.is_empty() { 0.0 } else { values.iter().sum::<f64>() / values.len() as f64 };
    let peak = values.iter().cloned().fold(0.0, f64::max);
    let ds = vec![Dataset::default().marker(Marker::Braille).graph_type(GraphType::Line).style(Style::new().fg(color)).data(&data)];
    let block = frame(app, k, NAMES[k], vec![sb(format!("{last:.0}% "), theme::heat(last / 100.0)), muted(format!("avg {avg:.0}% · peak {peak:.0}% "))]);
    let chart = Chart::new(ds)
        .block(block)
        .x_axis(Axis::default().bounds([0.0, crate::state::HIST as f64]).style(Style::new().fg(th.surface2)).labels(vec![muted("5m ago"), muted("now")]))
        .y_axis(Axis::default().bounds([0.0, 100.0]).style(Style::new().fg(th.surface2)).labels(vec![muted("0"), muted("50"), muted("100")]));
    f.render_widget(chart, area);
}

fn chart_net(f: &mut Frame, area: Rect, app: &App, h: &HostState) {
    let th = t();
    let rx = h.rx.values();
    let tx = h.tx.values();
    let peak = rx.iter().chain(tx.iter()).cloned().fold(10_000.0, f64::max) * 1.1;
    let drx = series(&rx);
    let dtx = series(&tx);
    let ds = vec![
        Dataset::default().name("down").marker(Marker::Braille).graph_type(GraphType::Line).style(Style::new().fg(th.ok)).data(&drx),
        Dataset::default().name("up").marker(Marker::Braille).graph_type(GraphType::Line).style(Style::new().fg(th.accent2)).data(&dtx),
    ];
    let block = frame(app, NET, NAMES[NET], vec![s(format!("↓{} ", util::rate(h.rx.last())), th.ok), s(format!("↑{} ", util::rate(h.tx.last())), th.accent2)]);
    let chart = Chart::new(ds)
        .block(block)
        .x_axis(Axis::default().bounds([0.0, crate::state::HIST as f64]).style(Style::new().fg(th.surface2)).labels(vec![muted("5m ago"), muted("now")]))
        .y_axis(Axis::default().bounds([0.0, peak]).style(Style::new().fg(th.surface2)).labels(vec![muted("0"), muted(util::rate_short(peak / 2.0)), muted(util::rate_short(peak))]));
    f.render_widget(chart, area);
}

/// Each core as a block colored by how busy it is, every disk, and disk
/// traffic.
fn middle(f: &mut Frame, area: Rect, app: &App, h: &HostState) {
    let th = t();
    let block = frame(app, STRIP, NAMES[STRIP], vec![]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    let Some(s_) = h.sys.as_ref() else { return };
    let w = inner.width as usize;
    let mut lines: Vec<Line> = Vec::new();
    let mut l = vec![dim("cores ")];
    for c in &s_.cores {
        let v = *c as f64 / 100.0;
        let ch = ["▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"][((v * 7.0).round() as usize).min(7)];
        l.push(s(ch, theme::heat(v)));
    }
    if s_.cores.is_empty() {
        l.push(muted("measuring…"));
    }
    l.push(dim(format!("   load {} ", s_.load.iter().map(|x| format!("{x:.2}")).collect::<Vec<_>>().join(" "))));
    l.push(muted(format!(" · {} processes", s_.procs)));
    if s_.swap_total > 0 {
        l.push(muted(format!(" · swap {} of {}", util::gib(s_.swap_used), util::gib(s_.swap_total))));
    }
    lines.push(Line::from(l));
    // Full screen: each core with its number.
    if app.zoom && !s_.cores.is_empty() {
        let per = (w / 12).max(1);
        for chunk in s_.cores.chunks(per).enumerate() {
            let mut l: Vec<Span> = Vec::new();
            for (k, c) in chunk.1.iter().enumerate() {
                let v = *c as f64 / 100.0;
                l.push(muted(format!("{:>3} ", chunk.0 * per + k)));
                l.extend(line_bar(v, 4, theme::heat(v)));
                l.push(s(format!("{:>3.0}% ", c), theme::heat(v)));
            }
            lines.push(Line::from(l));
        }
    }

    let io_r = h.disk_r.last();
    let io_w = h.disk_w.last();
    let busy = s_.io.iter().map(|d| d.busy).fold(0.0f32, f32::max);
    lines.push(Line::from(vec![
        dim("disk  "),
        s(format!("read {:>10}", util::rate(io_r)), th.ok),
        s(format!("   write {:>10}", util::rate(io_w)), th.accent2),
        dim(format!("   busiest disk {:.0}% busy", busy)),
    ]));
    let bw = (w / 3).clamp(10, 40);
    let room = (inner.height as usize).saturating_sub(lines.len());
    for d in s_.disks.iter().take(room.max(1)) {
        let fr = d.used as f64 / d.total.max(1) as f64;
        let c = if fr > 0.9 { th.fail } else if fr > 0.8 { th.warn } else { th.ok };
        let mut l = vec![s(format!("{:<22}", util::trunc(&disk_label(&d.mount), 22)), th.fg)];
        l.extend(bar(fr, bw, c));
        l.push(sb(format!(" {}", pct(fr)), c));
        l.push(dim(format!("  {} free of {}  {}", util::bytes(d.total - d.used), util::bytes(d.total), d.fs)));
        lines.push(Line::from(l));
    }
    f.render_widget(Paragraph::new(lines), inner);
}

/// Does a process match the search: its name, command line, user,
/// service or pid.
fn matches(p: &Proc, q: &str) -> bool {
    q.is_empty()
        || p.name.to_lowercase().contains(q)
        || p.cmd.to_lowercase().contains(q)
        || p.user.to_lowercase().contains(q)
        || p.unit.to_lowercase().contains(q)
        || services::name(&p.unit).contains(q)
        || p.pid.to_string() == q
}

/// The processes the panel lists: searched, then sorted.
pub fn shown_procs<'a>(app: &App, h: &'a HostState) -> Vec<&'a Proc> {
    let q = app.procs.search.to_lowercase();
    let mut v: Vec<&Proc> = h.proc_list().iter().filter(|p| matches(p, &q)).collect();
    match app.procs.sort {
        ProcSort::Cpu => v.sort_by(|a, b| b.cpu.partial_cmp(&a.cpu).unwrap_or(std::cmp::Ordering::Equal).then(b.rss.cmp(&a.rss))),
        ProcSort::Memory => v.sort_by(|a, b| b.rss.cmp(&a.rss).then(b.cpu.partial_cmp(&a.cpu).unwrap_or(std::cmp::Ordering::Equal))),
    }
    v
}

fn processes(f: &mut Frame, area: Rect, app: &mut App, h: &HostState) {
    let th = t();
    let all = h.proc_list().len();
    let list = shown_procs(app, h);
    let by = match app.procs.sort {
        ProcSort::Cpu => "by CPU",
        ProcSort::Memory => "by memory",
    };
    let mut extra = vec![s(format!("{all} "), th.fg), muted(format!("· {by} "))];
    if h.procs.all.is_empty() && !h.procs.top.is_empty() {
        extra.push(muted("· the busiest only "));
    }
    if app.procs.typing || !app.procs.search.is_empty() {
        extra.push(s(format!("· /{}", app.procs.search), th.accent2));
        if app.procs.typing && app.frame % 10 < 5 {
            extra.push(s("▌", th.accent2));
        }
        extra.push(s(format!(" {} match ", list.len()), if list.is_empty() { th.warn } else { th.fg }));
    }
    let block = frame(app, PROCS, NAMES[PROCS], extra).title(right_title(vec![muted(" c/m: sort · /: search · i: details · x: kill ")]));
    let inner = block.inner(area);
    f.render_widget(block, area);
    if all == 0 {
        empty(f, inner, if h.full() { "measuring…" } else { "the basic agent does not list processes" });
        return;
    }
    if list.is_empty() {
        empty(f, inner, &format!("No process matches \"{}\" (Esc clears the search).", app.procs.search));
        return;
    }
    let w = inner.width as usize;
    let unit_w = if w >= 150 { 26 } else if w >= 80 { 14 } else { 0 };
    let name_w = if w >= 120 { 22 } else { 16 };
    let mark = |s: ProcSort| if app.procs.sort == s { "▼" } else { " " };
    let head = format!(
        "{:>7}  {:<10}{:>5}{} {:>7}{} {:>6}  {:<nw$}{}",
        "pid",
        "user",
        "cpu",
        mark(ProcSort::Cpu),
        "memory",
        mark(ProcSort::Memory),
        "age",
        "name",
        if unit_w > 0 { format!("{:<uw$}", "service", uw = unit_w) } else { String::new() },
        nw = name_w + 1,
    );
    let mut lines: Vec<Line> = vec![Line::from(muted(format!("{head}command")))];
    let rows = (inner.height as usize).saturating_sub(1);
    let (sel, first) = window(app.sel(PROCS), list.len(), rows);
    app.set_sel(PROCS, sel);
    let used = 7 + 2 + 10 + 6 + 8 + 7 + 2 + name_w + 1 + unit_w;
    for (k, p) in list.iter().enumerate().skip(first).take(rows) {
        let cpu = (p.cpu as f64 / 100.0).clamp(0.0, 1.0);
        let mut l = vec![
            muted(format!("{:>7}  ", p.pid)),
            dim(format!("{:<10}", util::trunc(&p.user, 9))),
            sb(format!("{:>5.0}%", p.cpu), theme::heat(cpu)),
            s(format!(" {:>7}", util::gib(p.rss)), if app.procs.sort == ProcSort::Memory { th.fg } else { th.dim }),
            muted(format!(" {:>6}  ", util::dur_short(p.age))),
            sb(util::pad(&p.name, name_w), th.fg),
            s(" ", th.fg),
        ];
        if unit_w > 0 {
            l.push(s(format!("{} ", util::pad(&if unit_w > 20 { services::name(&p.unit) } else { p.unit.clone() }, unit_w - 1)), th.info));
        }
        let cmd = p.cmd.strip_prefix(&p.name).unwrap_or(&p.cmd).trim().to_string();
        l.push(dim(util::trunc(&cmd, w.saturating_sub(used))));
        lines.push(selected(Line::from(l), app.focus == PROCS && k == sel));
    }
    f.render_widget(Paragraph::new(lines), inner);
}

/// i on a process: everything known about it.
pub fn proc_detail(app: &App, st: &State) -> Option<Detail> {
    let h = st.hosts.get(app.host)?;
    let p = shown_procs(app, h).get(app.sel(PROCS)).copied()?.clone();
    let th = t();
    let row = |k: &str, v: String| Line::from(vec![dim(format!("{k:<11}")), s(v, th.fg)]);
    let mut lines = vec![
        row("machine", h.dev.name.clone()),
        row("pid", p.pid.to_string()),
        row("user", p.user.clone()),
        row("service", match services::name(&p.unit) {
            n if n.is_empty() => "—".into(),
            n if n == p.unit => n,
            n => format!("{n} ({})", p.unit),
        }),
        row("CPU", format!("{:.1}%", p.cpu)),
        row("memory", util::gib(p.rss)),
        row("running", format!("{} (since {})", util::dur(p.age), util::when(util::now() - p.age))),
        Line::from(""),
        Line::from(dim("command line")),
    ];
    lines.push(Line::from(s(p.cmd.clone(), th.fg)));
    lines.push(Line::from(""));
    lines.push(Line::from(muted("x on it in the list stops it (it asks first)")));
    if let Some(j) = h.procs.jobs.iter().find(|j| j.pid == p.pid) {
        lines.push(Line::from(""));
        lines.push(Line::from(vec![dim("doing      "), s(format!("{} — {}", j.kind, j.label), th.accent2)]));
    }
    Some(Detail { title: format!("{} on {}", p.name, h.dev.name), lines, scroll: 0 })
}

/// What a service is doing: its place in the list, how it is drawn, and the
/// word for it. One that waits for its timer is idle, which is no fault.
fn doing(u: &Unit) -> (u8, &'static str, ratatui::style::Color, &'static str) {
    let th = t();
    match (u.active.as_str(), u.sub.as_str()) {
        ("failed", _) => (0, "✗", th.fail, "failed"),
        ("activating", "auto-restart") => (1, "↻", th.warn, "retrying"),
        ("activating", _) => (1, "◐", th.accent2, "working"),
        ("active", "running") => (2, "●", th.ok, "running"),
        ("active", _) => (3, "●", th.info, "done"),
        _ => (4, "○", th.muted, "idle"),
    }
}

fn services(f: &mut Frame, area: Rect, app: &mut App, h: &HostState) {
    let th = t();
    let failed = h.units.failed.len();
    let what = if h.android() { "Nixup services" } else { "matrix units" };
    let block = frame(app, SERVICES, NAMES[SERVICES], vec![muted(format!("{} {what} ", h.units.units.len())), if failed > 0 { s(format!("{failed} failed "), th.fail) } else { muted("") }]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    if !h.full() {
        empty(f, inner, "the basic agent does not read systemd");
        return;
    }
    let w = inner.width as usize;
    let mut lines: Vec<Line> = Vec::new();
    // Every failed unit of the machine, then this repo's own, by area.
    let listed = |u: &&Unit| !h.units.failed.iter().any(|x| x.unit == u.unit && x.scope == u.scope);
    let mut units: Vec<(String, &Unit)> = h.units.failed.iter().chain(h.units.units.iter().filter(listed)).map(|u| (services::name(&u.unit), u)).collect();
    units.sort_by(|a, b| (doing(a.1).0, &a.0).cmp(&(doing(b.1).0, &b.0)));
    // Full screen: the names take what the longest one needs, and what each
    // service does has the rest, with its unit's name when there is room.
    let longest = units.iter().map(|(n, _)| util::width(n)).max().unwrap_or(0);
    let name_w = if app.zoom { longest.min(w / 2) } else { w.saturating_sub(18) };
    let rest = w.saturating_sub(name_w + 22);
    let unit_w = if rest > 110 { 54 } else { 0 };
    for (name, u) in &units {
        let (_, g, c, word) = doing(u);
        let since = u.since.map(|t| util::dur(util::now() - t)).unwrap_or_default();
        let mut l = vec![
            s(format!("{g} "), c),
            s(util::pad(name, name_w), match word {
                "failed" => th.fail,
                "idle" => th.dim,
                _ => th.fg,
            }),
            muted(format!(" {word:<8} ")),
            s(format!("{since:<8}"), th.accent2),
        ];
        if app.zoom {
            l.push(dim(format!("  {}", util::pad(&services::about(&u.unit, &u.desc), rest - unit_w))));
            l.push(muted(util::trunc(&u.unit, unit_w)));
        }
        lines.push(Line::from(l));
    }
    // What runs next.
    let mut timers: Vec<&crate::proto::Timer> = h.units.timers.iter().filter(|t| t.next.is_some()).collect();
    timers.sort_by(|a, b| a.next.partial_cmp(&b.next).unwrap_or(std::cmp::Ordering::Equal));
    if !timers.is_empty() {
        lines.push(Line::from(""));
        lines.push(Line::from(muted("next runs")));
        for tm in timers.iter().take(if app.zoom { 40 } else { 6 }) {
            lines.push(Line::from(vec![
                s("◷ ", th.info),
                s(util::pad(&services::name(&tm.activates), w.saturating_sub(12)), th.fg),
                s(format!(" {:>8}", util::until(tm.next.unwrap_or(0.0))), th.info),
            ]));
        }
    }
    if let Some(d) = &h.docker {
        if d.ok && !d.containers.is_empty() {
            lines.push(Line::from(""));
            lines.push(Line::from(muted(format!("containers ({})", d.containers.len()))));
            for c in &d.containers {
                let up = c.state == "running";
                lines.push(Line::from(vec![
                    s(if up { "▣ " } else { "□ " }, if up { th.ok } else { th.fail }),
                    s(util::pad(&c.name, w.saturating_sub(16)), th.fg),
                    muted(format!(" {}", util::trunc(&c.status, 14))),
                ]));
            }
        }
    }
    let off = app.sel(SERVICES).min(lines.len().saturating_sub(inner.height as usize));
    app.set_sel(SERVICES, off);
    f.render_widget(Paragraph::new(lines).scroll((off as u16, 0)), inner);
}
