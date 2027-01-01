// ui — drawing. One frame is: the header (title, tabs, who is connected,
// the clock), a line of the newest things that happened, the tab itself,
// and the keys that work right now. Help (?) and detail windows draw over
// the top.
//
// Every tab is made of panels. One has the focus (Alt+h / Alt+l move it,
// a click gives it), and Enter makes it fill the screen until Esc; each
// tab draws only the focused panel then, as large as it goes.

pub mod commands;
pub mod files;
pub mod health;
pub mod help;
pub mod history;
pub mod machines;
pub mod network;
pub mod overview;
pub mod scheme;
pub mod security;
pub mod sync;
pub mod theme;
pub mod widgets;

use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, BorderType, Borders, Clear, Paragraph, Wrap};

use crate::actions::Risk;
use crate::app::{App, Tab};
use crate::state::{Role, State};
use crate::ui::theme::t;
use crate::ui::widgets::*;
use crate::util;

/// Each tab's panels, in the order the focus goes through them.
pub fn panels(tab: Tab, st: &State) -> Vec<String> {
    let hosts = || st.hosts.iter().map(|h| h.dev.name.clone());
    let named = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    match tab {
        Tab::Overview => hosts().chain(named(&["Needs attention", "Last hour", "Moving now"])).collect(),
        Tab::Network => named(&network::NAMES),
        Tab::Machines => named(&machines::NAMES),
        Tab::Health => hosts().chain(named(&["Checks", "Secrets"])).collect(),
        Tab::Security => named(&security::NAMES),
        Tab::Sync => named(&["Sync scheme", "Sync pairs", "Backups", "Syncthing"]),
        Tab::Files => named(&files::NAMES),
        Tab::History => named(&["The last 24 hours", "Timeline"]),
        Tab::Commands => named(&commands::NAMES),
    }
}

/// The panel a tab starts with the focus on: the one ↑/↓ most often go to.
pub fn default_focus(tab: Tab, hosts: usize) -> usize {
    match tab {
        Tab::Overview | Tab::Health => hosts,
        Tab::Machines => machines::PROCS,
        Tab::Security | Tab::History => 1,
        _ => 0,
    }
}

/// Note where panel `k` is drawn, for the mouse, and hand the area back.
pub fn place(app: &mut App, k: usize, r: Rect) -> Rect {
    app.panel_rects.push((r, k));
    r
}

/// A panel's frame: its name (and what follows it), the focus color when
/// it has the focus, and at its bottom right how to make it fill the
/// screen, or go back.
pub fn frame<'a>(app: &App, k: usize, name: &str, extra: Vec<Span<'a>>) -> Block<'a> {
    let th = t();
    let focused = app.focus == k;
    let mut spans = vec![s(format!(" {name} "), if focused { th.accent2 } else { th.fg })];
    spans.extend(extra);
    let mut b = panel_spans(spans, focused);
    if focused {
        // Enter runs a command on the Commands tab's list: a click fills the screen.
        let typing = app.tab == Tab::Commands && k == commands::LIST;
        let hint = if app.zoom { " esc: back " } else if typing { " click: full screen " } else { " enter: full screen " };
        b = b.title_bottom(Line::from(muted(hint)).right_aligned());
    }
    b
}

pub fn draw(f: &mut Frame, app: &mut App, st: &mut State) {
    theme::refresh();
    let area = f.area();
    app.panel_rects.clear();
    if area.width < 60 || area.height < 16 {
        let p = Paragraph::new(vec![
            Line::from(sb("matrix monitor", t().ok)),
            Line::from(dim(format!("needs at least 60×16 — this is {}×{}", area.width, area.height))),
        ]);
        f.render_widget(p, area);
        return;
    }
    let n = panels(app.tab, st).len().max(1);
    app.focus = app.focus.min(n - 1);
    // Full screen: the events line makes room too.
    let ticker = app.ticker && area.height >= 24 && !app.zoom;
    let [head, tick, body, foot] = Layout::vertical([
        Constraint::Length(1),
        Constraint::Length(if ticker { 1 } else { 0 }),
        Constraint::Min(0),
        Constraint::Length(1),
    ])
    .areas(area);

    header(f, head, app, st);
    if ticker {
        ticker_line(f, tick, app, st);
    }
    match app.tab {
        Tab::Overview => overview::draw(f, body, app, st),
        Tab::Network => network::draw(f, body, app, st),
        Tab::Machines => machines::draw(f, body, app, st),
        Tab::Health => health::draw(f, body, app, st),
        Tab::Security => security::draw(f, body, app, st),
        Tab::Sync => sync::draw(f, body, app, st),
        Tab::Files => files::draw(f, body, app, st),
        Tab::History => history::draw(f, body, app, st),
        Tab::Commands => commands::draw(f, body, app, st),
    }
    footer(f, foot, app, st);

    if let Some(d) = &app.detail {
        detail_window(f, area, d);
    }
    if let Some(ask) = &app.confirm {
        confirm_window(f, area, ask, st);
    }
    if let Some(ask) = &app.run_ask {
        run_window(f, area, ask, st);
    }
    if app.help {
        help::draw(f, area, app);
    }
}

