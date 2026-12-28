// health — `matrix health check-all`, run on every machine by its own
// agent: a summary per machine on top, the checks of one machine (←/→), and
// every secret's days left as a bar.
//
// checks.rs sorts the answers: a check is on the page of the machine it is
// about, whichever machine made it, and every machine has the same groups in
// the same order, its last build and updates first. Secrets are only in
// their own panel, a phone's Tailscale key among them.
//
// Asked when each machine connects and every 15 minutes after; r asks
// again now. A check that fails makes its machine's summary red, and the
// failure is also on the Overview's "needs attention" list. Each summary is
// a panel of its own: full screen, it lists that machine's problems. The
// checks full screen also show the ones that do not apply, and the secrets
// how to renew each.

use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::Style;
use ratatui::text::Line;
use ratatui::widgets::Paragraph;
use crate::app::App;
use crate::checks::{self, Check, Group};
use crate::hub::LinkState;
use crate::state::{Role, State};
use crate::ui::theme::{self, t};
use crate::ui::widgets::*;
use crate::ui::{empty, fit, fit_note, frame, place};
use crate::util;

/// The narrowest a machine's card stays readable.
const CARD: usize = 34;

pub fn draw(f: &mut Frame, area: Rect, app: &mut App, st: &mut State) {
    let n = st.hosts.len().max(1);
    app.host = app.host.min(n - 1);
    let hosts = st.hosts.len();
    if app.zoom {
        match app.focus {
            k if k < hosts => summary(f, area, app, st, k),
            k if k == hosts => checks_panel(f, area, app, st),
            _ => secrets_panel(f, area, app, st),
        }
        return;
    }
    let shown = fit(hosts, app.host, area.width as usize, CARD);
    let note = fit_note(st, &shown, &|i| checks::counts(&checks::of(st, i)).2 > 0);
    let [top, more, bottom] = Layout::vertical([Constraint::Length(6), Constraint::Length(u16::from(!note.is_empty())), Constraint::Min(0)]).areas(area);
    f.render_widget(Paragraph::new(Line::from(note)), more);
    let k = shown.len().max(1);
    let cols = Layout::horizontal(vec![Constraint::Ratio(1, k as u32); k]).split(top);
    for (k, i) in shown.enumerate() {
        let r = place(app, i, cols[k]);
        summary(f, r, app, st, i);
    }
    let [checks, secrets] = Layout::horizontal([Constraint::Percentage(64), Constraint::Percentage(36)]).areas(bottom);
    let (checks, secrets) = (place(app, hosts, checks), place(app, hosts + 1, secrets));
    checks_panel(f, checks, app, st);
    secrets_panel(f, secrets, app, st);
}

fn is_problem(c: &Check) -> bool {
    matches!(c.role, Role::Fail | Role::Warn)
}

