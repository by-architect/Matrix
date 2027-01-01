// Read the active profile once per change. Keep dark defaults for standalone use.

use std::cell::RefCell;
use std::path::PathBuf;
use std::sync::OnceLock;

use serde_json::Value;

use ratatui::style::Color;
use crate::state::Role;

#[derive(Clone, Copy)]
pub struct Theme {
    pub fg: Color,
    pub dim: Color,
    pub muted: Color,
    pub accent: Color,
    pub accent2: Color,
    pub ok: Color,
    pub ok2: Color,
    pub warn: Color,
    pub fail: Color,
    pub info: Color,
    pub magenta: Color,
    pub border: Color,
    pub border_hi: Color,
    pub surface: Color,
    pub surface2: Color,
    pub sel: Color,
}

fn hex(s: &str) -> Option<Color> {
    let s = s.trim().trim_start_matches('#');
    if s.len() != 6 {
        return None;
    }
    let v = u32::from_str_radix(s, 16).ok()?;
    Some(Color::Rgb((v >> 16) as u8, (v >> 8 & 0xff) as u8, (v & 0xff) as u8))
}

fn palette(data: &Value) -> Theme {
    let color = |section: &str, key: &str, default: &str| {
        data[section][key].as_str().and_then(hex).unwrap_or_else(|| hex(default).unwrap())
    };
    let ui = |key: &str, default: &str| color("ui", key, default);
    Theme {
        fg: ui("fg", "#c6c6c6"),
        dim: ui("fgDim", "#8a8d95"),
        muted: ui("fgMuted", "#6c717c"),
        accent: ui("accent", "#4aa5f0"),
        accent2: ui("accentAlt", "#4dc4ff"),
        ok: ui("success", "#8cc265"),
        ok2: color("ansi", "brightGreen", "#a5e075"),
        warn: ui("warning", "#d18f52"),
        fail: ui("error", "#e05561"),
        info: ui("info", "#42b3c2"),
        magenta: color("ansi", "magenta", "#c162de"),
        border: ui("border", "#3a3d45"),
        border_hi: ui("accent", "#4aa5f0"),
        surface: ui("surface", "#2a2a2a"),
        surface2: ui("surfaceAlt", "#33363e"),
        sel: ui("selectionBg", "#4a4d56"),
    }
}

thread_local! {
    static ACTIVE: RefCell<(Option<PathBuf>, Theme)> = RefCell::new((None, palette(&Value::Null)));
}

pub fn refresh() {
    static CURRENT: OnceLock<Option<PathBuf>> = OnceLock::new();
    let Some(current) = CURRENT.get_or_init(|| {
        std::env::var_os("XDG_CONFIG_HOME").filter(|s| !s.is_empty()).map(PathBuf::from)
            .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config")))
            .map(|dir| dir.join("matrix/theme/current"))
    }) else { return };
    let Ok(generation) = std::fs::read_link(current) else { return };
    ACTIVE.with_borrow_mut(|(last, theme)| {
        if last.as_ref() != Some(&generation)
            && let Ok(text) = std::fs::read_to_string(current.join("monitor.json"))
            && let Ok(data) = serde_json::from_str(&text)
        {
            *theme = palette(&data);
            *last = Some(generation);
        }
    });
}

pub fn t() -> Theme {
    ACTIVE.with_borrow(|active| active.1)
}

#[test]
fn profile_colors_and_standalone_fallback() {
    let theme = palette(&serde_json::json!({"ui": {"accent": "#ffdf69", "fg": "invalid"}}));
    assert_eq!(theme.accent, Color::Rgb(255, 223, 105));
    assert_eq!(theme.fg, palette(&Value::Null).fg);
}

pub fn role(r: Role) -> Color {
    let t = t();
    match r {
        Role::Ok => t.ok,
        Role::Warn => t.warn,
        Role::Fail => t.fail,
        Role::Run => t.accent2,
        Role::Info => t.info,
        Role::Muted => t.muted,
    }
}

/// Each machine keeps one color everywhere: its name, its node on the
/// map, its lane in the pulse.
pub fn host(i: usize) -> Color {
    let t = t();
    [t.accent, t.magenta, t.info, t.warn, t.ok, t.accent2][i % 6]
}

/// Green → yellow → red as a share goes from 0 to 1.
pub fn heat(frac: f64) -> Color {
    let t = t();
    if frac < 0.6 {
        t.ok
    } else if frac < 0.85 {
        t.warn
    } else {
        t.fail
    }
}

pub fn mix(a: Color, b: Color, f: f64) -> Color {
    let f = f.clamp(0.0, 1.0);
    match (a, b) {
        (Color::Rgb(r1, g1, b1), Color::Rgb(r2, g2, b2)) => {
            let m = |x: u8, y: u8| (x as f64 + (y as f64 - x as f64) * f).round() as u8;
            Color::Rgb(m(r1, r2), m(g1, g2), m(b1, b2))
        }
        _ => if f < 0.5 { a } else { b },
    }
}
