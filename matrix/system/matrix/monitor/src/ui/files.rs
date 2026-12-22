// files — files on every machine: what is being copied, moved, synced or
// downloaded right now, what arrived in the download folders, and every
// file that was copied, moved, deleted or changed.
//
//   Moving now     copies (fct), sync and backup runs, Syncthing folders
//                  that are not idle, with where from, where to, how far and
//                  how fast; then busy processes (rsync, borg, builds,
//                  downloads…), and the files Syncthing moved a moment ago
//   Downloads      the newest files of each machine's download folders (a
//                  phone's storage and SD card too), the ones still arriving
//                  with how fast they grow
//   File changes   files copied, moved, deleted or changed, and by what, as
//                  fct and fct-watch recorded them

use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::text::Line;
use ratatui::widgets::Paragraph;

use crate::app::App;
use crate::state::{Activity, DlView, Role, State};
use crate::ui::network::{shown, title};
use crate::ui::theme::{self, t};
use crate::ui::widgets::*;
use crate::ui::{empty, place, window};
use crate::util;

pub const NAMES: [&str; 3] = ["Moving now", "Downloads", "File changes"];

pub fn draw(f: &mut Frame, area: Rect, app: &mut App, st: &mut State) {
    if app.zoom {
        panel(f, area, app, st, app.focus);
        return;
    }
    let [top, bot] = Layout::vertical([Constraint::Percentage(50), Constraint::Percentage(50)]).areas(area);
    let [a, b] = Layout::horizontal([Constraint::Percentage(50), Constraint::Percentage(50)]).areas(top);
    for (k, r) in [(0, a), (1, b), (2, bot)] {
        let r = place(app, k, r);
        panel(f, r, app, st, k);
    }
}

fn panel(f: &mut Frame, area: Rect, app: &mut App, st: &mut State, k: usize) {
    match k {
        0 => moving(f, area, app, st),
        1 => downloads(f, area, app, st),
        _ => changes(f, area, app, st),
    }
}

// --- moving now --------------------------------------------------------------------

