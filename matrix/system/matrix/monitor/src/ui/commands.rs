// commands — the Commands tab: every command every machine can run, in one
// list found by typing (a fuzzy search over its name, its machine, its group
// and the words it goes by), run with Enter.
//
// Each machine says which commands it has and where each switch is now
// (actions.rs). A command that would change nothing is dimmed; one that can
// cut the machine off or take it down is marked ! and asks first. The box
// beside the list says what the selected one does and exactly what it runs
// there, as whom; Ran lists what ran and what came back (i: all of it).

use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Paragraph, Wrap};

use crate::actions::{self, Risk, Row};
use crate::app::{App, Detail};
use crate::hub::LinkState;
use crate::state::State;
use crate::ui::theme::{self, t};
use crate::ui::widgets::*;
use crate::ui::{empty, frame, place, window};
use crate::util;

pub const NAMES: [&str; 2] = ["Commands", "Ran"];
pub const LIST: usize = 0;
pub const RAN: usize = 1;

/// What the screen adds after a machine's "Get location": ask where it is,
/// then open the place on a map here.
pub const OPEN_LOCATION: &str = "location-open";

/// A command in the list: its machine, what the machine said of it, and the
/// letters of its name the search found.
pub struct Shown {
    pub host: usize,
    pub row: Row,
    pub marks: Vec<usize>,
}

/// Every connected machine's commands, machine by machine, each in its own
/// order.
pub fn all(st: &State) -> Vec<(usize, Row)> {
    let mut out = Vec::new();
    for (i, h) in st.hosts.iter().enumerate() {
        let Some(data) = h.actions.data.as_ref().filter(|_| h.full()) else { continue };
        for row in actions::rows(data) {
            let open = (row.id == "location").then(|| Row {
                id: OPEN_LOCATION.into(),
                title: "Open location".into(),
                group: row.group.clone(),
                words: "map where show find".into(),
                info: "Asks where it is, then opens the place on a map here (OpenStreetMap, in the browser).".into(),
                how: row.how.clone(),
                runs_as: row.runs_as.clone(),
                ..Row::default()
            });
            out.push((i, row));
            if let Some(o) = open {
                out.push((i, o));
            }
        }
    }
    out
}

/// The commands the search finds, the best first; with nothing searched,
/// machine by machine, each in its groups' order.
pub fn shown(app: &App, st: &State) -> Vec<Shown> {
    let q = app.query.trim().to_lowercase();
    let mut found: Vec<(i64, usize, Shown)> = Vec::new();
    for (k, (host, row)) in all(st).into_iter().enumerate() {
        let rest = format!("{} {} {}", st.name(host), row.group, row.words);
        let Some((score, marks)) = fuzzy(&q, &row.title, &rest) else { continue };
        found.push((score, k, Shown { host, row, marks }));
    }
    found.sort_by(|a, b| {
        b.0.cmp(&a.0)
            .then(a.2.host.cmp(&b.2.host))
            .then(actions::group_rank(&a.2.row.group).cmp(&actions::group_rank(&b.2.row.group)))
            .then(a.1.cmp(&b.1))
    });
    found.into_iter().map(|(_, _, s)| s).collect()
}

/// How well a search finds a command: every word of it must be in the
/// command's name (its letters in order, apart if need be), its machine,
/// its group or its other words. Higher is better; the marks are the letters
/// of the name it found, to light them up. Nothing searched finds all.
pub fn fuzzy(query: &str, title: &str, rest: &str) -> Option<(i64, Vec<usize>)> {
    let title: Vec<char> = title.to_lowercase().chars().collect();
    let rest: Vec<char> = rest.to_lowercase().chars().collect();
    let mut score = 0;
    let mut marks = Vec::new();
    for word in query.split_whitespace() {
        let w: Vec<char> = word.to_lowercase().chars().collect();
        let in_rest = find(&w, &rest).map(|(s, _)| s);
        match (find(&w, &title), in_rest) {
            // The name counts double: it is what a person reads.
            (Some((s, m)), r) if s * 2 >= r.unwrap_or(0) => {
                score += s * 2;
                marks.extend(m);
            }
            (_, Some(s)) => score += s,
            _ => return None,
        }
    }
    marks.sort_unstable();
    marks.dedup();
    Some((score, marks))
}

