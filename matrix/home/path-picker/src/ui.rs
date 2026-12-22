// ui — draws the picker from the state in app.rs. The window is fullscreen:
//
//   ╭ Tasks ────╮╭ Files ───────────────╮╭ preview ──────────────╮
//   │▶ Open     ││❯ search              ││ what the file is      │
//   ╰───────────╯│──────────────────────││ picture / text / list │
//   ╭ Machines ─╮│ entries, or tiles    ││                       │
//   │▶ here   ● ││ with their pictures  ││ (with two lists, the  │
//   ╰───────────╯│                      ││  second list is here) │
//   ╭ Places ───╮│                      ││                       │
//   ╰───────────╯│                      ││                       │
//   ╭ Selected ─╮│                      ││                       │
//   ╰───────────╯│                      ││                       │
//   ╭ View ─────╮│                      ││                       │
//   ╰───────────╯╰ ~/folder ─── counts ─╯╰───────────────────────╯
//   ╭ Shortcuts ──────────────────────────────────────────────────╮
//   ╰─────────────────────────────────────────────────────────────╯
//   ╭ field: rename, the save name, an alias, … ──────── message ╮
//   ╰─────────────────────────────────────────────────────────────╯
//
// Narrow or short windows drop the side panels, then the shortcuts, then
// the preview, so the list always fits (a 1920x1080 screen gets it all).

use std::sync::Arc;

use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, BorderType, Clear, Paragraph, Wrap};
use unicode_width::UnicodeWidthStr;

use crate::app::{App, Grid, Level, Popup, parse_query, spinner};
use crate::devices::DevKind;
use crate::graphics::{Fit, Picture, Protocol};
use crate::keys::SHORTCUTS;
use crate::listing;
use crate::machines::Link;
use crate::preview::MediaKind;
use crate::search;
use crate::tasks::Kind;
use crate::thumbs;
use crate::util::{clock, fit, fit_start, human_size, pad_left, pad_right, rel_time, tilde};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum PicSource {
    #[default]
    None,
    Preview,
    Frame,
}

/// The pictures a frame wants on screen through the kitty protocol.
#[derive(Default)]
pub struct Shown {
    pub preview: PicSource,
    pub tiles: Vec<(Arc<Picture>, Rect)>,
}

fn block<'a>(title: &str, app: &App, focused: bool) -> Block<'a> {
    let t = &app.theme;
    Block::bordered()
        .border_type(BorderType::Rounded)
        .border_style(Style::new().fg(if focused { t.accent } else { t.border }))
        .title(Span::styled(format!(" {title} "), Style::new().fg(if focused { t.accent } else { t.fg_dim }).add_modifier(Modifier::BOLD)))
}

pub fn draw(f: &mut Frame, app: &mut App) -> Shown {
    app.frame_count += 1;
    let area = f.area();
    let tiny = area.width < 50 || area.height < 12;
    let field_h = 3;
    let show_shortcuts = app.saved.shortcuts && area.height >= 26 && area.width >= 90 && !tiny;
    let sc_rows = shortcut_rows(area.width.saturating_sub(2) as usize);
    let shortcuts_h = if show_shortcuts { (sc_rows as u16 + 2).min(area.height / 3) } else { 0 };
    let [main, shortcuts, field] =
        Layout::vertical([Constraint::Fill(1), Constraint::Length(shortcuts_h), Constraint::Length(field_h)]).areas(area);

    let show_side = area.width >= 110 && !tiny;
    let side_w = if show_side { (area.width * 18 / 100).clamp(26, 38) } else { 0 };
    let two = app.saved.two && area.width >= 80 && !tiny;
    let show_preview = !two && app.saved.preview && area.width >= 80 && !tiny;
    let rest = main.width.saturating_sub(side_w);
    // Tiles want room: the list takes more of it from the preview.
    let share = if app.saved.tiles { 58 } else { 42 };
    let list_w = if two {
        rest / 2
    } else if show_preview {
        (rest * share / 100).max(36)
    } else {
        rest
    };
    let [side, left, right] = Layout::horizontal([
        Constraint::Length(side_w),
        Constraint::Length(list_w),
        Constraint::Fill(1),
    ])
    .areas(main);

    if show_side {
        draw_side(f, app, side);
    } else {
        app.areas.tasks = Rect::default();
        app.areas.machines = Rect::default();
        app.areas.places = Rect::default();
        app.areas.selection = Rect::default();
    }
    let mut shown = Shown::default();
    // The thumbnails every list's tiles want, asked for once per frame.
    let mut jobs: Vec<thumbs::Job> = Vec::new();
    if two {
        draw_pane(f, app, 0, left, !show_side, &mut shown.tiles, &mut jobs);
        draw_pane(f, app, 1, right, !show_side, &mut shown.tiles, &mut jobs);
        app.areas.preview = Rect::default();
        app.areas.picture = None;
    } else {
        let a = app.active;
        draw_pane(f, app, a, left, !show_side, &mut shown.tiles, &mut jobs);
        app.areas.lists[1 - a] = Rect::default();
        app.areas.grids[1 - a] = None;
        shown.preview = if show_preview {
            draw_preview(f, app, right)
        } else {
            app.areas.preview = Rect::default();
            app.areas.picture = None;
            PicSource::None
        };
    }
    app.thumbs.want(jobs);
    if show_shortcuts {
        draw_shortcuts(f, app, shortcuts, sc_rows);
    }
    draw_field(f, app, field);
    if app.popup.is_some() {
        // A popup covers the pictures: take them off rather than draw over
        // them.
        draw_popup(f, app, main);
        return Shown::default();
    }
    app.areas.popup = None;
    shown
}

// ---------------------------------------------------------------- sidebar

