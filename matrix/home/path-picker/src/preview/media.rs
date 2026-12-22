// media — video and audio: what ffprobe says about the streams, the cover
// or a waveform for audio, and which stretches the player plays: 3 seconds
// from the start, 6 from the middle, 3 from the end (a clip of 12 seconds
// or less plays whole). The playing itself is player.rs.

use std::collections::HashMap;
use std::process::Command;
use std::time::Duration;

use ratatui::style::Style;
use ratatui::text::{Line, Span};
use serde::Deserialize;

use super::{Media, MediaKind, Preview, Request, kv, note, rows_left};
use crate::graphics::{Fit, Picture, cells_for};
use crate::util::{clock, have, run};

#[derive(Deserialize, Default, Debug)]
#[serde(default)]
pub struct Probe {
    pub format: Format,
    pub streams: Vec<Stream>,
}

#[derive(Deserialize, Default, Debug)]
#[serde(default)]
pub struct Format {
    pub duration: Option<String>,
    pub bit_rate: Option<String>,
    pub format_long_name: Option<String>,
    pub tags: HashMap<String, String>,
}

#[derive(Deserialize, Default, Debug)]
#[serde(default)]
pub struct Stream {
    pub codec_type: Option<String>,
    pub codec_name: Option<String>,
    pub profile: Option<String>,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub avg_frame_rate: Option<String>,
    pub r_frame_rate: Option<String>,
    pub pix_fmt: Option<String>,
    pub channels: Option<u32>,
    pub channel_layout: Option<String>,
    pub sample_rate: Option<String>,
    pub bit_rate: Option<String>,
    pub duration: Option<String>,
    pub nb_frames: Option<String>,
    pub disposition: HashMap<String, i64>,
    pub tags: HashMap<String, String>,
    pub side_data_list: Vec<HashMap<String, serde_json::Value>>,
}

impl Stream {
    fn is(&self, kind: &str) -> bool {
        self.codec_type.as_deref() == Some(kind)
    }

    fn attached_pic(&self) -> bool {
        self.disposition.get("attached_pic").copied().unwrap_or(0) == 1
    }

    fn rotation(&self) -> i64 {
        self.side_data_list
            .iter()
            .find_map(|d| d.get("rotation").and_then(|v| v.as_f64()))
            .map(|r| r.round() as i64)
            .or_else(|| self.tags.get("rotate").and_then(|r| r.parse().ok()))
            .unwrap_or(0)
    }

    fn fps(&self) -> Option<f64> {
        let r = self.avg_frame_rate.as_deref().filter(|r| *r != "0/0").or(self.r_frame_rate.as_deref())?;
        let (n, d) = r.split_once('/')?;
        let (n, d): (f64, f64) = (n.parse().ok()?, d.parse().ok()?);
        (d > 0.0 && n > 0.0).then_some(n / d)
    }

    fn lang(&self) -> Option<String> {
        self.tags.get("language").filter(|l| *l != "und").cloned()
    }
}

pub fn probe(path: &std::path::Path) -> Option<Probe> {
    if !have("ffprobe") {
        return None;
    }
    let mut cmd = Command::new("ffprobe");
    cmd.args(["-v", "error", "-print_format", "json", "-show_format", "-show_streams", "--"]).arg(path);
    let out = run(&mut cmd, Duration::from_secs(6), 8 * 1024 * 1024).ok()?;
    serde_json::from_slice(&out.stdout).ok()
}

fn duration(p: &Probe) -> f64 {
    p.format
        .duration
        .as_deref()
        .and_then(|d| d.parse().ok())
        .or_else(|| p.streams.iter().find_map(|s| s.duration.as_deref()?.parse().ok()))
        .unwrap_or(0.0)
}

/// The stretches to play, as (start, length) in seconds.
pub fn segments(d: f64) -> Vec<(f64, f64)> {
    if d <= 12.5 {
        return vec![(0.0, d.max(0.1))];
    }
    let mid = d / 2.0;
    vec![(0.0, 3.0), (mid - 3.0, 6.0), (d - 3.0, 3.0)]
}

fn bitrate(s: Option<&String>) -> Option<String> {
    let b: f64 = s?.parse().ok()?;
    Some(if b >= 1e6 { format!("{:.1} Mb/s", b / 1e6) } else { format!("{:.0} kb/s", b / 1e3) })
}

fn dim(text: String, t: &crate::config::Theme) -> Span<'static> {
    Span::styled(text, Style::new().fg(t.fg_dim))
}

