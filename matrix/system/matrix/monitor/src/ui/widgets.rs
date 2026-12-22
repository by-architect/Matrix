// widgets — the small drawn pieces every tab is made of: bars, sparklines,
// moving flows, spinners, pulsing dots, panels. Each returns spans, so a
// view composes them into lines however it likes.

use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, BorderType, Borders, Padding};

use crate::state::Role;
use crate::ui::theme::{self, t};
use crate::util;

pub fn fg(c: Color) -> Style {
    Style::new().fg(c)
}

pub fn b(c: Color) -> Style {
    Style::new().fg(c).add_modifier(Modifier::BOLD)
}

pub fn s<'a>(text: impl Into<String>, c: Color) -> Span<'a> {
    Span::styled(text.into(), fg(c))
}

pub fn sb<'a>(text: impl Into<String>, c: Color) -> Span<'a> {
    Span::styled(text.into(), b(c))
}

pub fn dim<'a>(text: impl Into<String>) -> Span<'a> {
    s(text, t().dim)
}

pub fn muted<'a>(text: impl Into<String>) -> Span<'a> {
    s(text, t().muted)
}

pub fn panel_spans<'a>(title: Vec<Span<'a>>, focused: bool) -> Block<'a> {
    let th = t();
    let mut title = title;
    for sp in title.iter_mut() {
        if sp.style.add_modifier.is_empty() && focused {
            sp.style = sp.style.add_modifier(Modifier::BOLD);
        }
    }
    Block::new()
        .borders(Borders::ALL)
        .border_type(BorderType::Rounded)
        .border_style(fg(if focused { th.border_hi } else { th.border }))
        .title(Line::from(title))
        .padding(Padding::horizontal(1))
}

/// A bar `width` cells wide, in eighths of a cell: ███████▍
pub fn bar<'a>(frac: f64, width: usize, color: Color) -> Vec<Span<'a>> {
    const PART: [&str; 8] = ["", "▏", "▎", "▍", "▌", "▋", "▊", "▉"];
    let frac = if frac.is_finite() { frac.clamp(0.0, 1.0) } else { 0.0 };
    let eighths = (frac * width as f64 * 8.0).round() as usize;
    let full = eighths / 8;
    let part = eighths % 8;
    let mut filled = "█".repeat(full);
    if full < width {
        filled.push_str(PART[part]);
    }
    let used = full + usize::from(full < width && part > 0);
    vec![s(filled, color), s("·".repeat(width.saturating_sub(used)), t().surface2)]
}

/// A thin bar: ━━━━━━━──────
pub fn line_bar<'a>(frac: f64, width: usize, color: Color) -> Vec<Span<'a>> {
    let frac = if frac.is_finite() { frac.clamp(0.0, 1.0) } else { 0.0 };
    let n = ((frac * width as f64).round() as usize).min(width);
    vec![s("━".repeat(n), color), s("─".repeat(width - n), t().surface2)]
}

/// A segmented bar for counts (pass/warn/fail/skip): each part its color.
pub fn stack<'a>(parts: &[(f64, Color)], width: usize) -> Vec<Span<'a>> {
    let total: f64 = parts.iter().map(|p| p.0).sum();
    if total <= 0.0 {
        return vec![s("·".repeat(width), t().surface2)];
    }
    // Every part that is not zero gets at least one cell — one failure in
    // fifty checks must still show — and the biggest part gives way.
    let mut n: Vec<usize> = parts.iter().map(|(v, _)| ((v / total) * width as f64).floor() as usize).collect();
    for (k, (v, _)) in parts.iter().enumerate() {
        if *v > 0.0 && n[k] == 0 {
            n[k] = 1;
        }
    }
    let biggest = (0..parts.len()).max_by(|a, b| parts[*a].0.partial_cmp(&parts[*b].0).unwrap_or(std::cmp::Ordering::Equal)).unwrap_or(0);
    let mut sum: usize = n.iter().sum();
    while sum > width && n[biggest] > 1 {
        n[biggest] -= 1;
        sum -= 1;
    }
    while sum < width {
        n[biggest] += 1;
        sum += 1;
    }
    parts.iter().zip(n).map(|((_, c), k)| s("█".repeat(k), *c)).collect()
}

const SPARK: [char; 8] = ['▁', '▂', '▃', '▄', '▅', '▆', '▇', '█'];

/// The newest `width` values as ▁▂▃▅▇, scaled to `max` (or their own peak).
pub fn spark(values: &[f64], width: usize, max: Option<f64>) -> String {
    let skip = values.len().saturating_sub(width);
    let v: Vec<f64> = values.iter().skip(skip).copied().collect();
    let peak = max.unwrap_or_else(|| v.iter().cloned().fold(0.0, f64::max)).max(1e-9);
    let mut out: String = " ".repeat(width.saturating_sub(v.len()));
    for x in v {
        if x <= 0.0 {
            out.push(' ');
        } else {
            let i = ((x / peak) * 7.0).round().clamp(0.0, 7.0) as usize;
            out.push(SPARK[i]);
        }
    }
    out
}

