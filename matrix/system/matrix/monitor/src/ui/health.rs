// health — `matrix health check-all`, run on every machine by its own
// agent: a summary per machine on top, the checks of one machine (←/→)
// grouped by what they check, and every secret's days left as a bar.
//
// Asked when each machine connects and every 15 minutes after; r asks
// again now. A check that fails makes its machine's summary red, and the
// failure is also on the Overview's "needs attention" list. Each summary is
// a panel of its own: full screen, it lists that machine's problems.

use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::Style;
use ratatui::text::Line;
use ratatui::widgets::Paragraph;
use serde_json::Value;

use crate::app::App;
use crate::state::{Role, State};
use crate::ui::theme::{self, t};
use crate::ui::widgets::*;
use crate::ui::{empty, frame, outcome_role, place};
use crate::util::{self, field};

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
    let [top, bottom] = Layout::vertical([Constraint::Length(6), Constraint::Min(0)]).areas(area);
    let cols = Layout::horizontal(vec![Constraint::Ratio(1, n as u32); n]).split(top);
    for i in 0..hosts {
        let r = place(app, i, cols[i]);
        summary(f, r, app, st, i);
    }
    let [checks, secrets] = Layout::horizontal([Constraint::Percentage(64), Constraint::Percentage(36)]).areas(bottom);
    let (checks, secrets) = (place(app, hosts, checks), place(app, hosts + 1, secrets));
    checks_panel(f, checks, app, st);
    secrets_panel(f, secrets, app, st);
}

fn rows(st: &State, i: usize) -> Vec<Value> {
    st.hosts[i].health.data.as_ref().and_then(|d| d.get("rows")).and_then(|r| r.as_array()).cloned().unwrap_or_default()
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
    let mut lines: Vec<Line> = Vec::new();
    if !h.dev.nixos && !h.android() {
        lines.push(Line::from(muted("not a NixOS host: `matrix health` does not run there")));
    } else if !h.full() && h.health.data.is_none() {
        lines.push(Line::from(muted(util::trunc(&format!("needs the full agent — {}", h.agent_note()), w))));
    } else if let Some((p, wn, fl, sk)) = h.health_counts() {
        lines.push(Line::from(vec![
            sb(format!("✓ {p}  "), th.ok),
            sb(format!("! {wn}  "), if wn > 0 { th.warn } else { th.muted }),
            sb(format!("✗ {fl}  "), if fl > 0 { th.fail } else { th.muted }),
            muted(format!("· {sk} skipped")),
        ]));
        lines.push(Line::from(stack(&[(fl as f64, th.fail), (wn as f64, th.warn), (p as f64, th.ok), (sk as f64, th.surface2)], w)));
        let when = if h.health.pending() {
            s(format!("{} checking again…", spinner(app.frame)), th.accent2)
        } else {
            muted(format!("checked {} in {:.0}s", util::ago(h.health.at), h.health.secs))
        };
        lines.push(Line::from(when));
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
        let problems: Vec<Value> = rows(st, i).into_iter().filter(|r| matches!(field(r, "outcome").as_str(), "fail" | "warn")).collect();
        lines.push(Line::from(""));
        if problems.is_empty() && h.health.data.is_some() {
            lines.push(Line::from(s("✓ nothing to look at: every check passed or does not apply here", th.ok)));
        }
        for r in problems {
            let role = outcome_role(&field(&r, "outcome"));
            lines.push(Line::from(vec![
                s(format!("{} ", glyph(role)), theme::role(role)),
                sb(format!("{} ", field(&r, "service")), th.fg),
                s(format!("{} ", field(&r, "check")), th.fg),
                s(field(&r, "detail"), theme::role(role)),
            ]));
        }
    }
    f.render_widget(Paragraph::new(lines).wrap(ratatui::widgets::Wrap { trim: false }), inner);
}