fn summary(f: &mut Frame, area: Rect, app: &App, st: &State, i: usize) {
    let th = t();
    let h = &st.hosts[i];
    let mut block = frame(app, i, "●", vec![sb(h.dev.name.clone(), theme::host(i)), s(" ", th.fg)]);
    if app.host == i && app.focus != i {
        block = block.border_style(Style::new().fg(theme::mix(th.border, th.accent, 0.5)));
    }
    let inner = block.inner(area);
    f.render_widget(block, area);
    let w = inner.width as usize;
    let list = checks::of(st, i);
    let away = matches!(h.link, LinkState::Lost(_));
    let mut lines: Vec<Line> = Vec::new();
    if !h.dev.nixos && !h.android() {
        lines.push(Line::from(muted("not a NixOS host: `matrix health` does not run there")));
    } else if checks::known(st, i) {
        let (p, wn, fl, sk) = checks::counts(&list);
        lines.push(Line::from(vec![
            sb(format!("✓ {p}  "), th.ok),
            sb(format!("! {wn}  "), if wn > 0 { th.warn } else { th.muted }),
            sb(format!("✗ {fl}  "), if fl > 0 { th.fail } else { th.muted }),
            muted(format!("· {sk} skipped")),
        ]));
        lines.push(Line::from(stack(&[(fl as f64, th.fail), (wn as f64, th.warn), (p as f64, th.ok), (sk as f64, th.surface2)], w)));
        lines.push(Line::from(if away {
            let since = list.iter().find(|c| c.name == "online").map(|c| c.detail.clone()).unwrap_or_default();
            s(util::trunc(&since, w), th.warn)
        } else if h.health.pending() {
            s(format!("{} checking again…", spinner(app.frame)), th.accent2)
        } else if h.health.data.is_some() {
            muted(format!("checked {} in {:.0}s", util::ago(h.health.at), h.health.secs))
        } else {
            muted("as the other machines see it")
        }));
    } else if !h.full() {
        lines.push(Line::from(muted(util::trunc(&if away { h.agent_note() } else { format!("needs the full agent — {}", h.agent_note()) }, w))));
    } else if h.health.pending() {
        lines.push(Line::from(s(format!("{} running every check…", spinner(app.frame)), th.accent2)));
        lines.push(Line::from(sweep(w, app.frame, th.accent2)));
        lines.push(Line::from(muted("services, system, versions, secrets, paths")));
    } else if !h.health.err.is_empty() {
        lines.push(Line::from(s(util::trunc(&h.health.err, w * 2), th.warn)));
        lines.push(Line::from(muted("r to try again")));
    } else {
        lines.push(Line::from(muted("waiting to check")));
    }
    if app.zoom {
        lines.push(Line::from(""));
        if h.health.data.is_some() && !list.iter().any(is_problem) {
            lines.push(Line::from(s("✓ nothing to look at: every check passed or does not apply here", th.ok)));
        }
        for c in list.iter().filter(|c| is_problem(c)) {
            lines.push(Line::from(vec![
                s(format!("{} ", glyph(c.role)), theme::role(c.role)),
                dim(format!("{} · ", c.group.title())),
                sb(format!("{} ", c.name), th.fg),
                s(c.detail.clone(), theme::role(c.role)),
            ]));
        }
    }
    f.render_widget(Paragraph::new(lines).wrap(ratatui::widgets::Wrap { trim: false }), inner);
}

fn checks_panel(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let i = app.host;
    let h = &st.hosts[i];
    let list = checks::of(st, i);
    let k = st.hosts.len();
    let block = frame(app, k, "Checks on", vec![sb(h.dev.name.clone(), theme::host(i)), s(" ", th.fg), if app.problems_only { s("problems only ", th.warn) } else { muted(format!("{} ", list.len())) }])
        .title(right_title(vec![muted(" f: problems only · r: check again ")]));
    let inner = block.inner(area);
    f.render_widget(block, area);
    // What does not apply here is only counted, until the panel is full screen.
    let shown: Vec<&Check> = list.iter().filter(|c| if app.problems_only { is_problem(c) } else { app.zoom || c.always || c.role != Role::Muted }).collect();
    if shown.is_empty() {
        empty(f, inner, "No problems: every check passed or does not apply here.");
        return;
    }
    let w = inner.width as usize;
    let mut lines: Vec<Line> = Vec::new();
    if h.health.data.is_none() && h.health.pending() {
        lines.push(Line::from(s(format!("{} running every check, which takes a minute or two", spinner(app.frame)), th.accent2)));
    }
    for group in Group::ALL {
        let rs: Vec<&&Check> = shown.iter().filter(|c| c.group == group).collect();
        if rs.is_empty() {
            continue;
        }
        let worst = [Role::Fail, Role::Warn, Role::Ok].into_iter().find(|r| rs.iter().any(|c| c.role == *r)).unwrap_or(Role::Muted);
        let bad = rs.iter().filter(|c| is_problem(c)).count();
        lines.push(Line::from(vec![
            s(format!("{} ", glyph(worst)), theme::role(worst)),
            sb(group.title(), th.fg),
            if bad > 0 { s(format!("  {bad} to look at"), theme::role(worst)) } else { muted("") },
        ]));
        let cw = (w / 3).clamp(16, 40);
        for c in rs {
            lines.push(Line::from(vec![
                s("   ", th.fg),
                s(format!("{} ", glyph(c.role)), theme::role(c.role)),
                s(util::pad(&c.name, cw), if c.role == Role::Muted { th.dim } else { th.fg }),
                s(format!(" {}", util::trunc(&c.detail, w.saturating_sub(cw + 6))), if is_problem(c) { theme::role(c.role) } else { th.muted }),
            ]));
        }
    }
    let hidden = list.len() - shown.len();
    if hidden > 0 && !app.problems_only {
        lines.push(Line::from(muted(format!("· {hidden} more do not apply here, full screen lists them"))));
    }
    // ↑/↓ scroll the list; it never scrolls past its end.
    let off = app.sel(k).min(lines.len().saturating_sub(inner.height as usize));
    app.set_sel(k, off);
    f.render_widget(Paragraph::new(lines).scroll((off as u16, 0)), inner);
}

