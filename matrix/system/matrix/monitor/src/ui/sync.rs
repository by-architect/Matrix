// sync — where every folder goes: the scheme (ui/scheme.rs) of every disk
// with the pairs, backups and Syncthing folders between them, live; then
// every sync pair and borg backup of every machine (from `matrix sync
// config`), what each one did over the last day, whether it is running
// now, when it runs next, and why it failed when it did; and Syncthing's
// folders and devices on each machine.
//
// The day strip has one cell per hour, newest on the right: green when
// every run that hour worked, red when one failed, dim when none ran.

use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::text::{Line, Span};
use ratatui::widgets::Paragraph;
use serde_json::Value;

use crate::app::{App, Detail};
use crate::state::{Ev, Role, State};
use crate::ui::theme::{self, t};
use crate::ui::widgets::*;
use crate::ui::scheme::{self, Kind};
use crate::ui::{empty, frame, place, window};
use crate::util::{self, field};

/// One configured pair or backup, with what is known about its runs.
pub struct Job {
    pub name: String,
    /// The machine that runs it.
    pub host: String,
    pub from: String,
    pub from_host: String,
    pub to: String,
    pub to_host: String,
    pub every: String,
    pub running_since: Option<f64>,
    pub retrying: bool,
    pub next: Option<f64>,
    pub last: Option<Ev>,
}

fn jobs(st: &mut State, backup: bool) -> Vec<Job> {
    st.events();
    let st: &State = st;
    let Some(cfg) = st.sync_config().and_then(|c| c.as_object()) else { return Vec::new() };
    // Each job's newest outcome, in one pass over the records.
    let mut last: std::collections::HashMap<&str, &Ev> = std::collections::HashMap::new();
    for e in st.events.iter().rev() {
        if e.kind == "sync-backup" && e.status != "started" && !e.name.is_empty() {
            last.entry(e.name.as_str()).or_insert(e);
        }
    }
    let mut out = Vec::new();
    for (host, v) in cfg {
        let list = v.get(if backup { "backups" } else { "pairs" }).and_then(|a| a.as_array()).cloned().unwrap_or_default();
        let idx = st.fleet.by_name(host);
        for p in list {
            let name = field(&p, "name");
            let (from_host, from, to_host, to) = if backup {
                (host.clone(), field(&p, "source"), host.clone(), field(&p, "repository"))
            } else {
                let src = p.get("source").cloned().unwrap_or(Value::Null);
                let tgt = p.get("target").cloned().unwrap_or(Value::Null);
                let sh = field(&src, "host");
                let th = field(&tgt, "host");
                (if sh.is_empty() { host.clone() } else { sh }, field(&src, "path"), if th.is_empty() { host.clone() } else { th }, field(&tgt, "path"))
            };
            let unit = format!("matrix-sync-backup-manager-{}-{}.service", if backup { "backup" } else { "sync" }, name);
            let (mut running_since, mut retrying, mut next) = (None, false, None);
            if let Some(i) = idx {
                let h = &st.hosts[i];
                if let Some(u) = h.units.units.iter().find(|u| u.unit == unit) {
                    if u.active == "activating" {
                        running_since = Some(u.since.unwrap_or(util::now()));
                        retrying = u.sub == "auto-restart";
                    }
                }
                next = h.units.timers.iter().find(|t| t.activates == unit).and_then(|t| t.next);
            }
            let last = last.get(name.as_str()).map(|e| (*e).clone());
            out.push(Job {
                name,
                host: host.clone(),
                from,
                from_host,
                to,
                to_host,
                every: field(&p, "interval"),
                running_since,
                retrying,
                next,
                last,
            });
        }
    }
    // What is running, then what failed last time, then the rest; this
    // machine's own first within each.
    let rank = |j: &Job| {
        let state = if j.running_since.is_some() {
            0
        } else if j.last.as_ref().map(|e| e.role() == Role::Fail).unwrap_or(false) {
            1
        } else {
            2
        };
        (state, st.fleet.by_name(&j.host).unwrap_or(usize::MAX), j.name.clone())
    };
    out.sort_by_key(rank);
    out
}

