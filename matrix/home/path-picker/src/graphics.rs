// graphics — pictures in the terminal.
//
// Ghostty (like kitty and WezTerm) speaks the kitty graphics protocol: a
// picture goes over as PNG and is placed at a cell, scaled to a given number
// of columns and rows. A popup takes it off the screen while it is open
// (ui.rs), so nothing is ever drawn over a picture. Two image ids take
// turns, so a new frame is on screen before the old one is removed: video
// plays without flicker.
//
// The tiles view's pictures (Tiles, below) are many at once: each is sent
// once and kept by the terminal under an id of its own, then placed wherever
// its tile is.
//
// Anywhere else (inside tmux, say) a picture is drawn with half blocks: two
// pixels per cell, in true color.

use std::collections::HashMap;
use std::io::Write;

use base64::Engine as _;
use image::{ImageEncoder, RgbaImage};
use ratatui::buffer::Buffer;
use ratatui::layout::Rect;
use ratatui::style::Color;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Protocol {
    Kitty,
    Blocks,
}

pub fn detect() -> Protocol {
    match std::env::var("MATRIX_PICKER_GRAPHICS").as_deref() {
        Ok("kitty") => return Protocol::Kitty,
        Ok("blocks") | Ok("none") => return Protocol::Blocks,
        _ => {}
    }
    if std::env::var_os("TMUX").is_some() {
        return Protocol::Blocks;
    }
    let term = std::env::var("TERM").unwrap_or_default();
    let prog = std::env::var("TERM_PROGRAM").unwrap_or_default();
    if term.contains("kitty")
        || term.contains("ghostty")
        || prog.eq_ignore_ascii_case("ghostty")
        || prog == "WezTerm"
        || std::env::var_os("KITTY_WINDOW_ID").is_some()
    {
        Protocol::Kitty
    } else {
        Protocol::Blocks
    }
}

/// One cell's size in pixels, from the terminal (Ghostty reports it).
pub fn cell_size() -> (u16, u16) {
    match crossterm::terminal::window_size() {
        Ok(w) if w.width > 0 && w.height > 0 && w.columns > 0 && w.rows > 0 => {
            ((w.width / w.columns).max(1), (w.height / w.rows).max(1))
        }
        _ => (10, 22),
    }
}

/// How a picture is sized: the cells it may use, and their pixel size.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Fit {
    pub cols: u16,
    pub rows: u16,
    pub cell_w: u16,
    pub cell_h: u16,
    pub proto_kitty: bool,
}

/// A picture ready to show: PNG (base64) for the kitty protocol, or the
/// pixels for half blocks, already sized to `cols` x `rows` cells.
#[derive(Clone, Debug)]
pub struct Picture {
    /// Changes whenever the content does.
    pub id: u64,
    pub cols: u16,
    pub rows: u16,
    pub png_b64: Option<String>,
    pub blocks: Option<RgbaImage>,
}

static NEXT_ID: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);

/// The cells a `w` x `h` image takes when fitted into `fit`, keeping its
/// shape. Small pictures are not blown up past twice their size.
pub fn cells_for(w: u32, h: u32, fit: Fit) -> (u16, u16) {
    let (cw, ch) = (fit.cell_w.max(1) as f64, fit.cell_h.max(1) as f64);
    let max_w = fit.cols as f64 * cw;
    let max_h = fit.rows as f64 * ch;
    let (w, h) = (w.max(1) as f64, h.max(1) as f64);
    let scale = (max_w / w).min(max_h / h).min(2.0);
    let cols = ((w * scale) / cw).round().clamp(1.0, fit.cols.max(1) as f64) as u16;
    let rows = ((h * scale) / ch).round().clamp(1.0, fit.rows.max(1) as f64) as u16;
    (cols, rows)
}

impl Picture {
    pub fn new(img: &RgbaImage, fit: Fit) -> Picture {
        let (cols, rows) = cells_for(img.width(), img.height(), fit);
        let id = NEXT_ID.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        if fit.proto_kitty {
            // Never send more pixels than the cells can show.
            let max_w = cols as u32 * fit.cell_w as u32;
            let max_h = rows as u32 * fit.cell_h as u32;
            let scaled;
            let src = if img.width() > max_w || img.height() > max_h {
                scaled = image::imageops::thumbnail(img, max_w.max(1), max_h.max(1));
                &scaled
            } else {
                img
            };
            Picture { id, cols, rows, png_b64: Some(png_base64(src)), blocks: None }
        } else {
            let px = image::imageops::resize(
                img,
                cols as u32,
                rows as u32 * 2,
                image::imageops::FilterType::Triangle,
            );
            Picture { id, cols, rows, png_b64: None, blocks: Some(px) }
        }
    }