pub fn video(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    let Some(pr) = probe(&req.path) else {
        p.head.push(note("ffprobe could not read this video", t));
        return;
    };
    let d = duration(&pr);
    let Some(v) = pr.streams.iter().find(|s| s.is("video") && !s.attached_pic()) else {
        // A "video" with no picture is audio (an .mp4 of a podcast).
        audio_from(req, p, pr);
        return;
    };
    let (mut w, mut h) = (v.width.unwrap_or(0), v.height.unwrap_or(0));
    if v.rotation().abs() % 180 == 90 {
        std::mem::swap(&mut w, &mut h);
    }
    let mut first = vec![Span::styled(format!("{w} × {h}"), Style::new().fg(t.fg))];
    let mut bits = vec![clock(d)];
    if let Some(c) = &v.codec_name {
        bits.push(c.clone());
    }
    if let Some(f) = v.fps() {
        bits.push(format!("{} fps", (f * 100.0).round() / 100.0));
    }
    if let Some(b) = bitrate(pr.format.bit_rate.as_ref()) {
        bits.push(b);
    }
    first.push(dim(format!("  {}", bits.join(" · ")), t));
    p.head.push(Line::from(first));
    let audio: Vec<String> = pr
        .streams
        .iter()
        .filter(|s| s.is("audio"))
        .map(|s| {
            let mut a = s.codec_name.clone().unwrap_or_default();
            if let Some(l) = &s.channel_layout {
                a.push(' ');
                a.push_str(l);
            }
            if let Some(l) = s.lang() {
                a.push_str(&format!(" ({l})"));
            }
            a
        })
        .collect();
    if !audio.is_empty() {
        p.head.push(kv("audio", audio.join(", "), t));
    }
    let subs: Vec<String> = pr
        .streams
        .iter()
        .filter(|s| s.is("subtitle"))
        .map(|s| s.lang().unwrap_or_else(|| s.codec_name.clone().unwrap_or_default()))
        .collect();
    if !subs.is_empty() {
        p.head.push(kv("subtitles", subs.join(", "), t));
    }
    if let Some(title) = pr.format.tags.get("title") {
        p.head.push(kv("title", title.clone(), t));
    }
    if let Some(f) = &pr.format.format_long_name {
        p.head.push(Line::from(vec![super::label("container", t), dim(f.clone(), t)]));
    }
    p.head.push(Line::raw(""));
    let fit = Fit { rows: rows_left(&req.fit, p.head.len(), 2), ..req.fit };
    let (cols, rows) = cells_for(w.max(1), h.max(1), fit);
    p.media = Some(Media {
        kind: MediaKind::Video,
        path: req.path.clone(),
        duration: d,
        segments: segments(d),
        has_audio: !audio.is_empty(),
        cols,
        rows,
    });
}

/// GIFs that move play like a video; true when this one does.
pub fn animated_gif(req: &Request, p: &mut Preview) -> bool {
    let Some(pr) = probe(&req.path) else { return false };
    let d = duration(&pr);
    let frames: u64 = pr.streams.first().and_then(|s| s.nb_frames.as_deref()?.parse().ok()).unwrap_or(0);
    if d < 0.05 && frames < 2 {
        return false;
    }
    let s = pr.streams.iter().find(|s| s.is("video"));
    let (w, h) = s.map(|s| (s.width.unwrap_or(1), s.height.unwrap_or(1))).unwrap_or((1, 1));
    p.head.push(Line::from(vec![
        Span::styled(format!("{w} × {h}"), Style::new().fg(req.theme.fg)),
        dim(format!("  animated GIF · {}", clock(d)), &req.theme),
    ]));
    p.head.push(Line::raw(""));
    let fit = Fit { rows: rows_left(&req.fit, p.head.len(), 2), ..req.fit };
    let (cols, rows) = cells_for(w, h, fit);
    p.media = Some(Media {
        kind: MediaKind::Video,
        path: req.path.clone(),
        duration: d,
        segments: segments(d),
        has_audio: false,
        cols,
        rows,
    });
    true
}

pub fn audio(req: &Request, p: &mut Preview) {
    match probe(&req.path) {
        Some(pr) => audio_from(req, p, pr),
        None => p.head.push(note("ffprobe could not read this file", &req.theme)),
    }
}