/// One word in a text: as it is (best at the start of a word), its letters
/// with what is between them left out ("wifi" in "wi-fi"), or its letters in
/// order anywhere (fewer gaps and more word starts score higher).
fn find(w: &[char], hay: &[char]) -> Option<(i64, Vec<usize>)> {
    if w.is_empty() {
        return Some((0, Vec::new()));
    }
    let start = |i: usize| i == 0 || !hay[i - 1].is_alphanumeric();
    let mut best: Option<(i64, Vec<usize>)> = None;
    for i in 0..hay.len().saturating_sub(w.len() - 1) {
        if hay[i..i + w.len()] == *w {
            let s = if start(i) { 100 } else { 70 } + if i == 0 { 20 } else { 0 } - (i as i64).min(20);
            if best.as_ref().is_none_or(|b| s > b.0) {
                best = Some((s, (i..i + w.len()).collect()));
            }
        }
    }
    if best.is_some() {
        return best;
    }
    let letters: Vec<(usize, char)> = hay.iter().copied().enumerate().filter(|(_, c)| c.is_alphanumeric()).collect();
    let wl: Vec<char> = w.iter().copied().filter(|c| c.is_alphanumeric()).collect();
    if !wl.is_empty() {
        for i in 0..letters.len().saturating_sub(wl.len() - 1) {
            if letters[i..i + wl.len()].iter().map(|(_, c)| *c).eq(wl.iter().copied()) {
                let at = letters[i].0;
                let s = if start(at) { 80 } else { 50 } - (at as i64).min(20);
                return Some((s, letters[i..i + wl.len()].iter().map(|(p, _)| *p).collect()));
            }
        }
    }
    let mut marks = Vec::new();
    for (i, c) in hay.iter().enumerate() {
        if marks.len() < w.len() && *c == w[marks.len()] {
            marks.push(i);
        }
    }
    if marks.len() < w.len() {
        return None;
    }
    let gaps = marks.windows(2).filter(|p| p[1] != p[0] + 1).count() as i64;
    let starts = marks.iter().filter(|&&i| start(i)).count() as i64;
    Some(((30 + starts * 5 - gaps * 4).max(5), marks))
}

pub fn draw(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let rows = shown(app, st);
    let pick = app.sel(LIST).min(rows.len().saturating_sub(1));
    if app.zoom {
        if app.focus == LIST {
            list(f, area, app, st, &rows);
        } else {
            ran(f, area, app, st);
        }
        return;
    }
    let (list_area, about_area, ran_area) = if area.width >= 110 {
        let [left, right] = Layout::horizontal([Constraint::Percentage(60), Constraint::Percentage(40)]).areas(area);
        let [top, bottom] = Layout::vertical([Constraint::Percentage(55), Constraint::Min(5)]).areas(right);
        (left, top, bottom)
    } else {
        let [top, mid, bottom] = Layout::vertical([Constraint::Min(6), Constraint::Length(8), Constraint::Length(6)]).areas(area);
        (top, mid, bottom)
    };
    list(f, place(app, LIST, list_area), app, st, &rows);
    about(f, about_area, st, rows.get(pick));
    ran(f, place(app, RAN, ran_area), app, st);
}