fn header(f: &mut Frame, area: Rect, app: &mut App, st: &State) {
    let th = t();
    let mut spans: Vec<Span> = Vec::new();
    // The name, with a light running through it.
    let title = " MATRIX ";
    let n = title.chars().count() as f64;
    for (k, c) in title.chars().enumerate() {
        let wave = (((app.frame as f64 * 0.25) - k as f64) / n * std::f64::consts::TAU).sin() * 0.5 + 0.5;
        let col = theme::mix(th.ok, th.ok2, wave);
        spans.push(Span::styled(c.to_string(), Style::new().fg(th.surface).bg(col).add_modifier(Modifier::BOLD)));
    }
    let start = area.x + 8;

    // The tabs: every name when they fit, else short names, else numbers;
    // the tab on screen is always named in full.
    let label = |k: usize, tab: Tab, len: usize| -> String {
        if tab == app.tab {
            format!(" {} {} ", k + 1, tab.title())
        } else if len == 0 {
            format!(" {} ", k + 1)
        } else {
            format!(" {} {} ", k + 1, util::trunc(tab.title(), len).trim_end_matches('…'))
        }
    };
    let widths = |len: usize| -> u16 { Tab::ALL.iter().enumerate().map(|(k, t)| util::width(&label(k, *t, len)) as u16 + 1).sum() };
    let room = area.width.saturating_sub(8 + 9 + 12);
    let (len, monitor) = if widths(20) <= room {
        (20, true)
    } else if widths(20) <= room + 9 {
        (20, false)
    } else if widths(4) <= room + 9 {
        (4, false)
    } else {
        (0, false)
    };
    if monitor {
        spans.push(sb(" monitor ", th.ok));
    }
    app.tab_rects.clear();
    let mut x = start + if monitor { 9 } else { 0 };
    for (k, tab) in Tab::ALL.iter().enumerate() {
        let on = *tab == app.tab;
        let text = label(k, *tab, len);
        let w = util::width(&text) as u16;
        app.tab_rects.push((Rect { x, y: area.y, width: w, height: 1 }, *tab));
        x += w + 1;
        if on {
            spans.push(Span::styled(text, Style::new().fg(th.surface).bg(th.accent).add_modifier(Modifier::BOLD)));
        } else {
            spans.push(Span::styled(text, Style::new().fg(th.dim)));
        }
        spans.push(Span::raw(" "));
    }
    f.render_widget(Paragraph::new(Line::from(spans)), area);

    // Right: every machine as a dot (with its name when there is room),
    // and the clock — never over the tabs.
    let used = x.saturating_sub(area.x);
    let mut badges: Vec<Span> = Vec::new();
    if app.paused {
        badges.push(Span::styled(" PAUSED ", Style::new().fg(th.surface).bg(th.warn).add_modifier(Modifier::BOLD)));
        badges.push(Span::raw(" "));
    }
    if app.mode == crate::hub::Mode::Demo {
        badges.push(Span::styled(" DEMO ", Style::new().fg(th.surface).bg(th.magenta).add_modifier(Modifier::BOLD)));
        badges.push(Span::raw(" "));
    }
    let dots = |names: bool| -> Vec<Span> {
        let mut v = Vec::new();
        for (i, h) in st.hosts.iter().enumerate() {
            let c = if h.full() {
                pulse(app.frame + i as u64 * 7, th.ok)
            } else if h.online() {
                pulse(app.frame + i as u64 * 7, th.info)
            } else if matches!(h.link, crate::hub::LinkState::Connecting) {
                th.warn
            } else {
                th.fail
            };
            v.push(s("●", c));
            v.push(if names { s(format!("{} ", short(&h.dev.name)), theme::host(i)) } else { s(" ", th.fg) });
        }
        v
    };
    let clock = vec![sb(util::clock(util::now()), th.fg), Span::raw(" ")];
    let width_of = |v: &Vec<Span>| v.iter().map(|s| util::width(&s.content) as u16).sum::<u16>();
    let mut choices: Vec<Vec<Span>> = Vec::new();
    for names in [true, false] {
        let mut v = badges.clone();
        v.extend(dots(names));
        v.extend(clock.clone());
        choices.push(v);
    }
    choices.push(clock.clone());
    if let Some(right) = choices.into_iter().find(|v| used + width_of(v) < area.width) {
        let w = width_of(&right);
        let r = Rect { x: area.x + area.width - w, y: area.y, width: w, height: 1 };
        f.render_widget(Paragraph::new(Line::from(right)), r);
    }
}