/// For every job, 24 cells, one per hour, oldest first: the worst outcome
/// that hour. One pass over the last day of records.
fn day_strips(st: &State) -> std::collections::HashMap<String, Vec<Option<Role>>> {
    let now = util::now();
    let mut out: std::collections::HashMap<String, Vec<Option<Role>>> = std::collections::HashMap::new();
    let rank = |r: Option<Role>| match r {
        Some(Role::Fail) => 3,
        Some(Role::Warn) => 2,
        Some(_) => 1,
        None => 0,
    };
    for e in st.events.iter().rev() {
        if now - e.epoch > 86400.0 {
            break;
        }
        if e.kind != "sync-backup" || e.status == "started" {
            continue;
        }
        let cells = out.entry(e.name.clone()).or_insert_with(|| vec![None; 24]);
        let k = 23 - (((now - e.epoch) / 3600.0) as usize).min(23);
        let r = Some(e.role());
        if rank(r) > rank(cells[k]) {
            cells[k] = r;
        }
    }
    out
}

pub fn draw(f: &mut Frame, area: Rect, app: &mut App, st: &mut State) {
    let pairs = jobs(st, false);
    let backups = jobs(st, true);
    let st: &State = st;
    if app.zoom {
        match app.focus {
            0 => scheme_panel(f, area, app, st),
            1 => table(f, area, app, st, &pairs, 1),
            2 => table(f, area, app, st, &backups, 2),
            _ => syncthing(f, area, app, st),
        }
        return;
    }
    // The scheme as tall as it is drawn (within a share of the tab), the
    // tables under it.
    let sc = scheme::build(st);
    let natural = scheme::draw(&sc, area.width.saturating_sub(4), app.frame, None, None).lines.len() as u16 + 4;
    let lo = area.height * 45 / 100;
    let hi = area.height * 68 / 100;
    let top_h = natural.max(lo).min(hi.max(lo));
    let [top, bottom] = Layout::vertical([Constraint::Length(top_h), Constraint::Min(0)]).areas(area);
    let [a, b, c] = Layout::horizontal([Constraint::Percentage(42), Constraint::Percentage(30), Constraint::Percentage(28)]).areas(bottom);
    let top = place(app, 0, top);
    scheme_panel(f, top, app, st);
    let (a, b, c) = (place(app, 1, a), place(app, 2, b), place(app, 3, c));
    table(f, a, app, st, &pairs, 1);
    table(f, b, app, st, &backups, 2);
    syncthing(f, c, app, st);
}