/// Why a machine has no commands in the list, if it has none.
fn notes(st: &State) -> Vec<(usize, String)> {
    let mut out = Vec::new();
    for (i, h) in st.hosts.iter().enumerate() {
        let d = &h.actions;
        let note = match &h.link {
            LinkState::Connecting => "connecting…".to_string(),
            LinkState::Lost(why) => format!("cannot be reached: {why}"),
            _ if !h.full() && h.android() => "is connected without its Android agent: no commands".to_string(),
            _ if !h.full() => "has the basic agent, which runs no commands: rebuild it".to_string(),
            _ if d.data.is_some() => continue,
            _ if d.pending() => "is saying what it can do…".to_string(),
            _ if d.err.contains("does not know") => "has an agent older than this screen: rebuild it for its commands".to_string(),
            _ if !d.err.is_empty() => format!("said no commands: {}", d.err),
            _ => "is asked what it can do…".to_string(),
        };
        out.push((i, note));
    }
    out
}

fn list(f: &mut Frame, area: Rect, app: &mut App, st: &State, rows: &[Shown]) {
    let th = t();
    let total = all(st).len();
    let typing = app.focus == LIST;
    let mut extra = vec![s("› ", th.accent2), sb(app.query.clone(), th.fg)];
    if typing && app.frame % 10 < 5 {
        extra.push(s("▌", th.accent2));
    }
    extra.push(muted(format!("  {} of {} ", rows.len(), total)));
    let hint = if typing { " type to search · enter: run " } else { " alt+h: back to the list " };
    let block = frame(app, LIST, NAMES[LIST], extra).title(right_title(vec![muted(hint)]));
    let inner = block.inner(area);
    f.render_widget(block, area);
    let notes = notes(st);
    if total == 0 {
        let text = match notes.first() {
            Some((i, n)) => format!("{} {n}", st.name(*i)),
            None => "asking every machine what it can do…".into(),
        };
        empty(f, inner, &text);
        return;
    }
    if rows.is_empty() {
        empty(f, inner, &format!("No command matches \"{}\" (Esc clears the search).", app.query));
        return;
    }
    let w = inner.width as usize;
    let host_w = st.hosts.iter().map(|h| util::width(&h.dev.name)).max().unwrap_or(8).clamp(6, 16) + 2;
    let group_w = if w >= 72 { 11 } else { 0 };
    let now_w = 13;
    let title_w = w.saturating_sub(2 + host_w + group_w + now_w).max(8);
    // The machines with no commands, under the list, when there is room.
    let height = inner.height as usize;
    let note_lines = if height > rows.len() + 2 { notes.len().min(height - rows.len() - 2) } else { 0 };
    let room = height.saturating_sub(1 + note_lines);
    let (sel, first) = window(app.sel(LIST), rows.len(), room);
    app.set_sel(LIST, sel);
    let group_head = if group_w > 0 { util::pad("group", group_w) } else { String::new() };
    let mut lines = vec![Line::from(muted(format!("  {}{}{group_head}now", util::pad("machine", host_w), util::pad("command", title_w))))];
    for (k, r) in rows.iter().enumerate().skip(first).take(room) {
        lines.push(selected(row_line(app, st, r, host_w, title_w, group_w), typing && k == sel));
    }
    for (i, note) in notes.iter().take(note_lines) {
        lines.push(Line::from(vec![s("  ", th.fg), host_tag(*i, st.name(*i), host_w), muted(note.clone())]));
    }
    f.render_widget(Paragraph::new(lines), inner);
}