/// nebuchadnezzar -> nebuchad…: names in the header stay short.
pub fn short(name: &str) -> String {
    util::trunc(name, 10)
}

fn ticker_line(f: &mut Frame, area: Rect, app: &App, st: &State) {
    let th = t();
    let mut spans: Vec<Span> = vec![s(" ", th.fg)];
    let mut used = 1usize;
    for (k, item) in st.feed.iter().enumerate() {
        let text = format!("{} {}", item.icon, item.text);
        let base = if k == 0 { th.fg } else { th.dim };
        let w = util::width(&text) + 4;
        if used + w > area.width as usize {
            if k == 0 {
                spans.push(glow(util::trunc(&text, area.width as usize - used - 1), item.at, 6.0, theme::role(item.role), base));
            }
            break;
        }
        spans.push(s("▌", theme::host(item.host)));
        spans.push(glow(text, item.at, 6.0, theme::role(item.role), base));
        spans.push(s("   ", th.fg));
        used += w;
    }
    if st.feed.is_empty() {
        let waiting = st.hosts.iter().any(|h| !h.online());
        spans.push(muted(if waiting { format!("{} connecting to every machine…", spinner(app.frame)) } else { "nothing new yet — events appear here as they happen".into() }));
    }
    f.render_widget(Paragraph::new(Line::from(spans)).style(Style::new().bg(th.surface)), area);
}

fn footer(f: &mut Frame, area: Rect, app: &App, st: &State) {
    let th = t();
    let mut spans: Vec<Span> = Vec::new();
    if app.hist.typing || app.procs.typing {
        spans.extend(key("enter", "keep the search"));
        spans.extend(key("esc", "clear it"));
    } else if app.tab == Tab::Commands && app.focus == commands::LIST {
        // What is typed searches here: q and ? are letters.
        for (k, w) in [("type", "search"), ("↑↓", "pick"), ("enter", "run"), ("esc", "clear"), ("ctrl+r", "ask again"), ("alt+l", "ran"), ("alt+j/k", "tab"), ("f1", "help"), ("ctrl+c", "quit")] {
            spans.extend(key(k, w));
        }
    } else {
        let mut keys: Vec<(&str, &str)> = vec![("alt+h/l", "panel"), ("alt+j/k", "tab")];
        keys.push(if app.zoom { ("esc", "back") } else { ("enter", "full screen") });
        let more: Vec<(&str, &str)> = match app.tab {
            Tab::Overview => vec![("←→", "machine"), ("o", "open it")],
            Tab::Network => vec![("↑↓", "scroll"), ("H", "one machine"), ("a", "local ports")],
            Tab::Machines => vec![("←→", "machine"), ("c/m", "sort"), ("/", "search"), ("i", "details"), ("x", "kill")],
            Tab::Health => vec![("←→", "machine"), ("f", "problems only"), ("r", "check again")],
            Tab::Security => vec![("←→", "machine"), ("↑↓", "scroll"), ("r", "check again")],
            Tab::Sync => vec![("↑↓", "select"), ("i", "details"), ("r", "refresh")],
            Tab::Files => vec![("↑↓", "scroll"), ("H", "one machine")],
            Tab::History => vec![("i", "details"), ("/", "search"), ("f", "kind"), ("e", "errors"), ("H", "machine")],
            Tab::Commands => vec![("↑↓", "select"), ("i", "everything it said"), ("alt+h", "the list")],
        };
        keys.extend(more);
        for (k, w) in keys {
            spans.extend(key(k, w));
        }
        spans.extend(key("?", "help"));
        spans.extend(key("q", "quit"));
    }
    let used: usize = spans.iter().map(|s| util::width(&s.content)).sum();
    f.render_widget(Paragraph::new(Line::from(spans)), area);

    let right: Line = if let Some((_, msg)) = &app.flash {
        Line::from(vec![sb(format!("{msg} "), th.accent2)])
    } else {
        let n = st.events.len();
        let online = st.hosts.iter().filter(|h| h.online()).count();
        Line::from(vec![dim(format!("{online}/{} connected · {} events ", st.hosts.len(), n))])
    };
    let w = right.width() as u16;
    if (w as usize) + used < area.width as usize || app.flash.is_some() {
        let w = w.min(area.width);
        f.render_widget(Paragraph::new(right).style(Style::new().bg(t().surface)), Rect { x: area.x + area.width - w, y: area.y, width: w, height: 1 });
    }
}