fn draw_side(f: &mut Frame, app: &mut App, area: Rect) {
    let tasks_h = (app.tasks.list.len() as u16 + 2).clamp(4, 10);
    let machines_h = (app.machines.len() as u16 + 2).clamp(3, 9);
    let view_h = 6;
    let has_sel = !app.selection.is_empty();
    let [tasks, machines, places, sel, view] = Layout::vertical([
        Constraint::Length(tasks_h),
        Constraint::Length(machines_h),
        Constraint::Fill(1),
        if has_sel { Constraint::Fill(1) } else { Constraint::Length(0) },
        Constraint::Length(view_h),
    ])
    .areas(area);
    draw_tasks(f, app, tasks);
    draw_machines(f, app, machines);
    draw_places(f, app, places);
    if has_sel {
        draw_selection(f, app, sel);
    } else {
        app.areas.selection = Rect::default();
    }
    draw_view(f, app, view);
}

fn draw_tasks(f: &mut Frame, app: &mut App, area: Rect) {
    let t = app.theme;
    let b = block("Tasks", app, false);
    let inner = b.inner(area);
    f.render_widget(b, area);
    app.areas.tasks = inner;
    let first = app.tasks.cursor.saturating_sub(inner.height.saturating_sub(1) as usize);
    app.areas.tasks_first = first;
    let mut lines = Vec::new();
    for (i, task) in app.tasks.list.iter().enumerate().skip(first).take(inner.height as usize) {
        let current = app.tasks.current == Some(task.id);
        let running = matches!(task.kind, Kind::Running { .. });
        let mark = if current {
            "▶ ".to_string()
        } else if running {
            format!("{} ", spinner(app.frame_count))
        } else {
            "  ".to_string()
        };
        let mut style = if current {
            Style::new().fg(t.accent).add_modifier(Modifier::BOLD)
        } else if running {
            Style::new().fg(t.info)
        } else {
            Style::new().fg(t.fg)
        };
        if i == app.tasks.cursor && app.tasks.cursor_id() != app.tasks.current {
            style = style.bg(t.selection_bg);
        }
        lines.push(Line::styled(fit(&format!("{mark}{}", task.label()), inner.width as usize), style));
    }
    if app.tasks.list.is_empty() {
        lines.push(Line::styled("closing…", Style::new().fg(t.fg_dim)));
    }
    f.render_widget(Paragraph::new(lines), inner);
}

/// Every machine: ▶ the one the list in use shows, ▷ the other list's;
/// whether it answers, is open, goes through the cable.
fn draw_machines(f: &mut Frame, app: &mut App, area: Rect) {
    let t = app.theme;
    let b = block("Machines", app, false).title_bottom(Line::styled(" alt+e ", Style::new().fg(t.fg_muted)).right_aligned());
    let inner = b.inner(area);
    f.render_widget(b, area);
    app.areas.machines = inner;
    let here = app.pane_machine(app.active);
    let other = app.saved.two.then(|| app.pane_machine(1 - app.active));
    let first = here.saturating_sub(inner.height.saturating_sub(1) as usize);
    app.areas.machines_first = first;
    let w = inner.width as usize;
    let mut lines = Vec::new();
    for (i, m) in app.machines.iter().enumerate().skip(first).take(inner.height as usize) {
        let link = &app.links[i];
        let mark = if i == here {
            "▶ "
        } else if Some(i) == other {
            "▷ "
        } else {
            "  "
        };
        let (dot, color) = match link {
            Link::Here => ("●", t.accent),
            Link::Open { .. } => ("●", t.success),
            Link::Up => ("●", t.fg_dim),
            Link::Connecting => (spinner(app.frame_count), t.info),
            Link::Down => ("○", t.fg_muted),
            Link::Failed(_) => ("✗", t.error),
            Link::Unknown => ("·", t.fg_muted),
        };
        let word = if link.word().is_empty() { String::new() } else { format!("{} ", link.word()) };
        let right = word.width() + dot.width();
        let name = fit(&m.name, w.saturating_sub(2 + right + 1));
        let style = if i == here {
            Style::new().fg(t.accent).add_modifier(Modifier::BOLD)
        } else if matches!(link, Link::Down | Link::Unknown | Link::Failed(_)) {
            Style::new().fg(t.fg_dim)
        } else {
            Style::new().fg(t.fg)
        };
        let gap = w.saturating_sub(2 + name.width() + right);
        lines.push(Line::from(vec![
            Span::styled(mark, Style::new().fg(t.accent_alt)),
            Span::styled(name, style),
            Span::raw(" ".repeat(gap)),
            Span::styled(word, Style::new().fg(t.fg_dim)),
            Span::styled(dot, Style::new().fg(color)),
        ]));
    }
    f.render_widget(Paragraph::new(lines), inner);
}

/// The aliases.
fn draw_places(f: &mut Frame, app: &mut App, area: Rect) {
    let t = app.theme;
    let b = block("Places", app, false).title_bottom(Line::styled(" alt+⇧s ", Style::new().fg(t.fg_muted)).right_aligned());
    let inner = b.inner(area);
    f.render_widget(b, area);
    app.areas.places = inner;
    app.areas.places_first = 0;
    let rows = app.place_rows();
    let w = inner.width as usize;
    let mut lines = Vec::new();
    if rows.is_empty() {
        for l in ["alt+s adds the folder as", "an alias: \"name words\"", "then searches there"] {
            lines.push(Line::styled(l, Style::new().fg(t.fg_muted)));
        }
    }
    let name_w = rows.iter().map(|r| r.name.width()).max().unwrap_or(1).clamp(1, 8);
    for r in rows.iter().take(inner.height as usize) {
        let path = fit_start(&app.show_place(&r.place), w.saturating_sub(name_w + 1));
        lines.push(Line::from(vec![
            Span::styled(pad_right(&fit(&r.name, name_w), name_w + 1), Style::new().fg(t.accent).add_modifier(Modifier::BOLD)),
            Span::styled(path, Style::new().fg(t.fg)),
        ]));
    }
    f.render_widget(Paragraph::new(lines), inner);
}