fn row_line<'a>(app: &App, st: &State, r: &Shown, host_w: usize, title_w: usize, group_w: usize) -> Line<'a> {
    let th = t();
    let running = app.ran.iter().any(|e| e.ok.is_none() && e.host == r.host && e.title == r.row.title);
    let already = r.row.already();
    let mark = if running {
        s(format!("{} ", spinner(app.frame)), th.accent2)
    } else if r.row.risk != Risk::None {
        s("! ", th.warn)
    } else {
        s("  ", th.fg)
    };
    let mut spans = vec![mark, host_tag(r.host, st.name(r.host), host_w)];
    // The name, the letters the search found lit up.
    let plain = Style::new().fg(if already { th.dim } else { th.fg });
    let lit = Style::new().fg(th.accent2).add_modifier(Modifier::BOLD);
    let title = util::trunc(&r.row.title, title_w.saturating_sub(1));
    let mut run = String::new();
    let mut run_lit = false;
    for (k, ch) in title.chars().enumerate() {
        let on = r.marks.contains(&k);
        if on != run_lit && !run.is_empty() {
            spans.push(Span::styled(std::mem::take(&mut run), if run_lit { lit } else { plain }));
        }
        run_lit = on;
        run.push(ch);
    }
    if !run.is_empty() {
        spans.push(Span::styled(run, if run_lit { lit } else { plain }));
    }
    spans.push(s(" ".repeat(title_w.saturating_sub(util::width(&title))), th.fg));
    if group_w > 0 {
        spans.push(dim(util::pad(&r.row.group, group_w)));
    }
    if !r.row.now.is_empty() {
        spans.push(s(r.row.now.clone(), now_color(&r.row.now)));
        if already {
            spans.push(muted(" · already"));
        }
    }
    Line::from(spans)
}

fn now_color(now: &str) -> ratatui::style::Color {
    let th = t();
    match now {
        "on" => th.ok,
        "off" => th.muted,
        _ => th.info,
    }
}

/// What the selected command does, where its switch is, and what it runs.
fn about(f: &mut Frame, area: Rect, st: &State, pick: Option<&Shown>) {
    let th = t();
    let title = match pick {
        Some(p) => vec![sb(format!(" {} ", p.row.title), th.fg), s("on ", th.dim), sb(format!("{} ", st.name(p.host)), theme::host(p.host))],
        None => vec![s(" What it does ", th.fg)],
    };
    let block = panel_spans(title, false);
    let inner = block.inner(area);
    f.render_widget(block, area);
    let Some(p) = pick else {
        empty(f, inner, "What the selected command does, and what it runs, shows here.");
        return;
    };
    let r = &p.row;
    let key = |k: &str| dim(format!("{k:<7}"));
    let mut lines = vec![Line::from(s(r.info.clone(), th.fg)), Line::from("")];
    if !r.now.is_empty() {
        let note = if r.already() { " — already where this puts it" } else { "" };
        lines.push(Line::from(vec![key("now"), s(r.now.clone(), now_color(&r.now)), muted(note)]));
    }
    let enter = match r.risk {
        Risk::None => muted("runs it at once"),
        Risk::Ask => s("asks first", th.warn),
        Risk::Cut => s("asks first: it can cut the machine off the monitor", th.warn),
        Risk::Power => s("asks first: the machine goes down, restarts or sleeps", th.warn),
    };
    lines.push(Line::from(vec![key("enter"), enter]));
    if r.id == OPEN_LOCATION {
        lines.push(Line::from(vec![key("then"), muted("the map opens here (xdg-open)")]));
    }
    let who = if r.runs_as.is_empty() { "there:".to_string() } else { format!("there, as {}:", r.runs_as) };
    lines.push(Line::from(vec![key("runs"), muted(who)]));
    for l in r.how.lines() {
        lines.push(Line::from(s(format!("  {l}"), th.dim)));
    }
    f.render_widget(Paragraph::new(lines).wrap(Wrap { trim: false }), inner);
}

