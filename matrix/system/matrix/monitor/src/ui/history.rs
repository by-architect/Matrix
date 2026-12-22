// history — every record from every machine, newest first: the same
// records `matrix log <kind>` and `matrix status history` read, merged
// into one timeline. The day above it shows how many things happened each
// half hour and how they went; it follows the filters below it.
//
//   f / F   the kind: every kind, or one (sync-backup, file-changes, …)
//   e       only what failed or warned
//   H       one machine, or all of them
//   /       search in every field
//   i       everything the record says (Enter too, full screen)

use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::Paragraph;

use crate::app::{App, Detail};
use crate::state::{Ev, Role, State, kind_icon};
use crate::ui::theme::{self, t};
use crate::ui::widgets::*;
use crate::ui::{empty, frame, place, window};
use crate::util;

const ORDER: [&str; 12] = ["sync-backup", "file-changes", "file-watch", "git-sync", "syncthing", "login", "system", "build", "boot", "vpn", "tor", "music"];

/// Every kind there are records of, in a fixed order, with how many.
pub fn kinds(st: &State) -> Vec<(String, usize)> {
    let mut counts: std::collections::HashMap<&str, usize> = std::collections::HashMap::new();
    for e in &st.events {
        *counts.entry(e.kind.as_str()).or_default() += 1;
    }
    let mut out: Vec<(String, usize)> = ORDER.iter().filter_map(|k| counts.get(k).map(|n| (k.to_string(), *n))).collect();
    let mut rest: Vec<(String, usize)> = counts.iter().filter(|(k, _)| !ORDER.contains(k)).map(|(k, n)| (k.to_string(), *n)).collect();
    rest.sort();
    out.extend(rest);
    out
}

fn matches(app: &App, kind: &Option<String>, e: &Ev) -> bool {
    if let Some(k) = kind {
        if &e.kind != k {
            return false;
        }
    }
    if app.only.is_some_and(|o| o != e.host) {
        return false;
    }
    if app.hist.errors && !matches!(e.role(), Role::Fail | Role::Warn) {
        return false;
    }
    if !app.hist.search.is_empty() {
        let q = app.hist.search.to_lowercase();
        let hay = format!("{} {} {} {} {} {} {} {} {}", e.kind, e.service, e.command, e.status, e.name, e.source, e.target, e.log, e.data).to_lowercase();
        if !hay.contains(&q) {
            return false;
        }
    }
    true
}

fn selected_kind(app: &App, st: &State) -> Option<String> {
    if app.hist.kind == 0 {
        return None;
    }
    kinds(st).get(app.hist.kind - 1).map(|k| k.0.clone())
}

pub fn draw(f: &mut Frame, area: Rect, app: &mut App, st: &mut State) {
    st.events();
    let st: &State = st;
    let kind = selected_kind(app, st);
    let list: Vec<&Ev> = st.events.iter().rev().filter(|e| matches(app, &kind, e)).collect();

    if app.zoom && app.focus == 0 {
        histogram(f, area, app, st, &list);
        return;
    }
    if app.zoom {
        let [chips, rest] = Layout::vertical([Constraint::Length(1), Constraint::Min(0)]).areas(area);
        chip_line(f, chips, app, st, &kind, list.len());
        table(f, rest, app, st, &list);
        return;
    }
    let [chart, chips, rest] = Layout::vertical([Constraint::Length(9), Constraint::Length(1), Constraint::Min(0)]).areas(area);
    let chart = place(app, 0, chart);
    histogram(f, chart, app, st, &list);
    chip_line(f, chips, app, st, &kind, list.len());
    let rest = place(app, 1, rest);
    table(f, rest, app, st, &list);
}