/// A window over the middle of the screen.
pub fn popup(area: Rect, w_pct: u16, h_pct: u16) -> Rect {
    let w = (area.width * w_pct / 100).max(40).min(area.width);
    let h = (area.height * h_pct / 100).max(10).min(area.height);
    Rect { x: area.x + (area.width - w) / 2, y: area.y + (area.height - h) / 2, width: w, height: h }
}

fn detail_window(f: &mut Frame, area: Rect, d: &crate::app::Detail) {
    let th = t();
    let r = popup(area, 80, 80);
    f.render_widget(Clear, r);
    let block = Block::new()
        .borders(Borders::ALL)
        .border_type(BorderType::Rounded)
        .border_style(Style::new().fg(th.accent))
        .title(Line::from(sb(format!(" {} ", d.title), th.accent2)))
        .title_bottom(Line::from(vec![dim(" ↑↓ scroll · "), sb("c", th.accent2), dim(" copy · any other key closes ")]).right_aligned())
        .style(Style::new().bg(th.surface));
    let p = Paragraph::new(d.lines.clone()).block(block.padding(ratatui::widgets::Padding::horizontal(1))).wrap(Wrap { trim: false }).scroll((d.scroll, 0));
    f.render_widget(p, r);
}

/// x on a process: stop it? Nothing is sent before a yes.
fn confirm_window(f: &mut Frame, area: Rect, ask: &crate::app::KillAsk, st: &State) {
    let th = t();
    let w = 62.min(area.width);
    let r = Rect { x: area.x + (area.width - w) / 2, y: area.y + area.height.saturating_sub(9) / 2, width: w, height: 9.min(area.height) };
    f.render_widget(Clear, r);
    let block = Block::new()
        .borders(Borders::ALL)
        .border_type(BorderType::Rounded)
        .border_style(Style::new().fg(th.warn))
        .title(Line::from(sb(" Stop a process ", th.warn)))
        .padding(ratatui::widgets::Padding::horizontal(1))
        .style(Style::new().bg(th.surface));
    let k = |key: &str, what: &str| Line::from(vec![sb(format!("{key:<8}"), th.accent2), s(what.to_string(), th.fg)]);
    let lines = vec![
        Line::from(vec![s("Stop ", th.fg), sb(ask.name.clone(), th.fg), s(format!(" (pid {}, {}) on ", ask.pid, ask.user), th.fg), sb(st.name(ask.host).to_string(), theme::host(ask.host)), s("?", th.fg)]),
        Line::from(""),
        k("y", "ask it to stop (TERM): it can save and close"),
        k("f", "force it (KILL): it ends at once, unsaved work is lost"),
        k("other", "leave it running"),
    ];
    f.render_widget(Paragraph::new(lines).block(block).wrap(Wrap { trim: true }), r);
}