fn secrets_panel(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let (items, never) = checks::secrets(st);
    // Counting down first (soonest on top), then the ones nobody wrote a
    // date for, then one line for every secret that never expires.
    let mut dated: Vec<&checks::Secret> = items.iter().filter(|x| x.days.is_some()).collect();
    dated.sort_by_key(|x| x.days);
    let unknown: Vec<&checks::Secret> = items.iter().filter(|x| x.days.is_none() && x.detail.contains("unknown")).collect();
    let k = st.hosts.len() + 1;
    let block = frame(app, k, "Secrets", vec![muted("days until each one expires ")]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    if items.is_empty() && never == 0 {
        empty(f, inner, "No expiry dates yet — they come with the health checks.");
        return;
    }
    let w = inner.width as usize;
    // Full screen: longer names, and how to renew what is running out.
    let nw = if app.zoom { 34.min(w / 2) } else { (w / 2).clamp(12, 28) };
    let bw = if app.zoom { w.saturating_sub(nw + 10).clamp(4, 40) } else { w.saturating_sub(nw + 10).max(4) };
    let mut lines: Vec<Line> = Vec::new();
    for x in &dated {
        let d = x.days.unwrap_or(0);
        let c = if d < 14 { th.fail } else if d < 45 { th.warn } else { th.ok };
        let fr = (d as f64 / 365.0).clamp(0.0, 1.0);
        let mut l = vec![s(util::pad(&x.name, nw), th.fg), s(" ", th.fg)];
        l.extend(line_bar(fr, bw, c));
        l.push(sb(if d < 0 { "  gone".to_string() } else { format!(" {:>4}d", d) }, c));
        if app.zoom {
            l.push(s(format!("  {}", util::trunc(&x.detail, w.saturating_sub(nw + bw + 10))), if d < 45 { c } else { th.muted }));
        }
        lines.push(Line::from(l));
    }
    if !unknown.is_empty() {
        lines.push(Line::from(""));
        lines.push(Line::from(vec![s("! ", th.warn), dim(format!("{} with no expiry written down — worth finding out:", unknown.len()))]));
        for x in &unknown {
            lines.push(Line::from(vec![s("  ", th.fg), s(util::trunc(&x.name, w.saturating_sub(2)), th.warn)]));
        }
    }
    if never > 0 {
        lines.push(Line::from(""));
        lines.push(Line::from(vec![s("✓ ", th.ok), dim(format!("{never} never expire"))]));
    }
    let off = app.sel(k).min(lines.len().saturating_sub(inner.height as usize));
    app.set_sel(k, off);
    f.render_widget(Paragraph::new(lines).scroll((off as u16, 0)), inner);
}