/// The scheme: a line of what the colors mean, the picture, and what the
/// selected arrow is.
fn scheme_panel(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let sc = scheme::build(st);
    let order = scheme::order(&sc);
    let running = sc.links.iter().filter(|l| l.running).count();
    let failed = sc.links.iter().filter(|l| l.failed).count();
    let block = frame(app, 0, "Sync scheme", vec![
        muted(format!("{} disks · {} arrows ", sc.boxes.len(), sc.links.len())),
        if running > 0 { s(format!("{running} moving "), th.accent2) } else { muted("") },
        if failed > 0 { s(format!("{failed} failed "), th.fail) } else { muted("") },
    ]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    if inner.height < 3 {
        return;
    }
    let [legend, body, status] = Layout::vertical([Constraint::Length(1), Constraint::Min(0), Constraint::Length(1)]).areas(inner);
    let key = |text: &str, c| vec![s(text.to_string(), c), dim("  ")];
    let mut l = Vec::new();
    l.extend(key("──▶ sync pair (rsync)", Kind::Rsync.color()));
    l.extend(key("◀──▶ Syncthing", Kind::Syncthing.color()));
    l.extend(key("──▶ backup (borg)", Kind::Backup.color()));
    l.extend(key("•● moving now", th.fg));
    l.extend(key("▶ red: last run failed", th.fail));
    f.render_widget(Paragraph::new(Line::from(l)), legend);

    // ↑/↓ go through the arrows.
    let sel = if order.is_empty() { None } else {
        let k = app.sel(0).min(order.len() - 1);
        app.set_sel(0, k);
        Some(order[k])
    };
    // A short panel keeps fewer of the folders nothing goes to, step by step.
    let mut d = scheme::draw(&sc, body.width, app.frame, sel, None);
    for cap in [16, 12, 9, 6, 4, 2] {
        if d.lines.len() <= body.height as usize {
            break;
        }
        d = scheme::draw(&sc, body.width, app.frame, sel, Some(cap));
    }
    // Scrolled only as far as the selected arrow needs: both its ends when
    // they fit, else where it starts.
    let h = body.height as usize;
    let (a, b) = d.focus_rows;
    let (lo, hi) = (a.min(b), a.max(b));
    let off = if hi < h {
        0
    } else if hi - lo + 2 <= h {
        hi + 2 - h
    } else {
        a.saturating_sub(1)
    };
    let off = off.min(d.lines.len().saturating_sub(h));
    let shown: Vec<Line> = d.lines.into_iter().skip(off).take(h).collect();
    f.render_widget(Paragraph::new(shown), body);

    // The selected arrow, in words.
    let mut line: Vec<Span> = Vec::new();
    match sel.and_then(|k| sc.links.get(k)) {
        Some(x) => {
            let (g, gc) = if x.running {
                (spinner(app.frame).to_string(), x.kind.color())
            } else if x.failed {
                ("✗".to_string(), th.fail)
            } else {
                ("▸".to_string(), x.kind.color())
            };
            line.push(s(format!("{g} "), gc));
            line.push(sb(format!("{} ", x.kind.word()), x.kind.color()));
            line.push(s(format!("{}  ", x.name), th.fg));
            line.push(dim(format!("{} {} {}", util::tilde(&x.from_place), if x.both { "⇄" } else { "→" }, util::tilde(&x.to_place))));
            if let Some(r) = x.runner {
                line.push(muted(format!("  · runs on {}", st.name(r))));
            }
            if let Some(t0) = x.last {
                line.push(muted(format!("  · last {}", util::ago(t0))));
            }
            line.push(muted("  · ↑↓ next · i: details"));
        }
        None if st.sync_config().is_none() && st.hosts.iter().any(|h| h.sync.pending()) => line.push(muted("Reading the sync configuration…")),
        None => line.push(muted("No pair, backup or shared Syncthing folder yet (the configuration comes from a connected NixOS host).")),
    }
    if !d.left_out.is_empty() {
        line.push(muted(format!("  · no room for {} (full screen: Enter)", d.left_out.join(", "))));
    }
    f.render_widget(Paragraph::new(Line::from(line)), status);
}

/// i on the scheme: the selected arrow's pair, backup or shared folder.
pub fn scheme_detail(app: &App, st: &mut State) -> Option<Detail> {
    let sc = scheme::build(st);
    let order = scheme::order(&sc);
    let x = sc.links.get(*order.get(app.sel(0))?)?.clone();
    match x.kind {
        Kind::Rsync | Kind::Backup => {
            let backup = x.kind == Kind::Backup;
            let list = jobs(st, backup);
            let j = list.iter().find(|j| j.name == x.name)?;
            Some(job_detail(st, j, backup))
        }
        Kind::Syncthing => {
            let th = t();
            let mut lines: Vec<Line<'static>> = vec![
                Line::from(vec![dim("folder       "), sb(x.name.clone(), th.fg)]),
                Line::from(vec![dim("shared by    "), s(format!("{}  ⇄  {}", x.from_place, x.to_place), th.fg)]),
                Line::from(""),
            ];
            for (i, h) in st.hosts.iter().enumerate() {
                let Some(sy) = &h.st else { continue };
                for fo in sy.folders.iter().filter(|fo| fo.label == x.name) {
                    let state = if sy.config_only { "(its state is not read on this machine)".to_string() } else { fo.state.clone() };
                    lines.push(Line::from(vec![s("▌", theme::host(i)), sb(format!("{:<16}", h.dev.name), theme::host(i)), s(util::tilde(&fo.path), th.fg)]));
                    lines.push(Line::from(vec![dim("  state        "), s(state, th.fg)]));
                    if !sy.config_only {
                        lines.push(Line::from(vec![dim("  in sync      "), s(format!("{} of {}", util::bytes(fo.in_sync_bytes), util::bytes(fo.global_bytes)), th.fg)]));
                        if fo.need_files > 0 {
                            lines.push(Line::from(vec![dim("  to go        "), s(format!("{} files, {}", fo.need_files, util::bytes(fo.need_bytes)), th.warn)]));
                        }
                        if fo.errors > 0 {
                            lines.push(Line::from(vec![dim("  errors       "), s(fo.errors.to_string(), th.fail)]));
                        }
                    }
                    lines.push(Line::from(vec![dim("  shared with  "), s(fo.devices.join(", "), th.fg)]));
                    lines.push(Line::from(""));
                }
            }
            Some(Detail { title: format!("Syncthing {}", x.name), lines, scroll: 0 })
        }
    }
}