fn histogram(f: &mut Frame, area: Rect, app: &App, st: &State, list: &[&Ev]) {
    let th = t();
    let block = frame(app, 0, "The last 24 hours", vec![s("■ worked ", th.ok), s("■ warned ", th.warn), s("■ failed ", th.fail)]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    let cols = (inner.width as usize).saturating_sub(6).max(10);
    let rows = inner.height.saturating_sub(1) as usize;
    let now = util::now();
    let span = 86400.0;
    let mut b = vec![(0u32, 0u32, 0u32); cols];
    for e in list {
        if now - e.epoch > span {
            break;
        }
        if e.status == "started" {
            continue;
        }
        let k = (((e.epoch - (now - span)) / span * cols as f64) as usize).min(cols - 1);
        match e.role() {
            Role::Fail => b[k].2 += 1,
            Role::Warn => b[k].1 += 1,
            _ => b[k].0 += 1,
        }
    }
    let peak = b.iter().map(|x| x.0 + x.1 + x.2).max().unwrap_or(0);
    let _ = st;
    let mut lines: Vec<Line> = Vec::new();
    for r in 0..rows {
        let level = rows - r; // 1 at the bottom row
        let mut l: Vec<Span> = vec![muted(if r == 0 { format!("{:>5} ", peak) } else { "      ".into() })];
        for (ok, warn, fail) in &b {
            let total = ok + warn + fail;
            if total == 0 || peak == 0 {
                l.push(s(if level == 1 { "▁" } else { " " }, th.surface2));
                continue;
            }
            let h = ((total as f64 / peak as f64) * rows as f64).ceil() as usize;
            let fh = if *fail > 0 { (((*fail as f64) / peak as f64 * rows as f64).ceil() as usize).max(1) } else { 0 };
            let wh = if *warn > 0 { (((*warn as f64) / peak as f64 * rows as f64).ceil() as usize).max(1) } else { 0 };
            if level > h {
                l.push(s(" ", th.fg));
            } else if level <= fh {
                l.push(s("█", th.fail));
            } else if level <= fh + wh {
                l.push(s("█", th.warn));
            } else {
                l.push(s("█", theme::mix(th.surface2, th.ok, 0.85)));
            }
        }
        lines.push(Line::from(l));
    }
    // The hours underneath.
    let mut axis = String::from("      ");
    let marks = [(0usize, "24h ago"), (cols / 4, "18h"), (cols / 2, "12h"), (cols * 3 / 4, "6h"), (cols.saturating_sub(3), "now")];
    for (x, label) in marks {
        while util::width(&axis) < 6 + x {
            axis.push(' ');
        }
        axis.push_str(label);
    }
    lines.push(Line::from(muted(axis)));
    f.render_widget(Paragraph::new(lines), inner);
}

fn chip_line(f: &mut Frame, area: Rect, app: &App, st: &State, kind: &Option<String>, n: usize) {
    let th = t();
    let mut spans: Vec<Span> = vec![s(" ", th.fg)];
    let chip = |text: String, on: bool| -> Span<'static> {
        if on {
            Span::styled(format!(" {text} "), Style::new().fg(th.surface).bg(th.accent).add_modifier(Modifier::BOLD))
        } else {
            Span::styled(format!(" {text} "), Style::new().fg(th.dim).bg(th.surface))
        }
    };
    spans.push(chip(format!("all {}", short_n(st.events.len())), kind.is_none()));
    spans.push(s(" ", th.fg));
    for (k, c) in kinds(st) {
        spans.push(chip(format!("{} {k} {}", kind_icon(&k), short_n(c)), kind.as_deref() == Some(k.as_str())));
        spans.push(s(" ", th.fg));
    }
    let mut right: Vec<Span> = Vec::new();
    if app.hist.errors {
        right.push(Span::styled(" errors only ", Style::new().fg(th.surface).bg(th.fail).add_modifier(Modifier::BOLD)));
        right.push(s(" ", th.fg));
    }
    if let Some(i) = app.only {
        right.push(Span::styled(format!(" {} only ", st.name(i)), Style::new().fg(th.surface).bg(theme::host(i)).add_modifier(Modifier::BOLD)));
        right.push(s(" ", th.fg));
    }
    if app.hist.typing || !app.hist.search.is_empty() {
        right.push(s("search: ", th.dim));
        right.push(sb(app.hist.search.clone(), th.fg));
        if app.hist.typing && app.frame % 10 < 5 {
            right.push(s("▌", th.accent2));
        }
        right.push(s("  ", th.fg));
    }
    right.push(muted(format!("{n} shown ")));
    let rw: usize = right.iter().map(|x| util::width(&x.content)).sum();
    let lw: usize = spans.iter().map(|x| util::width(&x.content)).sum();
    if lw + rw > area.width as usize {
        // Too many kinds for one line: only the chosen one and the counts.
        spans = vec![s(" ", th.fg), chip(kind.clone().map(|k| format!("{} {k}", kind_icon(&k))).unwrap_or_else(|| "all kinds".into()), true), muted("  f/F: change ")];
    }
    f.render_widget(Paragraph::new(Line::from(spans)), area);
    let rw = rw as u16;
    if rw < area.width {
        f.render_widget(Paragraph::new(Line::from(right)), Rect { x: area.x + area.width - rw, y: area.y, width: rw, height: 1 });
    }
}