fn draw_selection(f: &mut Frame, app: &mut App, area: Rect) {
    let t = app.theme;
    let b = block(&format!("Selected · {}", app.selection.len()), app, false);
    let inner = b.inner(area);
    f.render_widget(b, area);
    app.areas.selection = inner;
    let batch = app.tasks.current().and_then(|task| match &task.kind {
        Kind::BatchRename { targets } => Some((targets.clone(), crate::ops::batch_names(targets, task.field.text()))),
        _ => None,
    });
    let mut lines = Vec::new();
    if let Some((targets, names)) = batch {
        // Renaming several: what each becomes.
        for (p, n) in targets.iter().zip(&names).take(inner.height as usize) {
            let old = crate::util::file_name(p);
            let same = &old == n;
            lines.push(Line::from(vec![
                Span::styled(fit(&old, (inner.width as usize) / 2), Style::new().fg(t.fg_dim)),
                Span::styled(" → ", Style::new().fg(t.fg_muted)),
                Span::styled(n.clone(), Style::new().fg(if same { t.fg_dim } else { t.success })),
            ]));
        }
    } else {
        let first = app.sel_cursor.saturating_sub(inner.height.saturating_sub(1) as usize);
        app.areas.selection_first = first;
        for (i, p) in app.selection.iter().enumerate().skip(first).take(inner.height as usize) {
            let is_dir = app.sel_is_dir(p);
            let text = fit_start(&format!("{}{}", tilde(p), if is_dir { "/" } else { "" }), inner.width.saturating_sub(2) as usize);
            let style = if i == app.sel_cursor {
                Style::new().fg(t.selection_fg).bg(t.selection_bg)
            } else {
                Style::new().fg(if is_dir { t.accent } else { t.fg })
            };
            lines.push(Line::from(vec![
                Span::styled(if i == app.sel_cursor { "▸ " } else { "  " }, Style::new().fg(t.accent_alt)),
                Span::styled(text, style),
            ]));
        }
    }
    f.render_widget(Paragraph::new(lines), inner);
}

fn draw_view(f: &mut Frame, app: &mut App, area: Rect) {
    let t = app.theme;
    let b = block("View", app, false);
    let inner = b.inner(area);
    f.render_widget(b, area);
    let on = |v: bool| if v { "on" } else { "off" };
    let row = |l: &str, v: String| Line::from(vec![Span::styled(pad_right(l, 8), Style::new().fg(t.fg_dim)), Span::styled(v, Style::new().fg(t.fg))]);
    let lines = vec![
        row("sort", app.saved.sort.short(app.saved.reverse).to_string()),
        row("hidden", on(app.saved.hidden).to_string()),
        row("preview", format!("{} · sound {}", on(app.saved.preview), on(app.saved.sound))),
        row(
            "shows",
            format!("{} · {}", if app.saved.tiles { "tiles" } else { "a list" }, if app.saved.two { "two lists" } else { "one list" }),
        ),
    ];
    f.render_widget(Paragraph::new(lines), inner);
}

// ---------------------------------------------------------------- the lists

fn draw_pane(
    f: &mut Frame,
    app: &mut App,
    i: usize,
    area: Rect,
    show_task: bool,
    tiles: &mut Vec<(Arc<Picture>, Rect)>,
    jobs: &mut Vec<thumbs::Job>,
) {
    let t = app.theme;
    let active = i == app.active;
    let typing = active && !app.field_active() && app.popup.is_none();
    let title = if show_task && active {
        app.tasks.current().map(|x| x.label()).unwrap_or_else(|| "Files".into())
    } else if app.saved.two && !active {
        "Files · tab".to_string()
    } else {
        "Files".to_string()
    };
    // Counts and the folder go at the bottom, not over the paths.
    let p = &app.panes[i];
    let r = &p.results;
    let count = if r.fuzzy {
        let mut s = format!("{} of {}", r.matched, r.total);
        if r.dirs_only {
            s.push_str(" · folders only");
        }
        if r.walking {
            s.push_str(&format!(" {} searching", spinner(app.frame_count)));
        }
        s
    } else {
        format!("{} items", r.entries.len())
    };
    let place = match (&p.pending, &p.alias_in_use) {
        (Some((m, _)), _) => format!(" {} opening {}… ", spinner(app.frame_count), app.machines[*m].name),
        (None, Some((name, root))) => format!(" in {} (alias {name}) ", tilde(root)),
        _ => format!(" {} ", tilde(&p.cwd)),
    };
    let lit = typing || (app.saved.two && active && app.popup.is_none());
    let b = block(&title, app, lit)
        .title_bottom(Line::styled(fit_start(&place, (area.width as usize).saturating_sub(count.width() + 6)), Style::new().fg(t.accent)))
        .title_bottom(Line::styled(format!(" {count} "), Style::new().fg(t.fg_dim)).right_aligned());
    let inner = b.inner(area);
    f.render_widget(b, area);
    if inner.height < 3 {
        app.areas.lists[i] = Rect::default();
        app.areas.grids[i] = None;
        return;
    }
    // The search box: only what is typed.
    let (view, cur) = app.panes[i].query.view(inner.width.saturating_sub(3) as usize);
    let prompt = Line::from(vec![
        Span::styled("❯ ", Style::new().fg(if typing { t.accent } else { t.fg_dim })),
        Span::styled(view, Style::new().fg(t.fg)),
    ]);
    f.render_widget(Paragraph::new(prompt), Rect { height: 1, ..inner });
    if typing {
        f.set_cursor_position((inner.x + 2 + cur as u16, inner.y));
    }
    f.render_widget(
        Paragraph::new(Line::styled("─".repeat(inner.width as usize), Style::new().fg(t.border))),
        Rect { y: inner.y + 1, height: 1, ..inner },
    );
    let rows = Rect { y: inner.y + 2, height: inner.height - 2, ..inner };
    app.areas.lists[i] = rows;
    if app.saved.tiles {
        draw_tiles(f, app, i, rows, tiles, jobs);
    } else {
        app.areas.grids[i] = None;
        draw_rows(f, app, i, rows);
    }
}