    /// A video frame: RGB pixels, shown stretched over `cols` x `rows` cells
    /// (the terminal scales a kitty picture; half blocks are resized here).
    pub fn from_rgb(width: u32, height: u32, rgb: Vec<u8>, cols: u16, rows: u16, kitty: bool) -> Option<Picture> {
        let img = image::RgbImage::from_raw(width, height, rgb)?;
        let id = NEXT_ID.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        if kitty {
            let mut png = Vec::with_capacity((width * height) as usize);
            // Default compression with the Sub filter: about a third the
            // bytes of the fastest setting, for ~2 ms a frame.
            let enc = image::codecs::png::PngEncoder::new_with_quality(
                &mut png,
                image::codecs::png::CompressionType::Default,
                image::codecs::png::FilterType::Sub,
            );
            enc.write_image(img.as_raw(), width, height, image::ExtendedColorType::Rgb8).ok()?;
            Some(Picture {
                id,
                cols,
                rows,
                png_b64: Some(base64::engine::general_purpose::STANDARD.encode(png)),
                blocks: None,
            })
        } else {
            let rgba = image::DynamicImage::ImageRgb8(img).to_rgba8();
            let px = if rgba.width() == cols as u32 && rgba.height() == rows as u32 * 2 {
                rgba
            } else {
                image::imageops::resize(&rgba, cols as u32, rows as u32 * 2, image::imageops::FilterType::Triangle)
            };
            Some(Picture { id, cols, rows, png_b64: None, blocks: Some(px) })
        }
    }
}

fn png_base64(img: &RgbaImage) -> String {
    let mut png = Vec::new();
    // Made once per picture on a worker thread: small beats fast here.
    let enc = image::codecs::png::PngEncoder::new_with_quality(
        &mut png,
        image::codecs::png::CompressionType::Default,
        image::codecs::png::FilterType::Adaptive,
    );
    let _ = enc.write_image(img.as_raw(), img.width(), img.height(), image::ExtendedColorType::Rgba8);
    base64::engine::general_purpose::STANDARD.encode(png)
}

/// Draws a half-block picture into the buffer.
pub fn draw_blocks(buf: &mut Buffer, area: Rect, px: &RgbaImage, bg: Color) {
    let bg = match bg {
        Color::Rgb(r, g, b) => [r, g, b],
        _ => [0, 0, 0],
    };
    let blend = |p: &image::Rgba<u8>| {
        let a = p[3] as u16;
        let mix = |c: u8, b: u8| ((c as u16 * a + b as u16 * (255 - a)) / 255) as u8;
        Color::Rgb(mix(p[0], bg[0]), mix(p[1], bg[1]), mix(p[2], bg[2]))
    };
    for y in 0..area.height.min((px.height() / 2) as u16) {
        for x in 0..area.width.min(px.width() as u16) {
            let top = px.get_pixel(x as u32, y as u32 * 2);
            let bottom = px.get_pixel(x as u32, y as u32 * 2 + 1);
            if let Some(cell) = buf.cell_mut((area.x + x, area.y + y)) {
                cell.set_symbol("▀").set_fg(blend(top)).set_bg(blend(bottom));
            }
        }
    }
}

// --------------------------------------------------------------- kitty

const IDS: [u32; 2] = [4_242_001, 4_242_002];

/// What is on screen through the kitty protocol, so each frame only sends
/// what changed.
#[derive(Default)]
pub struct Kitty {
    shown: Option<(u64, Rect, usize)>,
    turn: usize,
    /// After a resize: remove both ids before placing anything again.
    stale: bool,
}