fn short_n(n: usize) -> String {
    if n >= 10_000 { format!("{}k", n / 1000) } else if n >= 1000 { format!("{:.1}k", n as f64 / 1000.0) } else { n.to_string() }
}

fn table(f: &mut Frame, area: Rect, app: &mut App, st: &State, list: &[&Ev]) {
    let th = t();
    let block = frame(app, 1, "Timeline", vec![muted("newest first · i: everything it says ")]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    if list.is_empty() {
        let waiting = st.hosts.iter().any(|h| h.full() && !h.backlog_done);
        empty(f, inner, if waiting { "Reading each machine's logs…" } else { "Nothing matches." });
        return;
    }
    let w = inner.width as usize;
    let rows = inner.height as usize;
    let (sel, first) = window(app.sel(1), list.len(), rows);
    app.set_sel(1, sel);
    let lines: Vec<Line> = list
        .iter()
        .enumerate()
        .skip(first)
        .take(rows)
        .map(|(k, e)| {
            let r = e.role();
            let what = e.what();
            let label = e.label();
            let mut l = vec![
                s(format!("{} ", glyph(r)), theme::role(r)),
                muted(format!("{:<12}", util::when(e.epoch))),
                s(util::pad(st.name(e.host), 15), theme::host(e.host)),
                s(format!("{} ", kind_icon(&e.kind)), th.dim),
                sb(util::pad(&what, 12), if r == Role::Fail { th.fail } else { th.fg }),
                s(" ", th.fg),
                glow(util::pad(&label, 30), e.arrived, if e.live { 8.0 } else { 0.0 }, th.accent2, th.fg),
                s(" ", th.fg),
            ];
            let used: usize = l.iter().map(|x| util::width(&x.content)).sum();
            l.push(s(util::trunc(&e.detail(), w.saturating_sub(used)), match r {
                Role::Fail => th.fail,
                Role::Warn => th.warn,
                _ => th.dim,
            }));
            selected(Line::from(l), app.focus == 1 && k == sel)
        })
        .collect();
    f.render_widget(Paragraph::new(lines), inner);
}

pub fn detail(app: &App, st: &mut State) -> Option<Detail> {
    st.events();
    let st: &State = st;
    let kind = selected_kind(app, st);
    let e = st.events.iter().rev().filter(|e| matches(app, &kind, e)).nth(app.sel(1))?;
    let th = t();
    let row = |k: &str, v: &str| -> Option<Line<'static>> {
        if v.is_empty() {
            return None;
        }
        Some(Line::from(vec![dim(format!("{:<10}", k)), s(v.to_string(), th.fg)]))
    };
    let mut lines: Vec<Line<'static>> = Vec::new();
    let r = e.role();
    lines.push(Line::from(vec![s(format!("{} ", glyph(r)), theme::role(r)), sb(format!("{} {}", e.what(), e.label()), th.fg)]));
    lines.push(Line::from(""));
    let when = format!("{} ({})", chrono_full(e.epoch), util::ago(e.epoch));
    let fields = [
        ("when", when),
        ("machine", st.name(e.host).to_string()),
        ("log", e.kind.clone()),
        ("service", e.service.clone()),
        ("command", e.command.clone()),
        ("status", e.status.clone()),
        ("name", e.name.clone()),
        ("source", e.source.clone()),
        ("target", e.target.clone()),
        ("files", e.total.clone()),
        ("size", if e.size.is_empty() { String::new() } else { format!("{} MB", e.size) }),
        ("data", e.data.clone()),
        ("alert", if e.alert { "yes — worth a popup".into() } else { String::new() }),
    ];
    for (k, v) in fields {
        if let Some(l) = row(k, &v) {
            lines.push(l);
        }
    }
    if !e.log.is_empty() {
        lines.push(Line::from(""));
        lines.push(Line::from(dim("message")));
        for part in e.log.split(". ") {
            lines.push(Line::from(s(part.to_string(), if r == Role::Fail { th.fail } else { th.fg })));
        }
    }
    lines.push(Line::from(""));
    lines.push(Line::from(muted(format!("the same record: matrix log {} — on {}", e.kind, st.name(e.host)))));
    Some(Detail { title: format!("{} record", e.kind), lines, scroll: 0 })
}

fn chrono_full(epoch: f64) -> String {
    use chrono::{Local, TimeZone};
    Local.timestamp_opt(epoch as i64, 0).single().map(|t| t.format("%a %d %b %Y %H:%M:%S").to_string()).unwrap_or_default()
}