/// What an empty list says: why it is empty.
fn draw_empty(f: &mut Frame, app: &App, i: usize, area: Rect) {
    let t = app.theme;
    let p = &app.panes[i];
    let msg = if let Some((m, _)) = &p.pending {
        format!("{} opening {}…", spinner(app.frame_count), app.machines[*m].name)
    } else if let Some(e) = &p.results.error {
        e.clone()
    } else if p.results.walking {
        format!("{} searching…", spinner(app.frame_count))
    } else if p.query.is_empty() {
        "(empty folder)".into()
    } else {
        "no matches".into()
    };
    f.render_widget(Paragraph::new(Line::styled(msg, Style::new().fg(t.fg_dim))), area);
}

/// What the matched letters are matched against, to light them.
fn highlight(app: &App, i: usize) -> Option<nucleo_matcher::pattern::Pattern> {
    let p = &app.panes[i];
    let ctx = app.ctx(p.machine);
    match parse_query(p.query.text(), &p.cwd, &ctx, &app.aliases()).0 {
        search::Query::Fuzzy { pattern, .. } => Some(search::parse_pattern(&pattern)),
        search::Query::Complete { name, .. } if !name.is_empty() => Some(search::parse_pattern(&name)),
        _ => None,
    }
}

fn draw_rows(f: &mut Frame, app: &mut App, i: usize, rows: Rect) {
    let t = app.theme;
    let h = rows.height as usize;
    let n = app.panes[i].results.entries.len();
    let cursor = app.panes[i].cursor;
    // Keep the cursor in view, a little off the edges.
    let mut first = app.panes[i].first.min(n.saturating_sub(1));
    if cursor < first + 1 && first > 0 {
        first = cursor.saturating_sub(1);
    }
    if cursor + 2 > first + h {
        first = (cursor + 2).saturating_sub(h);
    }
    first = first.min(n.saturating_sub(h.min(n)));
    app.panes[i].first = first;
    app.stat_visible(i, first, h);
    if n == 0 {
        draw_empty(f, app, i, rows);
        return;
    }
    // Matched letters are lit, so it is clear why a path is here.
    let pattern = highlight(app, i);
    let mut matcher = nucleo_matcher::Matcher::new(search::matcher_config());
    let width = rows.width as usize;
    let mut lines = Vec::with_capacity(h);
    for (at, e) in app.panes[i].results.entries.iter().enumerate().skip(first).take(h) {
        let is_cursor = at == cursor;
        let selected = app.selection.contains(&e.path);
        let base = if is_cursor { Style::new().bg(t.selection_bg) } else { Style::new() };
        let (icon, color) = listing::icon(&e.name, e.is_dir, &t);
        let meta = e.meta.unwrap_or_default();
        let size = if e.is_dir || meta.broken || e.meta.is_none() { String::new() } else { human_size(meta.size) };
        let when = if meta.mtime != 0 { rel_time(meta.mtime) } else { String::new() };
        let right = format!(" {} {}", pad_left(&size, 8), pad_left(&when, 4));
        let mark = if is_cursor { Span::styled("▌", base.fg(t.accent)) } else { Span::styled(" ", base) };
        let sel = if selected { Span::styled("●", base.fg(t.accent_alt)) } else { Span::styled(" ", base) };
        let name_room = width.saturating_sub(4 + right.width());
        let shown = e.rel.clone().unwrap_or_else(|| e.name.clone());
        let shown = if e.is_dir { format!("{shown}/") } else { shown };
        let shown = fit_start(&shown, name_room);
        let cut = shown.starts_with('…') && shown != e.name;
        let lit: Vec<u32> = match &pattern {
            Some(p) if !cut => search::indices(p, e.rel.as_deref().unwrap_or(&e.name), &mut matcher),
            _ => Vec::new(),
        };
        // Folder part dim, the name bright, matched letters in the accent.
        let dir_len = e.rel.as_ref().map(|r| r.len() - e.name.len()).unwrap_or(0);
        let name_style = base.fg(if e.is_dir { t.accent } else if meta.broken { t.error } else { t.fg });
        let mut spans = vec![mark, sel, Span::styled(format!("{icon} "), base.fg(color))];
        let mut byte = 0usize;
        for (ci, ch) in shown.chars().enumerate() {
            let in_dir = !cut && byte < dir_len;
            let mut st = if in_dir { base.fg(t.fg_dim) } else { name_style };
            if lit.binary_search(&(ci as u32)).is_ok() {
                st = st.fg(t.accent_alt).add_modifier(Modifier::BOLD | Modifier::UNDERLINED);
            }
            spans.push(Span::styled(ch.to_string(), st));
            byte += ch.len_utf8();
        }
        let used: usize = spans.iter().map(|s| s.content.width()).sum();
        spans.push(Span::styled(" ".repeat(width.saturating_sub(used + right.width())), base));
        spans.push(Span::styled(right, base.fg(t.fg_dim)));
        lines.push(Line::from(spans));
    }
    f.render_widget(Paragraph::new(lines), rows);
}