fn audio_from(req: &Request, p: &mut Preview, pr: Probe) {
    let t = &req.theme;
    let d = duration(&pr);
    let a = pr.streams.iter().find(|s| s.is("audio"));
    let tag = |k: &str| {
        pr.format
            .tags
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(k))
            .map(|(_, v)| v.clone())
            .or_else(|| a.and_then(|a| a.tags.iter().find(|(key, _)| key.eq_ignore_ascii_case(k)).map(|(_, v)| v.clone())))
    };
    for (l, k) in [("title", "title"), ("artist", "artist"), ("album", "album"), ("year", "date"), ("genre", "genre"), ("track", "track")] {
        if let Some(v) = tag(k) {
            p.head.push(kv(l, v, t));
        }
    }
    let mut bits = vec![clock(d)];
    if let Some(a) = a {
        if let Some(c) = &a.codec_name {
            bits.push(c.clone());
        }
        if let Some(sr) = a.sample_rate.as_deref().and_then(|s| s.parse::<f64>().ok()) {
            bits.push(format!("{} kHz", sr / 1000.0));
        }
        match (a.channel_layout.as_deref(), a.channels) {
            (Some(l), _) => bits.push(l.to_string()),
            (None, Some(c)) => bits.push(format!("{c} ch")),
            _ => {}
        }
        if let Some(b) = bitrate(a.bit_rate.as_ref().or(pr.format.bit_rate.as_ref())) {
            bits.push(b);
        }
    }
    p.head.push(kv("sound", bits.join(" · "), t));
    p.head.push(Line::raw(""));

    // The cover when the file has one, otherwise the shape of the sound.
    let has_cover = pr.streams.iter().any(|s| s.attached_pic());
    let max_rows = rows_left(&req.fit, p.head.len(), 3);
    let fit = Fit { rows: if has_cover { max_rows.min((req.fit.rows / 2).max(4)) } else { max_rows.min(6) }, ..req.fit };
    let (pw, ph) = (fit.cols as u32 * fit.cell_w as u32, fit.rows as u32 * fit.cell_h as u32);
    if have("ffmpeg") {
        let mut cmd = Command::new("ffmpeg");
        cmd.args(["-nostdin", "-hide_banner", "-loglevel", "error"]);
        if has_cover {
            cmd.arg("-i").arg(&req.path).args(["-map", "0:v:0", "-frames:v", "1", "-f", "image2pipe", "-c:v", "png", "-"]);
        } else if d > 0.0 && d < 1200.0 {
            let [r, g, b] = t.accent_hex;
            cmd.arg("-i")
                .arg(&req.path)
                .arg("-filter_complex")
                .arg(format!(
                    "aformat=channel_layouts=mono,showwavespic=s={pw}x{ph}:scale=sqrt:colors=0x{r:02x}{g:02x}{b:02x}"
                ))
                .args(["-frames:v", "1", "-f", "image2pipe", "-c:v", "png", "-"]);
        }
        if (has_cover || (d > 0.0 && d < 1200.0))
            && let Ok(out) = run(&mut cmd, Duration::from_secs(12), 64 * 1024 * 1024)
            && let Some(img) = super::image::decode_png(&out.stdout)
        {
            p.picture = Some(Picture::new(&img, fit));
        }
    }
    p.media = Some(Media {
        kind: MediaKind::Audio,
        path: req.path.clone(),
        duration: d,
        segments: segments(d),
        has_audio: a.is_some(),
        cols: 0,
        rows: 0,
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stretches() {
        assert_eq!(segments(10.0), vec![(0.0, 10.0)]);
        assert_eq!(segments(100.0), vec![(0.0, 3.0), (47.0, 6.0), (97.0, 3.0)]);
    }

    #[test]
    fn probe_json() {
        let j = r#"{"streams":[{"codec_type":"video","codec_name":"h264","width":1920,"height":1080,
            "avg_frame_rate":"30000/1001","side_data_list":[{"rotation":-90}]},
            {"codec_type":"audio","codec_name":"aac","channel_layout":"stereo","tags":{"language":"eng"}}],
            "format":{"duration":"62.5","bit_rate":"4500000","tags":{"title":"x"}}}"#;
        let p: Probe = serde_json::from_str(j).unwrap();
        assert_eq!(duration(&p), 62.5);
        assert_eq!(p.streams[0].rotation(), -90);
        assert!((p.streams[0].fps().unwrap() - 29.97).abs() < 0.01);
        assert_eq!(p.streams[1].lang().as_deref(), Some("eng"));
    }
}
