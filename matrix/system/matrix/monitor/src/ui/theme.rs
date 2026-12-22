// theme — the monitor's colors (dark).

use std::sync::OnceLock;

use ratatui::style::Color;
use crate::state::Role;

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

pub fn t() -> &'static Theme {
    static T: OnceLock<Theme> = OnceLock::new();
    T.get_or_init(|| {
        Theme {
            fg: hex("#c6c6c6").unwrap(),
            dim: hex("#8a8d95").unwrap(),
            // Lighter than #4f5666, which on this background is hard to read.
            muted: hex("#6c717c").unwrap(),
            accent: hex("#4aa5f0").unwrap(),
            accent2: hex("#4dc4ff").unwrap(),
            ok: hex("#8cc265").unwrap(),
            ok2: hex("#a5e075").unwrap(),
            warn: hex("#d18f52").unwrap(),
            fail: hex("#e05561").unwrap(),
            info: hex("#42b3c2").unwrap(),
            magenta: hex("#c162de").unwrap(),
            border: hex("#3a3d45").unwrap(),
            border_hi: hex("#4aa5f0").unwrap(),
            surface: hex("#2a2a2a").unwrap(),
            surface2: hex("#33363e").unwrap(),
            sel: hex("#4a4d56").unwrap(),
        }
    })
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