/// The tiles view: each entry a framed tile, its picture above its name.
/// Thumbnails are asked for as tiles come on screen (and one row ahead);
/// until one comes, or for a file that has none, the tile shows its icon.
fn draw_tiles(f: &mut Frame, app: &mut App, i: usize, rows: Rect, out: &mut Vec<(Arc<Picture>, Rect)>, wanted: &mut Vec<thumbs::Job>) {
    let t = app.theme;
    let kitty = app.proto == Protocol::Kitty;
    // About square pictures: as tall as the cells make 16 columns wide.
    let (cw, ch) = (app.cell.0.max(1) as f32, app.cell.1.max(1) as f32);
    let pic_w: u16 = 16.min(rows.width.saturating_sub(2)).max(4);
    let pic_h: u16 = ((pic_w as f32 * cw / ch).round() as u16).clamp(3, rows.height.saturating_sub(3).max(3));
    let (w, h) = (pic_w + 2, pic_h + 3);
    let cols = (rows.width / w).max(1) as usize;
    let vis = (rows.height / h).max(1) as usize;
    let x0 = rows.x + rows.width.saturating_sub(cols as u16 * w) / 2;
    let n = app.panes[i].results.entries.len();
    let cursor = app.panes[i].cursor;
    // Keep the cursor's row in view.
    let row_of = cursor / cols;
    let mut first = app.panes[i].first;
    if row_of < first {
        first = row_of;
    }
    if row_of >= first + vis {
        first = row_of + 1 - vis;
    }
    first = first.min(n.div_ceil(cols).saturating_sub(vis));
    app.panes[i].first = first;
    app.areas.grids[i] = Some(Grid { cols, rows: vis, x: x0, y: rows.y, w, h });
    if n == 0 {
        draw_empty(f, app, i, rows);
        return;
    }
    let start = first * cols;
    let end = (start + vis * cols).min(n);
    // One row ahead too: scrolling down shows them at once.
    let ahead = (end + cols).min(n);
    app.stat_visible(i, start, ahead - start);
    let fit_box = Fit { cols: pic_w, rows: pic_h, cell_w: app.cell.0, cell_h: app.cell.1, proto_kitty: kitty };
    let remote_roots: Vec<std::path::PathBuf> = app.machines.iter().filter(|m| !m.local).map(|m| m.root.clone()).collect();
    let mut jobs: Vec<thumbs::Job> = Vec::new();
    let job_for = |e: &listing::Entry, key: String, jobs: &mut Vec<thumbs::Job>| {
        if !e.is_dir {
            // On another machine, or a phone through adbfs: read as little
            // as possible.
            let remote = remote_roots.iter().any(|r| e.path.starts_with(r)) || crate::adb::on_phone(&e.path);
            jobs.push(thumbs::Job { key, path: e.path.clone(), fit: fit_box, remote });
        }
    };
    let mut focused_job: Option<thumbs::Job> = None;
    for (k, at) in (start..end).enumerate() {
        let e = app.panes[i].results.entries[at].clone();
        let (col, row) = ((k % cols) as u16, (k / cols) as u16);
        let r = Rect { x: x0 + col * w, y: rows.y + row * h, width: w, height: h };
        let focused = at == cursor;
        let selected = app.selection.contains(&e.path);
        let border = if focused {
            t.accent
        } else if selected {
            t.accent_alt
        } else {
            t.border
        };
        f.render_widget(Block::bordered().border_type(BorderType::Rounded).border_style(Style::new().fg(border)), r);
        if selected {
            f.render_widget(Paragraph::new(Span::styled("●", Style::new().fg(t.accent_alt))), Rect { x: r.x + 1, y: r.y, width: 1, height: 1 });
        }
        let pic_area = Rect { x: r.x + 1, y: r.y + 1, width: pic_w, height: pic_h };
        let meta = e.meta.unwrap_or_default();
        let key = thumbs::key(&e.path, meta.size, meta.mtime, &fit_box);
        match app.thumbs.get(&key) {
            Some(pic) => {
                let (pc, pr) = (pic.cols.min(pic_w), pic.rows.min(pic_h));
                let rect = Rect { x: pic_area.x + (pic_w - pc) / 2, y: pic_area.y + (pic_h - pr) / 2, width: pc, height: pr };
                if kitty {
                    out.push((pic, rect));
                } else if let Some(px) = &pic.blocks {
                    crate::graphics::draw_blocks(f.buffer_mut(), rect, px, t.bg);
                }
            }
            None => {
                // Its icon, and what kind of file it is.
                let (icon, color) = listing::icon(&e.name, e.is_dir, &t);
                let kind = if e.is_dir { "folder".to_string() } else { listing::extension(&e.name).to_uppercase() };
                let mid = pic_area.y + pic_h / 2;
                f.render_widget(Paragraph::new(Span::styled(icon, Style::new().fg(color))).centered(), Rect { y: mid.saturating_sub(1), height: 1, ..pic_area });
                f.render_widget(Paragraph::new(Span::styled(fit(&kind, pic_w as usize), Style::new().fg(t.fg_muted))).centered(), Rect { y: mid + 1, height: 1, ..pic_area });
                if !app.thumbs.settled(&key) {
                    if focused {
                        let mut v = Vec::new();
                        job_for(&e, key, &mut v);
                        focused_job = v.pop();
                    } else {
                        job_for(&e, key, &mut jobs);
                    }
                }
            }
        }
        let name = if e.is_dir { format!("{}/", e.name) } else { e.name.clone() };
        let style = if focused {
            Style::new().fg(t.selection_fg).bg(t.selection_bg).add_modifier(Modifier::BOLD)
        } else {
            Style::new().fg(if e.is_dir { t.accent } else { t.fg })
        };
        f.render_widget(
            Paragraph::new(Span::styled(fit(&name, pic_w as usize), style)).centered(),
            Rect { x: r.x + 1, y: r.y + 1 + pic_h, width: pic_w, height: 1 },
        );
    }
    for at in end..ahead {
        let e = app.panes[i].results.entries[at].clone();
        let meta = e.meta.unwrap_or_default();
        let key = thumbs::key(&e.path, meta.size, meta.mtime, &fit_box);
        if !app.thumbs.settled(&key) {
            job_for(&e, key, &mut jobs);
        }
    }
    // The focused tile's picture first, in the list in use.
    match focused_job {
        Some(j) if i == app.active => wanted.insert(0, j),
        Some(j) => wanted.push(j),
        None => {}
    }
    wanted.extend(jobs);
}

// ---------------------------------------------------------------- preview