fn table(f: &mut Frame, area: Rect, app: &mut App, st: &State, jobs: &[Job], k: usize) {
    let th = t();
    let what = if k == 1 { "Sync pairs" } else { "Backups" };
    let running = jobs.iter().filter(|j| j.running_since.is_some()).count();
    let failing = jobs.iter().filter(|j| j.last.as_ref().map(|e| e.role() == Role::Fail).unwrap_or(false)).count();
    let block = frame(app, k, what, vec![
        muted(format!("{} ", jobs.len())),
        if running > 0 { s(format!("{running} running "), th.accent2) } else { muted("") },
        if failing > 0 { s(format!("{failing} failing "), th.fail) } else { muted("") },
    ]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    if jobs.is_empty() {
        let msg = if st.hosts.iter().any(|h| h.sync.pending()) {
            "Reading the sync configuration…"
        } else if st.sync_config().is_none() {
            "No sync configuration yet (it comes from `matrix sync config` on a connected NixOS host)."
        } else {
            "None configured."
        };
        empty(f, inner, msg);
        return;
    }
    let w = inner.width as usize;
    // A narrow table leaves out the next run, then the day.
    let show_day = w >= 96;
    let show_next = w >= 70;
    let name_w = (w / 4).clamp(12, 36);
    let fixed = name_w + 2 + 1 + 7 + 10 + if show_next { 9 } else { 0 } + if show_day { 26 } else { 0 };
    let flow_w = w.saturating_sub(fixed).clamp(12, 70);
    let mut lines: Vec<Line> = vec![Line::from(muted(format!(
        "  {:<nw$} {:<fw$} {:>5}  {:<9} {}{}",
        "name",
        "from → to",
        "every",
        "last",
        if show_next { format!("{:<8} ", "next") } else { String::new() },
        if show_day { "last 24 hours" } else { "" },
        nw = name_w,
        fw = flow_w
    )))];
    let rows = inner.height as usize - 1;
    let (sel, first) = window(app.sel(k), jobs.len(), rows);
    app.set_sel(k, sel);
    let strips = day_strips(st);
    let none = vec![None; 24];
    for (n, j) in jobs.iter().enumerate().skip(first).take(rows) {
        let (g, gc) = if j.retrying {
            ("↻".to_string(), th.warn)
        } else if j.running_since.is_some() {
            (spinner(app.frame + n as u64).to_string(), th.accent2)
        } else {
            match j.last.as_ref().map(|e| e.role()) {
                Some(r) => (glyph(r).to_string(), theme::role(r)),
                None => ("·".to_string(), th.muted),
            }
        };
        let fi = st.fleet.by_name(&j.from_host);
        let ti = st.fleet.by_name(&j.to_host);
        let side = flow_w.saturating_sub(5) / 2;
        let from = util::trunc_left(&format!("{}:{}", j.from_host, util::tilde(&j.from)), side);
        let to = util::trunc_left(&format!("{}:{}", j.to_host, util::tilde(&j.to)), side);
        let mut l: Vec<Span> = vec![s(format!("{g} "), gc), sb(util::pad(&j.name, name_w), theme::host(st.fleet.by_name(&j.host).unwrap_or(0))), s(" ", th.fg)];
        l.push(s(util::pad_left(&from, side), fi.map(theme::host).unwrap_or(th.dim)));
        if j.running_since.is_some() {
            l.extend(flow(5, app.frame, th.accent2, 0.6, true));
        } else {
            l.push(muted(" ──▶ "));
        }
        l.push(s(util::pad(&to, flow_w.saturating_sub(side + 5)), ti.map(theme::host).unwrap_or(th.dim)));
        l.push(dim(format!(" {:>5}  ", util::trunc(&j.every, 5))));
        match (&j.running_since, &j.last) {
            (Some(t0), _) => l.push(s(format!("{:<9} ", format!("for {}", util::dur_short(util::now() - t0))), th.accent2)),
            (None, Some(e)) => l.push(s(format!("{:<9} ", util::ago(e.epoch)), theme::role(e.role()))),
            (None, None) => l.push(muted(format!("{:<9} ", "not in 2d"))),
        }
        if show_next {
            l.push(dim(format!("{:<8} ", j.next.map(util::until).unwrap_or_else(|| "—".into()))));
        }
        if show_day {
            for cell in strips.get(&j.name).unwrap_or(&none).iter().copied() {
                l.push(match cell {
                    None => s("·", th.surface2),
                    Some(Role::Fail) => s("▮", th.fail),
                    Some(Role::Warn) => s("▮", th.warn),
                    Some(_) => s("▮", th.ok),
                });
            }
        }
        if let Some(e) = &j.last {
            if e.role() == Role::Fail && !e.log.is_empty() {
                let used: usize = l.iter().map(|x| util::width(&x.content)).sum();
                l.push(s(util::trunc(&format!("  {}", e.log), w.saturating_sub(used)), th.fail));
            }
        }
        lines.push(selected(Line::from(l), app.focus == k && n == sel));
    }
    f.render_widget(Paragraph::new(lines), inner);
}

fn syncthing(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let mut lines: Vec<Line> = Vec::new();
    let mut total = 0;
    let w = area.width.saturating_sub(4) as usize;
    for (i, h) in st.hosts.iter().enumerate() {
        let Some(sy) = &h.st else { continue };
        if !sy.ok {
            lines.push(Line::from(vec![s("▌", theme::host(i)), sb(format!("{} ", h.dev.name), theme::host(i)), muted(util::trunc(&sy.err, w.saturating_sub(20)))]));
            continue;
        }
        let peers: Vec<Span> = sy
            .devices
            .iter()
            .flat_map(|d| {
                let c = if d.connected { th.ok } else { th.muted };
                let mut v = vec![s(if d.connected { "● " } else { "○ " }, c), s(d.name.clone(), if d.connected { th.fg } else { th.muted })];
                if d.in_bps + d.out_bps > 100.0 {
                    v.push(s(format!(" ↓{} ↑{}", util::rate_short(d.in_bps), util::rate_short(d.out_bps)), th.info));
                }
                v.push(s("  ", th.fg));
                v
            })
            .collect();
        let mut head = vec![s("▌", theme::host(i)), sb(format!("{}  ", h.dev.name), theme::host(i))];
        if sy.config_only {
            head.push(muted("its config: which folders it shares with whom"));
        } else {
            head.push(muted("devices: "));
            head.extend(peers);
        }
        lines.push(Line::from(head));
        for fo in &sy.folders {
            total += 1;
            let p = if fo.global_bytes > 0 { fo.in_sync_bytes as f64 / fo.global_bytes as f64 } else { 1.0 };
            if sy.config_only {
                lines.push(Line::from(vec![s("  ", th.fg), s("· ", th.muted), s(util::pad(&fo.label, 22), th.fg), dim(format!(" {}", util::tilde(&fo.path))), muted(format!("  with {}", fo.devices.join(", ")))]));
                continue;
            }
            let (g, c) = match fo.state.as_str() {
                "idle" if fo.need_files == 0 => ("✓".to_string(), th.ok),
                "idle" => ("!".to_string(), th.warn),
                "syncing" | "sync-preparing" | "scanning" | "sync-waiting" | "scan-waiting" => (spinner(app.frame).to_string(), th.accent2),
                "error" => ("✗".to_string(), th.fail),
                "paused" => ("‖".to_string(), th.muted),
                _ => ("·".to_string(), th.muted),
            };
            let bw = (w / 5).clamp(8, 24);
            let mut l = vec![s("  ", th.fg), s(format!("{g} "), c), s(util::pad(&fo.label, 22), th.fg), s(" ", th.fg)];
            l.extend(bar(p, bw, if fo.errors > 0 { th.fail } else { th.info }));
            l.push(s(format!(" {} ", pct(p)), th.info));
            l.push(dim(format!(" {:<12}", fo.state)));
            if fo.need_files > 0 {
                l.push(s(format!(" {} files, {} to go", fo.need_files, util::bytes(fo.need_bytes)), th.warn));
            } else {
                l.push(muted(format!(" {} in sync", util::bytes(fo.global_bytes))));
            }
            if fo.errors > 0 {
                l.push(s(format!("  {} errors", fo.errors), th.fail));
            }
            lines.push(Line::from(l));
        }
    }
    let block = frame(app, 3, "Syncthing", vec![muted(format!("{total} folders "))]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    if lines.is_empty() {
        empty(f, inner, "Syncthing's API is not answering on any connected machine (the full agent reads it).");
        return;
    }
    let off = app.sel(3).min(lines.len().saturating_sub(inner.height as usize));
    app.set_sel(3, off);
    f.render_widget(Paragraph::new(lines).scroll((off as u16, 0)), inner);
}

/// i on a pair or backup: its configuration and its recent runs.
pub fn detail(app: &App, st: &mut State) -> Option<Detail> {
    let backup = app.focus == 2;
    if !matches!(app.focus, 1 | 2) {
        return None;
    }
    let list = jobs(st, backup);
    let j = list.get(app.sel(app.focus))?;
    Some(job_detail(st, j, backup))
}

fn job_detail(st: &State, j: &Job, backup: bool) -> Detail {
    let th = t();
    let mut lines: Vec<Line<'static>> = Vec::new();
    lines.push(Line::from(vec![dim("runs on      "), sb(j.host.clone(), th.fg)]));
    lines.push(Line::from(vec![dim("from         "), s(format!("{}:{}", j.from_host, j.from), th.fg)]));
    lines.push(Line::from(vec![dim(if backup { "repository   " } else { "to           " }), s(format!("{}:{}", j.to_host, j.to), th.fg)]));
    lines.push(Line::from(vec![dim("every        "), s(j.every.clone(), th.fg)]));
    if let Some((_, p)) = st.pair(&j.name) {
        for key in ["move", "deleteTarget", "requireMount", "minFreeSpaceMB", "keep"] {
            if let Some(v) = p.get(key) {
                if !v.is_null() && v != "" {
                    lines.push(Line::from(vec![dim(format!("{:<13}", key)), s(v.to_string().trim_matches('"').to_string(), th.fg)]));
                }
            }
        }
    }
    lines.push(Line::from(""));
    lines.push(Line::from(sb("Runs, newest first (last two days)", th.accent2)));
    // Pair each outcome with the start before it, for how long it took.
    let evs: Vec<&Ev> = st.events.iter().filter(|e| e.kind == "sync-backup" && e.name == j.name).collect();
    let mut shown = 0;
    for (k, e) in evs.iter().enumerate().rev() {
        if e.status == "started" {
            continue;
        }
        let took = evs[..k].iter().rev().find(|x| x.status == "started").map(|x| e.epoch - x.epoch).filter(|d| *d >= 0.0 && *d < 86400.0);
        let r = e.role();
        let mut l = vec![
            s(format!("{} ", glyph(r)), theme::role(r)),
            s(format!("{:<14}", util::when(e.epoch)), th.fg),
            s(format!("{:<8}", e.status), theme::role(r)),
            dim(format!("{:<10}", took.map(util::dur).unwrap_or_default())),
        ];
        let mut more = Vec::new();
        if !e.total.is_empty() {
            more.push(format!("{} files", e.total));
        }
        if !e.size.is_empty() {
            more.push(format!("{} MB", e.size));
        }
        if !e.log.is_empty() {
            more.push(e.log.clone());
        }
        l.push(s(more.join(" · "), if r == Role::Fail { th.fail } else { th.dim }));
        lines.push(Line::from(l));
        shown += 1;
        if shown >= 60 {
            break;
        }
    }
    if shown == 0 {
        lines.push(Line::from(muted("No runs recorded in the last two days.")));
    }
    Detail { title: format!("{} {}", if backup { "backup" } else { "sync" }, j.name), lines, scroll: 0 }
}