fn checks_panel(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let i = app.host;
    let h = &st.hosts[i];
    let all = rows(st, i);
    let shown: Vec<&Value> = all.iter().filter(|r| !app.problems_only || matches!(field(r, "outcome").as_str(), "fail" | "warn")).collect();
    let k = st.hosts.len();
    let block = frame(app, k, "Checks on", vec![sb(h.dev.name.clone(), theme::host(i)), s(" ", th.fg), if app.problems_only { s("problems only ", th.warn) } else { muted(format!("{} ", all.len())) }])
        .title(right_title(vec![muted(" f: problems only · r: check again ")]));
    let inner = block.inner(area);
    f.render_widget(block, area);
    if shown.is_empty() {
        let msg = if app.problems_only && !all.is_empty() {
            "No problems: every check passed or does not apply here."
        } else if h.health.pending() {
            "Checking…"
        } else {
            "No checks yet."
        };
        empty(f, inner, msg);
        return;
    }
    // Grouped by service, worst group first.
    let mut groups: Vec<(String, Vec<&Value>)> = Vec::new();
    for r in shown {
        let svc = field(r, "service");
        match groups.iter_mut().find(|g| g.0 == svc) {
            Some(g) => g.1.push(r),
            None => groups.push((svc, vec![r])),
        }
    }
    let worst = |g: &Vec<&Value>| {
        g.iter()
            .map(|r| match field(r, "outcome").as_str() {
                "fail" => 0,
                "warn" => 1,
                "pass" => 2,
                _ => 3,
            })
            .min()
            .unwrap_or(3)
    };
    groups.sort_by_key(|g| worst(&g.1));
    let w = inner.width as usize;
    let mut lines: Vec<Line> = Vec::new();
    for (svc, rs) in &groups {
        let bad = rs.iter().filter(|r| matches!(field(r, "outcome").as_str(), "fail" | "warn")).count();
        let r0 = match worst(rs) {
            0 => Role::Fail,
            1 => Role::Warn,
            2 => Role::Ok,
            _ => Role::Muted,
        };
        lines.push(Line::from(vec![
            s(format!("{} ", glyph(r0)), theme::role(r0)),
            sb(svc.clone(), th.fg),
            muted(format!("  {} checks{}", rs.len(), if bad > 0 { format!(", {bad} to look at") } else { String::new() })),
        ]));
        for r in rs {
            let o = field(r, "outcome");
            let role = outcome_role(&o);
            let check = field(r, "check");
            let detail = field(r, "detail");
            let cw = (w / 3).clamp(16, 40);
            lines.push(Line::from(vec![
                s("   ", th.fg),
                s(format!("{} ", glyph(role)), theme::role(role)),
                s(util::pad(&check, cw), if role == Role::Muted { th.dim } else { th.fg }),
                s(util::trunc(&detail, w.saturating_sub(cw + 6)), match role {
                    Role::Fail => th.fail,
                    Role::Warn => th.warn,
                    _ => th.muted,
                }),
            ]));
        }
    }
    // ↑/↓ scroll the list; it never scrolls past its end.
    let off = app.sel(k).min(lines.len().saturating_sub(inner.height as usize));
    app.set_sel(k, off);
    f.render_widget(Paragraph::new(lines).scroll((off as u16, 0)), inner);
}

/// Days left in "41 days left, until 2026-12-13"; negative when EXPIRED.
fn days_left(detail: &str) -> Option<i64> {
    if let Some(i) = detail.find(" days left") {
        let head = &detail[..i];
        let n = head.rsplit(|c: char| !c.is_ascii_digit()).next()?;
        return n.parse().ok();
    }
    if detail.starts_with("EXPIRED") {
        let n: String = detail.chars().skip_while(|c| !c.is_ascii_digit()).take_while(|c| c.is_ascii_digit()).collect();
        return n.parse::<i64>().ok().map(|d| -d);
    }
    None
}

fn secrets_panel(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    // Secrets are the same file on every machine; the first machine that
    // answered says it, and the tailscale key is each machine's own.
    let mut items: Vec<(String, String, Option<i64>, usize)> = Vec::new();
    for (i, _) in st.hosts.iter().enumerate() {
        for r in rows(st, i) {
            if field(&r, "service") != "secret" {
                continue;
            }
            let check = field(&r, "check");
            let tail = check.contains("tailscale");
            if !tail && items.iter().any(|x| x.0 == check) {
                continue;
            }
            let name = if tail { format!("{} ({})", check, st.name(i)) } else { check };
            let detail = field(&r, "detail");
            items.push((name, detail.clone(), days_left(&detail), i));
        }
    }
    // Counting down first (soonest on top), then the ones nobody wrote a
    // date for, then one line for every secret that never expires.
    let mut dated: Vec<&(String, String, Option<i64>, usize)> = items.iter().filter(|x| x.2.is_some()).collect();
    dated.sort_by_key(|x| x.2);
    let unknown: Vec<&(String, String, Option<i64>, usize)> = items.iter().filter(|x| x.2.is_none() && x.1.contains("unknown")).collect();
    let never = items.iter().filter(|x| x.2.is_none() && (x.1.contains("never") || x.1.contains("disabled"))).count();
    let k = st.hosts.len() + 1;
    let block = frame(app, k, "Secrets", vec![muted("days until each one expires ")]);
    let inner = block.inner(area);
    f.render_widget(block, area);
    if items.is_empty() {
        empty(f, inner, "No expiry dates yet — they come with the health checks.");
        return;
    }
    let w = inner.width as usize;
    let nw = (w / 2).clamp(12, 28);
    let bw = w.saturating_sub(nw + 10).max(4);
    let mut lines: Vec<Line> = Vec::new();
    for (name, _, days, _) in &dated {
        let d = days.unwrap_or(0);
        let c = if d < 14 { th.fail } else if d < 45 { th.warn } else { th.ok };
        let fr = (d as f64 / 365.0).clamp(0.0, 1.0);
        let mut l = vec![s(util::pad(name, nw), th.fg), s(" ", th.fg)];
        l.extend(line_bar(fr, bw, c));
        l.push(sb(if d < 0 { " gone".to_string() } else { format!(" {:>4}d", d) }, c));
        lines.push(Line::from(l));
    }
    if !unknown.is_empty() {
        lines.push(Line::from(""));
        lines.push(Line::from(vec![s("! ", th.warn), dim(format!("{} with no expiry written down — worth finding out:", unknown.len()))]));
        for (name, _, _, _) in &unknown {
            lines.push(Line::from(vec![s("  ", th.fg), s(util::trunc(name, w.saturating_sub(2)), th.warn)]));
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