fn draw_preview(f: &mut Frame, app: &mut App, area: Rect) -> PicSource {
    let t = app.theme;
    let shown = app.preview.shown.clone();
    let name = shown
        .as_ref()
        .map(|p| crate::util::file_name(&p.path))
        .or_else(|| app.preview.wanted.as_ref().map(|p| crate::util::file_name(p)))
        .unwrap_or_default();
    let mut b = block(&fit(&name, area.width.saturating_sub(6) as usize), app, false);
    let inner = b.inner(area);
    app.areas.preview = inner;
    app.areas.picture = None;
    let stale = shown.as_ref().map(|p| Some(&p.path) != app.preview.wanted.as_ref()).unwrap_or(true);
    let Some(p) = shown else {
        f.render_widget(b, area);
        if app.preview.wanted.is_some() {
            f.render_widget(Paragraph::new(Line::styled("…", Style::new().fg(t.fg_dim))), inner);
        }
        return PicSource::None;
    };
    // Media: where it is in the three stretches.
    let mut progress: Option<Line> = None;
    if let Some(m) = &p.media
        && !stale
    {
        let (seg, at) = match (&app.player, m.kind) {
            (Some(pl), MediaKind::Audio) => pl.position(),
            (Some(_), MediaKind::Video) => app.preview.frame_pos,
            _ => (0, 0.0),
        };
        let names = if m.segments.len() == 3 { ["start", "middle", "end"].as_slice() } else { ["whole"].as_slice() };
        let mut spans = vec![Span::styled(if app.player.is_some() { "▶ " } else { "■ " }, Style::new().fg(t.accent))];
        for (i, (start, len)) in m.segments.iter().enumerate() {
            let cells = if m.segments.len() == 3 { [6usize, 12, 6][i] } else { 24 };
            let filled = if i < seg {
                cells
            } else if i == seg {
                ((at / len.max(0.01)) * cells as f64).round() as usize
            } else {
                0
            };
            let st = if i == seg { Style::new().fg(t.accent) } else { Style::new().fg(t.fg_muted) };
            spans.push(Span::styled(format!("{} ", names.get(i).unwrap_or(&"")), st));
            spans.push(Span::styled("━".repeat(filled.min(cells)), Style::new().fg(t.accent)));
            spans.push(Span::styled("─".repeat(cells - filled.min(cells)), Style::new().fg(t.fg_muted)));
            spans.push(Span::styled(format!(" {} ", clock(*start)), Style::new().fg(t.fg_dim)));
        }
        progress = Some(Line::from(spans));
        let sound = match (m.has_audio, app.saved.sound) {
            (false, _) => "no sound".to_string(),
            (true, true) => "sound on · alt+u".to_string(),
            (true, false) => "sound off · alt+u".to_string(),
        };
        b = b.title_bottom(Line::styled(
            format!(" {} of {} · {sound} ", clock(m.segments.get(seg).map(|s| s.0).unwrap_or(0.0) + at), clock(m.duration)),
            Style::new().fg(t.fg_dim),
        ));
    } else if !p.body.is_empty() {
        b = b.title_bottom(Line::styled(" shift+↑/↓ scrolls ", Style::new().fg(t.fg_muted)));
    }
    f.render_widget(b, area);

    let mut y = inner.y;
    let bottom = inner.y + inner.height;
    let head_h = (p.head.len() as u16).min(inner.height);
    f.render_widget(Paragraph::new(p.head.clone()), Rect { height: head_h, ..inner });
    y += head_h;

    // The picture (or the video's frame).
    let mut source = PicSource::None;
    let (pic, cols, rows) = match (&p.media, &app.preview.frame) {
        (Some(m), _) if m.kind == MediaKind::Video => (app.preview.frame.as_ref(), m.cols, m.rows),
        _ => match &p.picture {
            Some(pic) => (Some(pic), pic.cols, pic.rows),
            None => (None, 0, 0),
        },
    };
    if rows > 0 && y < bottom && !stale {
        let rows = rows.min(bottom - y);
        let cols = cols.min(inner.width);
        let rect = Rect { x: inner.x + (inner.width - cols) / 2, y, width: cols, height: rows };
        match pic {
            Some(pic) => {
                if app.proto == Protocol::Kitty {
                    if pic.rows <= rows {
                        app.areas.picture = Some(Rect { width: pic.cols.min(cols), height: pic.rows, ..rect });
                        source = if app.preview.frame.as_ref().is_some_and(|fr| fr.id == pic.id) { PicSource::Frame } else { PicSource::Preview };
                    }
                } else if let Some(px) = &pic.blocks {
                    crate::graphics::draw_blocks(f.buffer_mut(), rect, px, t.bg);
                }
            }
            None => {
                let msg = Line::styled(format!("{} starting…", spinner(app.frame_count)), Style::new().fg(t.fg_dim));
                f.render_widget(Paragraph::new(msg).centered(), Rect { y: rect.y + rect.height / 2, height: 1, ..rect });
            }
        }
        y += rows;
    }
    if let Some(line) = progress
        && y < bottom
    {
        f.render_widget(Paragraph::new(line), Rect { y, height: 1, ..inner });
        y += 1;
    }
    if y < bottom && !p.body.is_empty() {
        let body_area = Rect { y, height: bottom - y, ..inner };
        let max_scroll = (p.body.len() as u16).saturating_sub(1);
        app.preview.scroll = app.preview.scroll.min(max_scroll);
        // Only the lines that can show (each takes a row at least).
        let lines: Vec<Line> = p.body.iter().skip(app.preview.scroll as usize).take(body_area.height as usize).cloned().collect();
        let mut para = Paragraph::new(lines);
        if p.wrap {
            para = para.wrap(Wrap { trim: false });
        }
        f.render_widget(para, body_area);
    }
    source
}

// ---------------------------------------------------------------- shortcuts

/// Each column as wide as its own longest key and text.
fn column_widths(rows: usize) -> Vec<(usize, usize)> {
    SHORTCUTS
        .chunks(rows)
        .map(|c| {
            (
                c.iter().map(|s| s.keys.width()).max().unwrap_or(0),
                c.iter().map(|s| s.what.width()).max().unwrap_or(0),
            )
        })
        .collect()
}

/// The fewest rows that fit every shortcut across `width`.
fn shortcut_rows(width: usize) -> usize {
    for rows in 1..=SHORTCUTS.len() {
        let need: usize = column_widths(rows).iter().map(|(k, w)| k + 1 + w + 3).sum();
        if need <= width + 3 {
            return rows;
        }
    }
    SHORTCUTS.len()
}