fn moving(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let acts: Vec<Activity> = st.activities(app.only);
    let jobs: Vec<(usize, &crate::proto::Job)> = st
        .hosts
        .iter()
        .enumerate()
        .filter(|(i, _)| shown(app, *i))
        .flat_map(|(i, h)| h.procs.jobs.iter().map(move |j| (i, j)))
        .collect();
    let block = title(app, st, 0, NAMES[0], vec![
        s(format!("{} transfers ", acts.len()), if acts.is_empty() { th.muted } else { th.accent2 }),
        s(format!("{} jobs ", jobs.len()), if jobs.is_empty() { th.muted } else { th.fg }),
    ]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    let w = inner.width as usize;
    let mut lines: Vec<Line> = Vec::new();

    for a in &acts {
        let hc = theme::host(a.host);
        let (icon, kc) = match a.kind {
            "sync" => ("⇄", th.accent2),
            "backup" => ("⛁", th.magenta),
            "syncthing" => ("↻", th.info),
            "download" => ("↓", th.ok),
            "delete" => ("✗", th.warn),
            "git" => ("±", th.ok2),
            "copy" => ("⧉", th.accent),
            _ => ("▶", th.dim),
        };
        let mut l1 = vec![s(format!("{} ", spinner(app.frame + a.host as u64 * 3)), kc), sb(format!("{icon} "), kc), sb(util::trunc(&a.title, w.saturating_sub(30)), th.fg)];
        let mut right = format!("on {}", st.name(a.host));
        if let Some(t0) = a.since {
            right.push_str(&format!(" · {}", util::dur(util::now() - t0)));
        }
        let used: usize = l1.iter().map(|x| util::width(&x.content)).sum();
        l1.push(muted(format!("{:>width$}", right, width = w.saturating_sub(used))));
        lines.push(Line::from(l1));

        // Where from, where to, and the flow between them.
        if !a.from.is_empty() || !a.to.is_empty() {
            let (from, to) = (a.from.clone(), a.to.clone());
            let side = (w.saturating_sub(4) * 2 / 5).max(8);
            let fw = (w.saturating_sub(4)).saturating_sub(side * 2).max(6);
            let fc = a.from_host.map(theme::host).unwrap_or(th.dim);
            let tc = a.to_host.map(theme::host).unwrap_or(th.dim);
            let busy = if a.rate.is_empty() { 0.3 } else { 0.8 };
            let mut l2 = vec![s("  ", th.fg), s(util::pad_left(&util::trunc_left(&from, side), side), fc), s(" ", th.fg)];
            l2.extend(flow(fw, app.frame, kc, busy, true));
            l2.push(s(" ", th.fg));
            l2.push(s(util::trunc_left(&to, side), tc));
            lines.push(Line::from(l2));
        }

        // How far along.
        let bw = (w / 2).clamp(10, 40);
        let mut l3 = vec![s("  ", th.fg)];
        match a.progress {
            Some(p) => {
                l3.extend(bar(p, bw, kc));
                l3.push(sb(format!(" {} ", pct(p)), kc));
            }
            None => {
                l3.extend(sweep(bw, app.frame, kc));
                l3.push(s("  ", th.fg));
            }
        }
        if !a.rate.is_empty() {
            l3.push(s(format!(" {} ", a.rate), th.fg));
        }
        if !a.eta.is_empty() {
            l3.push(dim(format!(" eta {} ", a.eta)));
        }
        if !a.detail.is_empty() {
            let used: usize = l3.iter().map(|x| util::width(&x.content)).sum();
            l3.push(muted(util::trunc_left(&a.detail, w.saturating_sub(used + 1))));
        }
        let _ = hc;
        lines.push(Line::from(l3));
    }

    if !jobs.is_empty() {
        if !acts.is_empty() {
            lines.push(Line::from(""));
        }
        lines.push(Line::from(muted("busy processes")));
        for (i, j) in &jobs {
            let kc = match j.kind.as_str() {
                "sync" | "copy" => th.accent2,
                "backup" => th.magenta,
                "build" => th.warn,
                "download" => th.ok,
                "busy" => th.fail,
                _ => th.info,
            };
            let cpu = (j.cpu as f64 / 100.0).clamp(0.0, 1.0);
            let mut l = vec![s("▌", theme::host(*i)), s(format!("{:<9}", j.kind), kc), sb(util::trunc(&j.label, w.saturating_sub(32)), th.fg)];
            let used: usize = l.iter().map(|x| util::width(&x.content)).sum();
            let pad = w.saturating_sub(used + 20);
            l.push(s(" ".repeat(pad), th.fg));
            l.extend(line_bar(cpu, 6, theme::heat(cpu)));
            l.push(s(format!(" {:>4.0}%", j.cpu), theme::heat(cpu)));
            l.push(muted(format!(" {:>5}", util::dur_short(j.age))));
            lines.push(Line::from(l));
        }
    }

    // Files Syncthing moved a moment ago.
    let mut items: Vec<(usize, &crate::proto::StItem)> = st
        .hosts
        .iter()
        .enumerate()
        .filter(|(i, _)| shown(app, *i))
        .flat_map(|(i, h)| h.st_items.iter().take(8).map(move |x| (i, x)))
        .filter(|(_, x)| util::now() - x.ts < 120.0)
        .collect();
    items.sort_by(|a, b| b.1.ts.partial_cmp(&a.1.ts).unwrap_or(std::cmp::Ordering::Equal));
    if !items.is_empty() {
        lines.push(Line::from(""));
        lines.push(Line::from(muted("syncthing, just now")));
        for (i, x) in items.iter().take(6) {
            let (g, c) = if !x.error.is_empty() {
                ("✗", th.fail)
            } else if x.phase == "started" {
                (spinner(app.frame), th.info)
            } else {
                ("✓", th.ok)
            };
            lines.push(Line::from(vec![
                s("▌", theme::host(*i)),
                s(format!("{g} "), c),
                glow(util::trunc_left(&x.item, w.saturating_sub(30)), x.ts, 4.0, th.info, th.fg),
                muted(format!("  {} · {}", x.folder, util::ago(x.ts))),
            ]));
        }
    }

    if lines.is_empty() {
        empty(f, inner, "Nothing is being copied, moved, synced or built on any machine right now.");
        return;
    }
    let rows = inner.height as usize;
    let (sel, first) = window(app.sel(0), lines.len(), rows);
    app.sel.insert((app.tab, 0), sel.min(lines.len().saturating_sub(rows)));
    let first = if app.focus == 0 { first.min(lines.len().saturating_sub(rows)) } else { 0 };
    f.render_widget(Paragraph::new(lines).scroll((first as u16, 0)), inner);
}


// --- downloads ------------------------------------------------------------------------

/// ~/Downloads, "phone · Download", "SD card · Download": where a file is,
/// short.
fn folder_words(dir: &str) -> String {
    if let Some(rest) = dir.strip_prefix("/storage/emulated/0/") {
        format!("phone · {rest}")
    } else if let Some(rest) = dir.strip_prefix("/storage/") {
        format!("SD card · {}", rest.split_once('/').map(|x| x.1).unwrap_or(rest))
    } else {
        util::tilde(dir)
    }
}

fn downloads(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let mut list: Vec<(usize, &DlView)> = st.hosts.iter().enumerate().filter(|(i, _)| shown(app, *i)).flat_map(|(i, h)| h.downloads.iter().map(move |d| (i, d))).collect();
    // What is still arriving first, then the newest.
    list.sort_by(|a, b| b.1.arriving().cmp(&a.1.arriving()).then(b.1.f.mtime.partial_cmp(&a.1.f.mtime).unwrap_or(std::cmp::Ordering::Equal)));
    let arriving = list.iter().filter(|(_, d)| d.arriving()).count();
    let today = list.iter().filter(|(_, d)| util::now() - d.f.mtime < 86400.0).count();
    let block = title(app, st, 1, NAMES[1], vec![
        s(format!("{today} today "), th.fg),
        if arriving > 0 { s(format!("{arriving} arriving "), th.ok) } else { muted("") },
    ]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    if list.is_empty() {
        let any = st.hosts.iter().any(|h| !h.downloads.is_empty() || h.online());
        empty(f, inner, if any { "Nothing in any download folder yet (a machine not rebuilt with this monitor does not say)." } else { "No machine is connected." });
        return;
    }
    let w = inner.width as usize;
    let show_host = app.only.is_none() && st.hosts.len() > 1;
    let host_w = if show_host { 11 } else { 0 };
    let folder_w = if w >= 90 { 22 } else { 0 };
    let name_w = w.saturating_sub(1 + host_w + 2 + 9 + 12 + 9 + folder_w).max(12);
    let rows = inner.height as usize;
    let (sel, first) = window(app.sel(1), list.len(), rows);
    app.sel.insert((app.tab, 1), sel);
    let lines: Vec<Line> = list
        .iter()
        .enumerate()
        .skip(first)
        .take(rows)
        .map(|(k, (i, d))| {
            let coming = d.arriving();
            let (g, gc) = if coming {
                (spinner(app.frame + *i as u64).to_string(), th.ok)
            } else if d.f.dir {
                ("▸".to_string(), th.info)
            } else {
                ("✓".to_string(), th.muted)
            };
            let mut l = vec![s("▌", theme::host(*i))];
            if show_host {
                l.push(s(util::pad(st.name(*i), host_w - 1), theme::host(*i)));
                l.push(s(" ", th.fg));
            }
            l.push(s(format!("{g} "), gc));
            l.push(glow(util::pad(&d.f.name, name_w), d.f.mtime, 20.0, th.ok, if coming { th.fg } else { th.dim }));
            l.push(s(format!(" {:>8}", if d.f.dir { "folder".to_string() } else { util::bytes(d.f.size) }), th.fg));
            if coming && d.rate > 0.0 {
                l.push(s(format!(" {:>11}", format!("+{}", util::rate(d.rate))), th.ok));
            } else if coming {
                l.push(muted(format!(" {:>11}", "arriving")));
            } else {
                l.push(s(" ".repeat(12), th.fg));
            }
            l.push(muted(format!(" {:>8}", util::ago(d.f.mtime))));
            if folder_w > 0 {
                l.push(dim(format!("  {}", util::trunc(&folder_words(&d.dir), folder_w - 2))));
            }
            selected(Line::from(l), app.focus == 1 && k == sel)
        })
        .collect();
    f.render_widget(Paragraph::new(lines), inner);
}

// --- file changes ----------------------------------------------------------------------------------

fn changes(f: &mut Frame, area: Rect, app: &mut App, st: &mut State) {
    st.events();
    let st: &State = st;
    let th = t();
    let only = app.only;
    let w = area.width.saturating_sub(4) as usize;
    let mut lines: Vec<Line> = Vec::new();
    let names: Vec<String> = st.hosts.iter().map(|h| h.dev.name.clone()).collect();
    let mut n = 0;
    for e in st.events.iter().rev() {
        if e.kind != "file-changes" && e.kind != "file-watch" {
            continue;
        }
        if only.is_some_and(|o| o != e.host) || e.status == "started" {
            continue;
        }
        n += 1;
        if lines.len() >= 300 {
            continue;
        }
        let what = e.what();
        let wc = match what.as_str() {
            "rm" | "deleted" | "trash" => th.fail,
            "mv" | "moved" | "renamed" => th.warn,
            "cp" | "created" | "rsync" | "scp" => th.ok,
            "modified" | "changed" | "written" => th.info,
            _ => th.accent,
        };
        let by = if e.kind == "file-watch" {
            let unit = e.data_field("unit");
            if e.command.is_empty() { unit } else { e.command.clone() }
        } else {
            let caller = e.data_field("caller");
            if caller.is_empty() { "shell".to_string() } else { caller }
        };
        let place = if !e.source.is_empty() && !e.target.is_empty() {
            format!("{} → {}", util::tilde(&e.source), util::tilde(&e.target))
        } else if !e.source.is_empty() {
            util::tilde(&e.source)
        } else {
            util::tilde(&e.target)
        };
        let count = match e.total.as_str() {
            "" | "1" => String::new(),
            t => format!(" ({t} files)"),
        };
        let r = e.role();
        let host_w = if only.is_none() { 10 } else { 0 };
        let mut l = vec![s("▌", theme::host(e.host))];
        if host_w > 0 {
            l.push(s(util::pad(&names[e.host], host_w), theme::host(e.host)));
        }
        l.push(muted(format!(" {} ", util::when(e.epoch))));
        l.push(sb(util::pad(&what, 9), wc));
        let used = 1 + host_w + 8 + 9 + 16;
        l.push(glow(util::trunc_left(&format!("{place}{count}"), w.saturating_sub(used)), e.arrived, if e.live { 6.0 } else { 0.0 }, wc, th.fg));
        let cur: usize = l.iter().map(|x| util::width(&x.content)).sum();
        l.push(muted(util::pad_left(&util::trunc(&format!(" by {by}"), 16), w.saturating_sub(cur))));
        if r == Role::Fail && e.kind == "file-changes" {
            l.push(s(" ✗", th.fail));
        }
        lines.push(Line::from(l));
    }
    let block = title(app, st, 2, NAMES[2], vec![s(format!("{n} changes "), th.fg), muted("kept by fct and fct-watch ")]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    if lines.is_empty() {
        empty(f, inner, "No file was copied, moved, deleted or changed lately.");
        return;
    }
    let rows = inner.height as usize;
    let (sel, first) = window(app.sel(2), lines.len(), rows);
    app.sel.insert((app.tab, 2), sel);
    let first = if app.focus == 2 { first } else { 0 };
    f.render_widget(Paragraph::new(lines).scroll((first as u16, 0)), inner);
}