impl Kitty {
    /// Puts `pic` at `rect` (or removes what is shown, for None).
    pub fn sync(&mut self, out: &mut impl Write, want: Option<(&Picture, Rect)>) -> std::io::Result<()> {
        if self.stale {
            self.stale = false;
            Self::clear_all(out)?;
        }
        match want {
            Some((pic, rect)) => {
                if let Some((id, r, _)) = self.shown
                    && id == pic.id
                    && r == rect
                {
                    return Ok(());
                }
                let Some(b64) = &pic.png_b64 else { return Ok(()) };
                let slot = self.turn;
                self.turn = 1 - self.turn;
                write!(out, "\x1b7\x1b[{};{}H", rect.y + 1, rect.x + 1)?;
                let bytes = b64.as_bytes();
                let mut chunks = bytes.chunks(4096).peekable();
                let mut first = true;
                while let Some(chunk) = chunks.next() {
                    let more = if chunks.peek().is_some() { 1 } else { 0 };
                    if first {
                        write!(
                            out,
                            "\x1b_Ga=T,f=100,t=d,i={},p=1,c={},r={},C=1,q=2,m={};",
                            IDS[slot], rect.width, rect.height, more
                        )?;
                        first = false;
                    } else {
                        write!(out, "\x1b_Gm={more};")?;
                    }
                    out.write_all(chunk)?;
                    out.write_all(b"\x1b\\")?;
                }
                if let Some((_, _, old)) = self.shown
                    && old != slot
                {
                    write!(out, "\x1b_Ga=d,d=I,i={},q=2\x1b\\", IDS[old])?;
                }
                out.write_all(b"\x1b8")?;
                self.shown = Some((pic.id, rect, slot));
            }
            None => {
                if self.shown.take().is_some() {
                    for id in IDS {
                        write!(out, "\x1b_Ga=d,d=I,i={id},q=2\x1b\\")?;
                    }
                }
            }
        }
        Ok(())
    }

    /// The window changed size: whatever is shown is placed again.
    pub fn forget(&mut self) {
        self.shown = None;
        self.stale = true;
    }

    pub fn clear_all(out: &mut impl Write) -> std::io::Result<()> {
        for id in IDS {
            write!(out, "\x1b_Ga=d,d=I,i={id},q=2\x1b\\")?;
        }
        // The tiles' pictures too: every id in their range.
        write!(out, "\x1b_Ga=d,d=R,x={},y={},q=2\x1b\\", TILE_IDS.start, TILE_IDS.end)?;
        Ok(())
    }
}

// --------------------------------------------------------------- tiles

/// The ids the tiles' pictures take turns with.
const TILE_IDS: std::ops::Range<u32> = 4_300_000..4_400_000;
/// How many pictures the terminal is asked to keep for the tiles.
const TILE_KEEP: usize = 400;

/// The tiles view's pictures through the kitty protocol. Each picture is
/// sent once; then only its place changes. A picture whose tile scrolled
/// away is taken off the screen but kept, so scrolling back costs nothing,
/// and the oldest are let go when there are many.
#[derive(Default)]
pub struct Tiles {
    /// Picture id → (its id at the terminal, the frame it was last shown).
    sent: HashMap<u64, (u32, u64)>,
    /// Terminal id → where it is placed now.
    placed: HashMap<u32, Rect>,
    next: u32,
    frame: u64,
}

impl Tiles {
    pub fn sync(&mut self, out: &mut impl Write, want: &[(&Picture, Rect)]) -> std::io::Result<()> {
        self.frame += 1;
        let mut now: HashMap<u32, Rect> = HashMap::new();
        for (pic, rect) in want {
            let Some(b64) = &pic.png_b64 else { continue };
            let id = match self.sent.get_mut(&pic.id) {
                Some(e) => {
                    e.1 = self.frame;
                    e.0
                }
                None => {
                    let id = TILE_IDS.start + self.next % (TILE_IDS.end - TILE_IDS.start);
                    self.next = self.next.wrapping_add(1);
                    // Sent, not shown: a=t.
                    let mut chunks = b64.as_bytes().chunks(4096).peekable();
                    let mut first = true;
                    while let Some(chunk) = chunks.next() {
                        let more = u8::from(chunks.peek().is_some());
                        if first {
                            write!(out, "\x1b_Ga=t,f=100,t=d,i={id},q=2,m={more};")?;
                            first = false;
                        } else {
                            write!(out, "\x1b_Gm={more};")?;
                        }
                        out.write_all(chunk)?;
                        out.write_all(b"\x1b\\")?;
                    }
                    self.sent.insert(pic.id, (id, self.frame));
                    id
                }
            };
            // Placing it again under the same placement id moves it.
            if self.placed.get(&id) != Some(rect) {
                write!(
                    out,
                    "\x1b7\x1b[{};{}H\x1b_Ga=p,i={id},p=1,c={},r={},C=1,q=2\x1b\\\x1b8",
                    rect.y + 1,
                    rect.x + 1,
                    rect.width,
                    rect.height
                )?;
            }
            now.insert(id, *rect);
        }
        for id in self.placed.keys().filter(|id| !now.contains_key(id)) {
            // The placement goes; the picture stays at the terminal.
            write!(out, "\x1b_Ga=d,d=i,i={id},q=2\x1b\\")?;
        }
        self.placed = now;
        if self.sent.len() > TILE_KEEP {
            let mut old: Vec<(u64, u32, u64)> = self
                .sent
                .iter()
                .filter(|(_, (id, _))| !self.placed.contains_key(id))
                .map(|(pic, (id, at))| (*pic, *id, *at))
                .collect();
            old.sort_by_key(|(_, _, at)| *at);
            for (pic, id, _) in old.into_iter().take(self.sent.len() - TILE_KEEP) {
                write!(out, "\x1b_Ga=d,d=I,i={id},q=2\x1b\\")?;
                self.sent.remove(&pic);
            }
        }
        Ok(())
    }