/// Enter on a command that asks first: run it? Nothing is sent before a yes.
fn run_window(f: &mut Frame, area: Rect, ask: &crate::app::RunAsk, st: &State) {
    let th = t();
    let w = 68.min(area.width);
    let h = 12.min(area.height);
    let r = Rect { x: area.x + (area.width - w) / 2, y: area.y + area.height.saturating_sub(h) / 2, width: w, height: h };
    f.render_widget(Clear, r);
    let block = Block::new()
        .borders(Borders::ALL)
        .border_type(BorderType::Rounded)
        .border_style(Style::new().fg(th.warn))
        .title(Line::from(sb(" Run it? ", th.warn)))
        .padding(ratatui::widgets::Padding::horizontal(1))
        .style(Style::new().bg(th.surface));
    let why = match ask.row.risk {
        Risk::Cut => "It can cut the machine off: the monitor may lose it until its network is back.",
        Risk::Power => "The machine goes down, restarts or sleeps: nothing reaches it until it is back.",
        _ => "A key press does not take it back.",
    };
    let k = |key: &str, what: &str| Line::from(vec![sb(format!("{key:<8}"), th.accent2), s(what.to_string(), th.fg)]);
    let lines = vec![
        Line::from(vec![sb(ask.row.title.clone(), th.fg), s(" on ", th.fg), sb(st.name(ask.host).to_string(), theme::host(ask.host)), s("?", th.fg)]),
        Line::from(dim(ask.row.info.clone())),
        Line::from(s(why, th.warn)),
        Line::from(""),
        k("y", "run it"),
        k("other", "leave it as it is"),
    ];
    f.render_widget(Paragraph::new(lines).block(block).wrap(Wrap { trim: true }), r);
}

/// A centered note in an empty panel: what would be here, in words.
pub fn empty(f: &mut Frame, area: Rect, text: &str) {
    if area.height == 0 {
        return;
    }
    let y = area.y + area.height.saturating_sub(1) / 2;
    let p = Paragraph::new(Line::from(muted(text.to_string())).centered()).wrap(Wrap { trim: true });
    f.render_widget(p, Rect { x: area.x, y, width: area.width, height: area.height - (y - area.y) });
}

/// The role of an outcome word from `matrix health`.
pub fn outcome_role(o: &str) -> Role {
    match o {
        "pass" => Role::Ok,
        "warn" => Role::Warn,
        "fail" => Role::Fail,
        _ => Role::Muted,
    }
}

/// The machines a row has room for, each at least `min` wide: all of them
/// when they fit, else the page the picked one is on.
pub fn fit(n: usize, picked: usize, width: usize, min: usize) -> std::ops::Range<usize> {
    if n == 0 {
        return 0..0;
    }
    let room = (width / min.max(1)).clamp(1, n);
    let first = (picked.min(n - 1) / room * room).min(n - room);
    first..first + room
}

/// Which machines are on screen when not all of them fit, and which of the
/// others have a problem. Empty when all of them fit.
pub fn fit_note<'a>(st: &State, shown: &std::ops::Range<usize>, bad: &dyn Fn(usize) -> bool) -> Vec<Span<'a>> {
    let n = st.hosts.len();
    if shown.len() >= n {
        return Vec::new();
    }
    let mut out = vec![muted(format!("machines {}–{} of {n} · ←→ shows the others ", shown.start + 1, shown.end))];
    let hidden: Vec<usize> = (0..n).filter(|i| !shown.contains(i) && bad(*i)).collect();
    if !hidden.is_empty() {
        out.push(s("· problems on ", t().fail));
        out.extend(hidden.into_iter().map(|i| s(format!("{} ", short(st.name(i))), theme::host(i))));
    }
    out
}

/// Clamp a selection to a list and work out the scroll that keeps it in
/// view: (selected, first visible row).
pub fn window(sel: usize, len: usize, rows: usize) -> (usize, usize) {
    if len == 0 {
        return (0, 0);
    }
    let sel = sel.min(len - 1);
    let rows = rows.max(1);
    let first = if sel >= rows { sel + 1 - rows } else { 0 };
    (sel, first)
}