fn draw_shortcuts(f: &mut Frame, app: &App, area: Rect, rows: usize) {
    let t = app.theme;
    let b = block("Shortcuts", app, false).title_bottom(Line::styled(" alt+g hides ", Style::new().fg(t.fg_muted)).right_aligned());
    let inner = b.inner(area);
    f.render_widget(b, area);
    let shown = (inner.height as usize).min(rows).max(1);
    let widths = column_widths(rows);
    let mut lines: Vec<Vec<Span>> = vec![Vec::new(); shown];
    for (c, chunk) in SHORTCUTS.chunks(rows).enumerate() {
        let (kw, ww) = widths[c];
        let mut prev_group = if c == 0 { "" } else { SHORTCUTS[c * rows - 1].group };
        for (r, s) in chunk.iter().enumerate() {
            let first_of_group = s.group != prev_group;
            prev_group = s.group;
            if r >= shown {
                break;
            }
            let key_style = Style::new().fg(if first_of_group { t.accent_alt } else { t.accent });
            lines[r].push(Span::styled(pad_right(s.keys, kw + 1), key_style));
            lines[r].push(Span::styled(pad_right(s.what, ww + 3), Style::new().fg(t.fg_dim)));
        }
    }
    let lines: Vec<Line> = lines.into_iter().map(Line::from).collect();
    f.render_widget(Paragraph::new(lines), inner);
}

// ---------------------------------------------------------------- the field

fn draw_field(f: &mut Frame, app: &App, area: Rect) {
    let t = app.theme;
    let task = app.tasks.current();
    let active = task.is_some_and(|x| x.kind.is_field()) && app.popup.is_none();
    let label = match task.map(|x| (&x.kind, x)) {
        Some((Kind::SaveName, x)) => format!("Save in {} as", tilde(&app.save_folder_for(&x.folder))),
        Some((Kind::Rename { target }, _)) => format!("Rename {} to", crate::util::file_name(target)),
        Some((Kind::BatchRename { targets }, _)) => format!("Rename {} files — {{name}} {{ext}} {{n}}", targets.len()),
        Some((Kind::Alias { path }, _)) => format!("Alias for {} (type it, a space, then words)", tilde(path)),
        Some((Kind::AliasRename { from }, _)) => format!("New name for alias {from}"),
        Some((Kind::NewFolder { parent }, _)) => format!("New folder in {}", tilde(parent)),
        Some((Kind::Delete { targets, permanent }, _)) => {
            let what = if targets.len() == 1 { crate::util::file_name(&targets[0]) } else { format!("{} items", targets.len()) };
            if *permanent { format!("Delete {what} for good?") } else { format!("Move {what} to the trash?") }
        }
        // Idle: what is being done; the line says what enter does.
        _ => task.map(|x| x.label()).unwrap_or_else(|| "Done".into()),
    };
    let mut b = block(&label, app, active);
    // A message, or the field's own problem, on the right.
    let note = task.and_then(|x| x.error.clone().map(|e| (Level::Error, e))).or_else(|| app.message.as_ref().map(|m| (m.level, m.text.clone())));
    if let Some((level, text)) = note {
        let (icon, color) = match level {
            Level::Ok => ("✓", t.success),
            Level::Info => ("·", t.info),
            Level::Warn => ("!", t.warning),
            Level::Error => ("✗", t.error),
        };
        let room = (area.width as usize).saturating_sub(label.width() + 10);
        b = b.title_top(Line::styled(format!(" {icon} {} ", fit(&text, room)), Style::new().fg(color)).right_aligned());
    }
    let inner = b.inner(area);
    f.render_widget(b, area);
    if !active {
        // What enter does now; with nothing typed yet, how searching works.
        let hint = app.hint();
        let mut line = Line::from(vec![Span::styled(hint.clone(), Style::new().fg(t.fg_dim))]);
        let room = (inner.width as usize).saturating_sub(hint.width() + 5);
        if app.pane().query.is_empty() && room > 30 {
            line.spans.push(Span::styled("   ", Style::new()));
            line.spans.push(Span::styled(fit(crate::keys::SEARCH_TIPS, room), Style::new().fg(t.fg_muted)));
        }
        f.render_widget(Paragraph::new(line), inner);
        return;
    }
    let x = task.unwrap();
    if let Some(q) = &x.confirm {
        let line = Line::from(vec![
            Span::styled(format!("{q}  "), Style::new().fg(t.warning).add_modifier(Modifier::BOLD)),
            Span::styled("y / enter: yes   n / esc: no", Style::new().fg(t.fg_dim)),
        ]);
        f.render_widget(Paragraph::new(line), inner);
        return;
    }
    if let Kind::Delete { permanent, .. } = &x.kind {
        let keys = if *permanent { "y: delete for good   n / esc: keep" } else { "y / enter: to the trash   n / esc: keep" };
        f.render_widget(Paragraph::new(Line::styled(keys, Style::new().fg(if *permanent { t.error } else { t.warning }))), inner);
        return;
    }
    let (view, cur) = x.field.view(inner.width.saturating_sub(3) as usize);
    let line = Line::from(vec![Span::styled("❯ ", Style::new().fg(t.accent)), Span::styled(view, Style::new().fg(t.fg))]);
    f.render_widget(Paragraph::new(line), inner);
    f.set_cursor_position((inner.x + 2 + cur as u16, inner.y));
}

// ---------------------------------------------------------------- popups

fn centered(area: Rect, w: u16, h: u16) -> Rect {
    let w = w.min(area.width.saturating_sub(4));
    let h = h.min(area.height.saturating_sub(2));
    Rect { x: area.x + (area.width - w) / 2, y: area.y + (area.height - h) / 2, width: w, height: h }
}

/// A popup's content: its rows (some of them headers), the one in focus,
/// and a line above them to type into.
struct Content<'a> {
    title: String,
    hint: String,
    top: Option<(Line<'a>, u16)>,
    lines: Vec<Line<'a>>,
    at: Option<usize>,
}

