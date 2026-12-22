// image — pictures: decoded here (JPEG, PNG, GIF, WebP, BMP, TIFF, …) and
// turned upright from their EXIF orientation, with the camera's details;
// SVG through rsvg-convert; HEIC, AVIF, JPEG XL, camera raw and PSD through
// ImageMagick (or ffmpeg). Fonts are shown as a sample line.

use std::io::BufReader;
use std::process::Command;
use std::time::Duration;

use image::{DynamicImage, ImageDecoder, ImageReader, RgbaImage};
use ratatui::style::Style;
use ratatui::text::{Line, Span};

use super::{Preview, Request, kv, note, rows_left};
use crate::graphics::{Fit, Picture};
use crate::util::{have, run};

fn picture_fit(req: &Request, used: usize, after: usize) -> Fit {
    Fit { rows: rows_left(&req.fit, used, after), ..req.fit }
}

fn pixels(fit: &Fit) -> (u32, u32) {
    (fit.cols as u32 * fit.cell_w as u32, fit.rows as u32 * fit.cell_h as u32)
}

pub fn decode_png(bytes: &[u8]) -> Option<RgbaImage> {
    image::load_from_memory(bytes).ok().map(|i| i.to_rgba8())
}

/// The camera's details, as "label value" lines.
fn exif_lines(path: &std::path::Path, t: &crate::config::Theme) -> Vec<Line<'static>> {
    let Ok(file) = std::fs::File::open(path) else { return Vec::new() };
    let Ok(ex) = exif::Reader::new().read_from_container(&mut BufReader::new(file)) else {
        return Vec::new();
    };
    let get = |tag: exif::Tag| {
        ex.get_field(tag, exif::In::PRIMARY)
            .map(|f| f.display_value().with_unit(&ex).to_string().trim_matches('"').trim().to_string())
            .filter(|s| !s.is_empty())
    };
    let mut out = Vec::new();
    let camera = [get(exif::Tag::Make), get(exif::Tag::Model)]
        .into_iter()
        .flatten()
        .collect::<Vec<_>>()
        .join(" ");
    if !camera.is_empty() {
        out.push(kv("camera", camera, t));
    }
    if let Some(l) = get(exif::Tag::LensModel) {
        out.push(kv("lens", l, t));
    }
    let shot: Vec<String> = [
        get(exif::Tag::FNumber),
        get(exif::Tag::ExposureTime),
        get(exif::Tag::PhotographicSensitivity).map(|i| format!("ISO {i}")),
        get(exif::Tag::FocalLength),
    ]
    .into_iter()
    .flatten()
    .collect();
    if !shot.is_empty() {
        out.push(kv("shot", shot.join(" · "), t));
    }
    if let Some(d) = get(exif::Tag::DateTimeOriginal) {
        out.push(kv("taken", d, t));
    }
    if let (Some(lat), Some(lon)) = (get(exif::Tag::GPSLatitude), get(exif::Tag::GPSLongitude)) {
        let lr = get(exif::Tag::GPSLatitudeRef).unwrap_or_default();
        let or = get(exif::Tag::GPSLongitudeRef).unwrap_or_default();
        out.push(kv("place", format!("{lat} {lr}, {lon} {or}"), t));
    }
    out
}

pub fn raster(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    let reader = match ImageReader::open(&req.path).and_then(|r| r.with_guessed_format()) {
        Ok(r) => r,
        Err(e) => {
            p.head.push(note(format!("cannot open: {e}"), t));
            return;
        }
    };
    let format = reader.format();
    // An animated GIF plays like a short video.
    if format == Some(image::ImageFormat::Gif) && super::media::animated_gif(req, p) {
        return;
    }
    let decoded = reader.into_decoder().and_then(|mut d| {
        let orientation = d.orientation().ok();
        let dims = d.dimensions();
        let color = format!("{:?}", d.color_type());
        let mut img = DynamicImage::from_decoder(d)?;
        if let Some(o) = orientation {
            img.apply_orientation(o);
        }
        Ok((img, dims, color))
    });
    let (img, (w, h), color) = match decoded {
        Ok(x) => x,
        Err(_) => {
            // The name said image, the decoder disagrees: try ImageMagick.
            magick(req, p);
            return;
        }
    };
    let fmt = format.map(|f| format!("{f:?}").to_uppercase()).unwrap_or_else(|| "image".into());
    let mp = (w as f64 * h as f64) / 1e6;
    let mut info = vec![
        Span::styled(format!("{w} × {h}"), Style::new().fg(t.fg)),
        Span::styled(format!("  {fmt} · {color}"), Style::new().fg(t.fg_dim)),
    ];
    if mp >= 1.0 {
        info.push(Span::styled(format!(" · {mp:.1} MP"), Style::new().fg(t.fg_dim)));
    }
    p.head.push(Line::from(info));
    p.head.extend(exif_lines(&req.path, t));
    p.head.push(Line::raw(""));
    let fit = picture_fit(req, p.head.len(), 0);
    let (pw, ph) = pixels(&fit);
    // thumbnail() is a fast box filter: right for shrinking a photo.
    let small = if img.width() > pw || img.height() > ph { img.thumbnail(pw, ph) } else { img };
    p.picture = Some(Picture::new(&small.to_rgba8(), fit));
}