/// A sparkline whose bars take the heat of their own value.
pub fn spark_heat<'a>(values: &[f64], width: usize, max: f64) -> Vec<Span<'a>> {
    let line = spark(values, width, Some(max));
    let skip = values.len().saturating_sub(width);
    let pad = width.saturating_sub(values.len() - skip);
    let mut out = vec![s(" ".repeat(pad), t().fg)];
    for (ch, v) in line.chars().skip(pad).zip(values.iter().skip(skip)) {
        out.push(s(ch.to_string(), theme::heat(v / max.max(1e-9))));
    }
    out
}

pub fn spinner(frame: u64) -> &'static str {
    const S: [&str; 10] = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"];
    S[(frame as usize) % S.len()]
}

/// A color that breathes: full, then softer, then full — about every 2s.
pub fn pulse(frame: u64, c: Color) -> Color {
    let x = (frame as f64 / 20.0 * std::f64::consts::TAU).sin() * 0.5 + 0.5;
    theme::mix(t().surface, c, 0.45 + 0.55 * x)
}

/// A line that carries something from left to right: dots run along it,
/// faster the busier it is. Idle, it is a quiet dashed line.
pub fn flow<'a>(width: usize, frame: u64, color: Color, busy: f64, active: bool) -> Vec<Span<'a>> {
    if width < 2 {
        return vec![s("▶", color)];
    }
    let n = width - 1;
    if !active {
        return vec![s("╌".repeat(n), t().surface2), s("▷", t().muted)];
    }
    let speed = 0.4 + busy.clamp(0.0, 1.0) * 1.6;
    let gap = 6usize.max(n / 4);
    let off = ((frame as f64 * speed) as usize) % gap;
    let mut out = Vec::new();
    for x in 0..n {
        let d = (x + gap - off) % gap;
        let (ch, c) = match d {
            0 => ("●", color),
            1 => ("•", theme::mix(t().surface2, color, 0.7)),
            2 => ("·", theme::mix(t().surface2, color, 0.45)),
            _ => ("─", theme::mix(t().surface, color, 0.25)),
        };
        out.push(s(ch, c));
    }
    out.push(s("▶", color));
    out
}

/// Progress that cannot be measured: a glow sweeping back and forth.
pub fn sweep<'a>(width: usize, frame: u64, color: Color) -> Vec<Span<'a>> {
    if width == 0 {
        return vec![];
    }
    let span = width.saturating_sub(4).max(1);
    let pos = (frame as usize) % (span * 2);
    let at = if pos < span { pos } else { span * 2 - pos };
    let mut out = Vec::new();
    for x in 0..width {
        let d = (x as i64 - at as i64).unsigned_abs() as usize;
        let c = match d {
            0 | 1 => color,
            2 => theme::mix(t().surface2, color, 0.6),
            3 => theme::mix(t().surface2, color, 0.3),
            _ => t().surface2,
        };
        out.push(s(if d <= 1 { "█" } else if d <= 3 { "▓" } else { "·" }, c));
    }
    out
}

pub fn glyph(r: Role) -> &'static str {
    match r {
        Role::Ok => "✓",
        Role::Warn => "!",
        Role::Fail => "✗",
        Role::Run => "▶",
        Role::Info => "·",
        Role::Muted => "·",
    }
}

pub fn host_tag<'a>(i: usize, name: &str, w: usize) -> Span<'a> {
    sb(util::pad(name, w), theme::host(i))
}

/// " q quit" with the key standing out.
pub fn key<'a>(k: &str, what: &str) -> Vec<Span<'a>> {
    vec![
        Span::styled(format!(" {k} "), Style::new().fg(t().fg).bg(t().surface2).add_modifier(Modifier::BOLD)),
        s(format!(" {what}  "), t().dim),
    ]
}

/// Right-aligned text inside a rect's top border (a panel's second title).
pub fn right_title<'a>(spans: Vec<Span<'a>>) -> Line<'a> {
    Line::from(spans).right_aligned()
}

pub fn pct(f: f64) -> String {
    format!("{:>3.0}%", (f * 100.0).clamp(0.0, 999.0))
}

/// A selected row: the whole line on the selection color.
pub fn selected(line: Line<'_>, on: bool) -> Line<'_> {
    if on { line.style(Style::new().bg(t().sel)) } else { line }
}

/// Time since `at`, as a fading highlight: 1 when new, 0 after `secs`.
pub fn fresh(at: f64, secs: f64) -> f64 {
    let age = util::now() - at;
    if age < 0.0 { 1.0 } else { (1.0 - age / secs).clamp(0.0, 1.0) }
}

/// Text that glows in `c` when fresh and settles to `base`.
pub fn glow<'a>(text: impl Into<String>, at: f64, secs: f64, c: Color, base: Color) -> Span<'a> {
    let f = fresh(at, secs);
    if f > 0.0 {
        Span::styled(text.into(), Style::new().fg(theme::mix(base, c, f)).add_modifier(if f > 0.5 { Modifier::BOLD } else { Modifier::empty() }))
    } else {
        s(text, base)
    }
}