fn devices_content(app: &App) -> Option<Content<'static>> {
    let t = app.theme;
    let Some(Popup::Devices { rows, cursor, waiting, failed, busy, .. }) = &app.popup else { return None };
    let mut lines: Vec<Line> = Vec::new();
    let mut at = None;
    for (mi, m) in app.machines.iter().enumerate() {
        let devs: Vec<(usize, &crate::devices::Device)> = rows.iter().enumerate().filter(|(_, d)| d.machine == mi).collect();
        let state = if waiting.contains(&mi) {
            format!("  {} asking…", spinner(app.frame_count))
        } else if let Some((_, e)) = failed.iter().find(|(f, _)| *f == mi) {
            format!("  {e}")
        } else if devs.is_empty() {
            "  nothing plugged in".into()
        } else {
            String::new()
        };
        let about = if m.description.is_empty() { String::new() } else { format!("  {}", m.description) };
        lines.push(Line::from(vec![
            Span::styled(m.name.clone(), Style::new().fg(t.accent).add_modifier(Modifier::BOLD)),
            Span::styled(about, Style::new().fg(t.fg_muted)),
            Span::styled(state, Style::new().fg(t.fg_dim)),
        ]));
        for (di, d) in devs {
            if di == *cursor {
                at = Some(lines.len());
            }
            let space = match (d.path.is_some(), d.size, d.free) {
                (true, Some(total), Some(free)) if total > 0 => format!("{} free of {}", human_size(free), human_size(total)),
                (_, Some(total), _) if total > 0 => human_size(total),
                _ => String::new(),
            };
            let (place, warn) = match (&d.problem, &d.path, &d.kind) {
                (Some(p), _, _) => (p.clone(), true),
                (None, Some(p), _) => (tilde(&app.machines[d.machine].here(p)), false),
                (None, None, DevKind::Adb { machine: Some(_), .. }) => ("enter opens it".into(), false),
                (None, None, _) => ("enter mounts it".into(), false),
            };
            lines.push(Line::from(vec![
                Span::raw("  "),
                Span::styled(pad_right(&fit(&d.name, 22), 23), Style::new().fg(if d.path.is_some() { t.accent } else { t.fg })),
                Span::styled(pad_right(&fit(&d.detail, 42), 43), Style::new().fg(t.fg_dim)),
                Span::styled(pad_right(&space, 24), Style::new().fg(t.fg_dim)),
                Span::styled(place, Style::new().fg(if warn { t.warning } else { t.fg })),
            ]));
        }
    }
    let hint = busy.clone().map(|b| format!(" {} {b} ", spinner(app.frame_count))).unwrap_or_else(|| " enter: open · alt+d: unmount · alt+r: ask again · esc ".into());
    Some(Content { title: "Devices on every machine".into(), hint, top: None, lines, at })
}

fn places_content(app: &App) -> Option<Content<'static>> {
    let t = app.theme;
    let Some(Popup::Places { rows, cursor, filter }) = &app.popup else { return None };
    let shown = app.places_shown();
    let (view, cur) = filter.view(60);
    let top = Line::from(vec![Span::styled("❯ ", Style::new().fg(t.accent)), Span::styled(view, Style::new().fg(t.fg))]);
    let name_w = rows.iter().map(|r| r.name.width()).max().unwrap_or(1).clamp(1, 12);
    let mut lines: Vec<Line> = shown
        .iter()
        .filter_map(|&i| rows.get(i))
        .map(|r| {
            Line::from(vec![
                Span::styled(pad_right(&r.name, name_w + 2), Style::new().fg(t.accent).add_modifier(Modifier::BOLD)),
                Span::styled(pad_right(&fit_start(&app.show_place(&r.place), 60), 62), Style::new().fg(t.fg)),
                Span::styled(if r.nix { "set in Nix" } else { "alias" }, Style::new().fg(t.fg_dim)),
            ])
        })
        .collect();
    if lines.is_empty() {
        let text = if rows.is_empty() { "no aliases yet: alt+s adds the folder as one" } else { "nothing matches" };
        lines.push(Line::styled(text, Style::new().fg(t.fg_dim)));
    }
    let at = (!shown.is_empty()).then_some(*cursor);
    Some(Content {
        title: "Places".into(),
        hint: " type to narrow · enter: go · alt+r: rename · alt+d: delete · esc ".into(),
        top: Some((top, 2 + cur as u16)),
        lines,
        at,
    })
}

fn draw_popup(f: &mut Frame, app: &mut App, area: Rect) {
    let t = app.theme;
    let surface = Style::new().bg(t.surface).fg(t.fg);
    let Some(c) = devices_content(app).or_else(|| places_content(app)) else { return };
    let w = c.lines.iter().map(|l| l.width() as u16).max().unwrap_or(30).max(c.hint.width() as u16 + 4).max(48) + 4;
    let h = c.lines.len() as u16 + u16::from(c.top.is_some()) + 2;
    let r = centered(area, w, h.max(4));
    app.areas.popup = Some(r);
    f.render_widget(Clear, r);
    let b = Block::bordered()
        .border_type(BorderType::Rounded)
        .border_style(Style::new().fg(t.accent).bg(t.surface))
        .style(surface)
        .title(Span::styled(format!(" {} ", c.title), Style::new().fg(t.accent).add_modifier(Modifier::BOLD)))
        .title_bottom(Line::styled(c.hint, Style::new().fg(t.fg_dim)));
    let inner = b.inner(r);
    f.render_widget(b, r);
    let mut list = inner;
    if let Some((line, col)) = c.top {
        f.render_widget(Paragraph::new(line).style(surface), Rect { height: 1, ..inner });
        f.set_cursor_position((inner.x + col.min(inner.width.saturating_sub(1)), inner.y));
        list = Rect { y: inner.y + 1, height: inner.height.saturating_sub(1), ..inner };
    }
    let first = c.at.unwrap_or(0).saturating_sub(list.height.saturating_sub(1) as usize);
    let lines: Vec<Line> = c
        .lines
        .into_iter()
        .enumerate()
        .skip(first)
        .take(list.height as usize)
        .map(|(i, l)| if Some(i) == c.at { l.style(Style::new().bg(t.selection_bg)) } else { l })
        .collect();
    f.render_widget(Paragraph::new(lines).style(surface), list);
}