pub fn svg(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    p.head.push(Line::raw(""));
    let fit = picture_fit(req, p.head.len(), 0);
    let (pw, ph) = pixels(&fit);
    if have("rsvg-convert") {
        let mut cmd = Command::new("rsvg-convert");
        cmd.arg("--keep-aspect-ratio")
            .arg(format!("--width={pw}"))
            .arg(format!("--height={ph}"))
            .arg("--")
            .arg(&req.path);
        if let Ok(out) = run(&mut cmd, Duration::from_secs(8), 64 * 1024 * 1024)
            && let Some(img) = decode_png(&out.stdout)
        {
            p.picture = Some(Picture::new(&img, fit));
            return;
        }
    }
    p.head.push(note("could not draw this SVG", t));
    super::text::text(req, p);
}

/// ImageMagick (or ffmpeg) turns what the decoder here cannot read into PNG.
pub fn magick(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    let first = format!("{}[0]", req.path.display());
    if have("magick") {
        let mut cmd = Command::new("magick");
        cmd.args(["identify", "-ping", "-format", "%w %h %m\n", &first]);
        if let Ok(out) = run(&mut cmd, Duration::from_secs(5), 4096) {
            let s = String::from_utf8_lossy(&out.stdout);
            let mut it = s.split_whitespace();
            if let (Some(w), Some(h), Some(m)) = (it.next(), it.next(), it.next()) {
                p.head.push(Line::from(vec![
                    Span::styled(format!("{w} × {h}"), Style::new().fg(t.fg)),
                    Span::styled(format!("  {m}"), Style::new().fg(t.fg_dim)),
                ]));
            }
        }
    }
    p.head.extend(exif_lines(&req.path, t));
    p.head.push(Line::raw(""));
    let fit = picture_fit(req, p.head.len(), 0);
    let (pw, ph) = pixels(&fit);
    if have("magick") {
        let mut cmd = Command::new("magick");
        cmd.arg(&first)
            .args(["-auto-orient", "-thumbnail"])
            .arg(format!("{pw}x{ph}>"))
            .args(["-strip", "png:-"]);
        if let Ok(out) = run(&mut cmd, Duration::from_secs(15), 128 * 1024 * 1024)
            && let Some(img) = decode_png(&out.stdout)
        {
            p.picture = Some(Picture::new(&img, fit));
            return;
        }
    }
    if have("ffmpeg") {
        let mut cmd = Command::new("ffmpeg");
        cmd.args(["-nostdin", "-hide_banner", "-loglevel", "error", "-i"])
            .arg(&req.path)
            .args(["-frames:v", "1", "-vf"])
            .arg(format!("scale='min({pw},iw)':-2"))
            .args(["-f", "image2pipe", "-c:v", "png", "-"]);
        if let Ok(out) = run(&mut cmd, Duration::from_secs(15), 128 * 1024 * 1024)
            && let Some(img) = decode_png(&out.stdout)
        {
            p.picture = Some(Picture::new(&img, fit));
            return;
        }
    }
    p.head.push(note("no tool here could draw this picture", t));
}

/// A font: its names, and a sample drawn with it.
pub fn font(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    if have("fc-scan") {
        let mut cmd = Command::new("fc-scan");
        cmd.arg("--format")
            .arg("%{family[0]}\t%{style[0]}\t%{fontformat}\t%{fontversion}\n")
            .arg(&req.path);
        if let Ok(out) = run(&mut cmd, Duration::from_secs(4), 64 * 1024) {
            let s = String::from_utf8_lossy(&out.stdout);
            for (i, line) in s.lines().take(6).enumerate() {
                let f: Vec<&str> = line.split('\t').collect();
                if f.len() >= 3 {
                    if i == 0 {
                        p.head.push(kv("family", f[0].to_string(), t));
                        p.head.push(kv("style", f[1].to_string(), t));
                        p.head.push(kv("format", f[2].to_string(), t));
                    } else {
                        p.head.push(kv("also", format!("{} {}", f[0], f[1]), t));
                    }
                }
            }
        }
    }
    p.head.push(Line::raw(""));
    if !have("magick") {
        return;
    }
    let fit = picture_fit(req, p.head.len(), 0);
    let (pw, _) = pixels(&fit);
    let [r, g, b] = t.fg_hex;
    let sample = "Aa Bb Cc Ğğ Şş İı Öö Üü Çç\nThe quick brown fox jumps\nover the lazy dog 0123456789\n!@#$%&*()[]{}<>/\\|=+-~";
    let mut cmd = Command::new("magick");
    cmd.args(["-background", "none", "-fill"])
        .arg(format!("#{r:02x}{g:02x}{b:02x}"))
        .arg("-font")
        .arg(&req.path)
        .args(["-size"])
        .arg(format!("{pw}x"))
        .arg(format!("caption:{sample}"))
        .arg("png:-");
    if let Ok(out) = run(&mut cmd, Duration::from_secs(8), 32 * 1024 * 1024)
        && let Some(img) = decode_png(&out.stdout)
    {
        p.picture = Some(Picture::new(&img, fit));
    }
}