    /// The window changed size: the terminal dropped the placements.
    pub fn forget(&mut self) {
        self.placed.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fitting_keeps_shape() {
        let fit = Fit { cols: 80, rows: 20, cell_w: 10, cell_h: 20, proto_kitty: true };
        // 1600x900 into 800x400 px: height-bound, 711x400 -> 71x20 cells.
        assert_eq!(cells_for(1600, 900, fit), (71, 20));
        // A 32x32 icon is shown at most twice its size: 64x64 -> 6x3 cells.
        assert_eq!(cells_for(32, 32, fit), (6, 3));
    }

    #[test]
    fn tiles_send_once_and_move() {
        let img = RgbaImage::new(4, 4);
        let fit = Fit { cols: 4, rows: 2, cell_w: 10, cell_h: 20, proto_kitty: true };
        let (a, b) = (Picture::new(&img, fit), Picture::new(&img, fit));
        let mut t = Tiles::default();
        let mut out = Vec::new();
        let (r1, r2) = (Rect::new(0, 0, 4, 2), Rect::new(10, 0, 4, 2));
        t.sync(&mut out, &[(&a, r1), (&b, r2)]).unwrap();
        let s = String::from_utf8_lossy(&out).to_string();
        assert_eq!(s.matches("a=t,").count(), 2);
        assert_eq!(s.matches("a=p,").count(), 2);
        // Scrolled: a moves, b leaves; nothing is sent again.
        out.clear();
        t.sync(&mut out, &[(&a, r2)]).unwrap();
        let s = String::from_utf8_lossy(&out).to_string();
        assert!(!s.contains("a=t,"));
        assert_eq!(s.matches("a=p,").count(), 1);
        assert_eq!(s.matches("a=d,d=i,").count(), 1);
        // Same places: nothing at all.
        out.clear();
        t.sync(&mut out, &[(&a, r2)]).unwrap();
        assert!(out.is_empty());
    }

    #[test]
    fn kitty_sends_once_and_alternates() {
        let img = RgbaImage::new(4, 4);
        let fit = Fit { cols: 4, rows: 2, cell_w: 10, cell_h: 20, proto_kitty: true };
        let pic = Picture::new(&img, fit);
        let mut k = Kitty::default();
        let mut out = Vec::new();
        let r = Rect::new(2, 3, pic.cols, pic.rows);
        k.sync(&mut out, Some((&pic, r))).unwrap();
        let s = String::from_utf8_lossy(&out).to_string();
        assert!(s.contains("a=T,f=100"));
        assert!(s.contains("\x1b[4;3H"));
        out.clear();
        k.sync(&mut out, Some((&pic, r))).unwrap();
        assert!(out.is_empty(), "the same picture is not sent twice");
        let pic2 = Picture::new(&img, fit);
        k.sync(&mut out, Some((&pic2, r))).unwrap();
        let s = String::from_utf8_lossy(&out).to_string();
        assert!(s.contains(&format!("i={}", IDS[1])));
        assert!(s.contains(&format!("a=d,d=I,i={}", IDS[0])));
    }
}