/// What ran, newest first, each with the start of what came back.
fn ran(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let running = app.ran.iter().filter(|e| e.ok.is_none()).count();
    let mut extra = vec![muted(format!("{} ", app.ran.len()))];
    if running > 0 {
        extra.push(s(format!("· {running} running "), th.accent2));
    }
    let block = frame(app, RAN, NAMES[RAN], extra);
    let inner = block.inner(area);
    f.render_widget(block, area);
    if app.ran.is_empty() {
        empty(f, inner, "Nothing ran yet: pick a command and press Enter.");
        return;
    }
    let sel = app.sel(RAN).min(app.ran.len() - 1);
    app.set_sel(RAN, sel);
    let focused = app.focus == RAN;
    let w = inner.width as usize;
    let mut lines: Vec<Line> = Vec::new();
    let mut sel_line = 0;
    for (k, e) in app.ran.iter().enumerate() {
        if k == sel {
            sel_line = lines.len();
        }
        let (g, c) = match e.ok {
            None => (spinner(app.frame), th.accent2),
            Some(true) => ("✓", th.ok),
            Some(false) => ("✗", th.fail),
        };
        let secs = if e.ok.is_some() { format!(" {:.1}s", e.secs) } else { String::new() };
        let head = Line::from(vec![muted(format!("{} ", util::clock(e.at))), s(format!("{g} "), c), sb(format!("{} ", st.name(e.host)), theme::host(e.host)), s(e.title.clone(), th.fg), muted(secs)]);
        lines.push(selected(head, focused && k == sel));
        for l in e.text.lines().take(if focused && k == sel { 6 } else { 2 }) {
            lines.push(Line::from(dim(format!("   {}", util::trunc(l, w.saturating_sub(3))))));
        }
    }
    let rows = inner.height as usize;
    let off = if sel_line >= rows { sel_line + 1 - rows } else { 0 };
    f.render_widget(Paragraph::new(lines).scroll((off as u16, 0)), inner);
}

/// i on a run: everything that came back.
pub fn ran_detail(app: &App, st: &State) -> Option<Detail> {
    let e = app.ran.get(app.sel(RAN))?;
    let th = t();
    let how = match e.ok {
        None => "is running…".to_string(),
        Some(true) => format!("worked, in {:.1}s", e.secs),
        Some(false) => format!("failed, in {:.1}s", e.secs),
    };
    let row = |k: &str, v: String| Line::from(vec![dim(format!("{k:<10}")), s(v, th.fg)]);
    let mut lines = vec![row("machine", st.name(e.host).to_string()), row("asked", util::when(e.at)), row("it", how), Line::from("")];
    lines.extend(e.text.lines().map(|l| Line::from(s(l.to_string(), th.fg))));
    Some(Detail { title: format!("{} on {}", e.title, st.name(e.host)), lines, scroll: 0 })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn best<'a>(q: &str, titles: &[&'a str]) -> Vec<&'a str> {
        let mut v: Vec<(i64, &str)> = titles.iter().filter_map(|t| fuzzy(q, t, "").map(|(s, _)| (s, *t))).collect();
        v.sort_by_key(|(s, _)| std::cmp::Reverse(*s));
        v.into_iter().map(|(_, t)| t).collect()
    }

    #[test]
    fn the_search_finds_by_name_machine_and_words() {
        // "wifi" in "Wi-Fi": the dash is left out, and the letters light up.
        let (_, marks) = fuzzy("wifi", "Wi-Fi off", "").unwrap();
        assert_eq!(marks, vec![0, 1, 3, 4]);
        assert!(fuzzy("wof", "Wi-Fi off", "").is_some(), "letters in order, apart");
        assert!(fuzzy("zzz", "Wi-Fi off", "logos Network").is_none());
        // Every word must be found: the machine narrows it down.
        assert!(fuzzy("logos wifi", "Wi-Fi off", "logos Network wifi wlan").is_some());
        assert!(fuzzy("logos wifi", "Wi-Fi off", "mjolnir Network wifi wlan").is_none());
        // Other words find it too.
        assert!(fuzzy("reboot", "Restart", "nebuchadnezzar Power reboot").is_some());
        // What starts a word comes before what is inside one.
        assert_eq!(best("light", &["Flashlight on", "Night light on"]), vec!["Night light on", "Flashlight on"]);
        assert_eq!(best("off", &["Coffee", "Caffeine off", "Wi-Fi off"]), vec!["Wi-Fi off", "Caffeine off", "Coffee"]);
        assert!(fuzzy("", "Anything", "").is_some_and(|(s, m)| s == 0 && m.is_empty()));
    }
}
