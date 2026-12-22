// player — plays the focused video or audio in the preview: 3 seconds from
// the start, 6 from the middle, 3 from the end, round and round.
//
// Video: ffmpeg decodes each stretch small (12 frames a second, sized to the
// pane) and a thread here paces the frames out to the screen as pictures.
// Sound (audio files, and videos when sound is on): mpv plays the same
// stretches as one EDL timeline, with no window and no terminal. Both start
// over together on every round, so they stay in step. Everything stops the
// moment the focus moves (or the picker closes: the children die with it).

use std::io::Read;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crossbeam_channel::Sender;

use crate::app::AppEvent;
use crate::graphics::{Fit, Picture};
use crate::preview::{Media, MediaKind};
use crate::util::{die_with_parent, have};

const FPS: u32 = 12;

pub struct Frame {
    pub seq: u64,
    pub picture: Picture,
    pub segment: usize,
    pub at: f64,
}

pub struct Player {
    pub seq: u64,
    pub media: Media,
    pub started: Instant,
    cancel: Arc<AtomicBool>,
    children: Arc<Mutex<Vec<Child>>>,
}

/// mpv's EDL: each stretch as `%len%path,start,length`, so any name works.
pub fn edl(path: &std::path::Path, segments: &[(f64, f64)]) -> String {
    let p = path.display().to_string();
    let parts: Vec<String> = segments
        .iter()
        .map(|(s, l)| format!("%{}%{p},{s:.3},{l:.3}", p.len()))
        .collect();
    format!("edl://{}", parts.join(";"))
}

fn spawn_mpv(media: &Media) -> Option<Child> {
    if !have("mpv") {
        return None;
    }
    let mut cmd = Command::new("mpv");
    cmd.args([
        "--no-config",
        "--no-video",
        "--no-terminal",
        "--really-quiet",
        "--audio-display=no",
        "--loop-file=inf",
        "--force-window=no",
    ])
    .arg(edl(&media.path, &media.segments))
    .stdin(Stdio::null())
    .stdout(Stdio::null())
    .stderr(Stdio::null());
    die_with_parent(&mut cmd);
    cmd.spawn().ok()
}

impl Player {
    pub fn start(media: Media, seq: u64, fit: Fit, sound: bool, tx: Sender<AppEvent>) -> Player {
        let cancel = Arc::new(AtomicBool::new(false));
        let children: Arc<Mutex<Vec<Child>>> = Arc::new(Mutex::new(Vec::new()));
        let started = Instant::now();
        let play_sound = sound && media.has_audio;
        match media.kind {
            MediaKind::Audio => {
                if play_sound && let Some(c) = spawn_mpv(&media) {
                    children.lock().unwrap().push(c);
                }
            }
            MediaKind::Video => {
                let (m, cancel, children) = (media.clone(), cancel.clone(), children.clone());
                std::thread::Builder::new()
                    .name("video".into())
                    .spawn(move || video_loop(m, seq, fit, play_sound, cancel, children, tx))
                    .ok();
            }
        }
        Player { seq, media, started, cancel, children }
    }

    /// Where the sound is now (audio only): the stretch and the second in it.
    pub fn position(&self) -> (usize, f64) {
        let total: f64 = self.media.segments.iter().map(|s| s.1).sum();
        if total <= 0.0 {
            return (0, 0.0);
        }
        let mut t = self.started.elapsed().as_secs_f64() % total;
        for (i, (_, len)) in self.media.segments.iter().enumerate() {
            if t < *len {
                return (i, t);
            }
            t -= len;
        }
        (self.media.segments.len() - 1, 0.0)
    }
}

impl Drop for Player {
    fn drop(&mut self) {
        self.cancel.store(true, Ordering::Relaxed);
        for mut c in self.children.lock().unwrap().drain(..) {
            let _ = c.kill();
            let _ = c.wait();
        }
    }
}

fn even(n: u32) -> u32 {
    (n.max(2)) & !1
}

fn video_loop(
    media: Media,
    seq: u64,
    fit: Fit,
    sound: bool,
    cancel: Arc<AtomicBool>,
    children: Arc<Mutex<Vec<Child>>>,
    tx: Sender<AppEvent>,
) {
    if !have("ffmpeg") {
        return;
    }
    // Frames are decoded at most 480 wide and stretched to the cells by the
    // terminal: plenty for a preview, and light on the terminal.
    let cells_w = media.cols.max(1) as u32 * fit.cell_w as u32;
    let cells_h = media.rows.max(1) as u32 * fit.cell_h as u32;
    let scale = (480.0 / cells_w as f64).min(1.0);
    let (fw, fh) = if fit.proto_kitty {
        (even((cells_w as f64 * scale) as u32), even((cells_h as f64 * scale) as u32))
    } else {
        (media.cols.max(1) as u32, media.rows.max(1) as u32 * 2)
    };
    let frame_bytes = (fw * fh * 3) as usize;
    while !cancel.load(Ordering::Relaxed) {
        // A new round: the sound starts over with the picture.
        if sound {
            let mut ch = children.lock().unwrap();
            for mut c in ch.drain(..) {
                let _ = c.kill();
                let _ = c.wait();
            }
            if let Some(c) = spawn_mpv(&media) {
                ch.push(c);
            }
        }
        for (si, (start, len)) in media.segments.iter().enumerate() {
            if cancel.load(Ordering::Relaxed) {
                return;
            }
            let mut cmd = Command::new("ffmpeg");
            cmd.args(["-nostdin", "-hide_banner", "-loglevel", "error", "-ss"])
                .arg(format!("{start:.3}"))
                .arg("-t")
                .arg(format!("{len:.3}"))
                .arg("-i")
                .arg(&media.path)
                .args(["-an", "-sn", "-vf"])
                .arg(format!("fps={FPS},scale={fw}:{fh}:flags=fast_bilinear"))
                .args(["-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"])
                .stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::null());
            die_with_parent(&mut cmd);
            let Ok(mut child) = cmd.spawn() else { return };
            let mut out = child.stdout.take().unwrap();
            let seg_start = Instant::now();
            let mut k = 0u32;
            let mut buf = vec![0u8; frame_bytes];
            loop {
                if cancel.load(Ordering::Relaxed) {
                    let _ = child.kill();
                    let _ = child.wait();
                    return;
                }
                if out.read_exact(&mut buf).is_err() {
                    break;
                }
                let Some(picture) = Picture::from_rgb(fw, fh, buf.clone(), media.cols, media.rows, fit.proto_kitty) else { break };
                let due = seg_start + Duration::from_secs_f64(k as f64 / FPS as f64);
                let now = Instant::now();
                if due > now {
                    std::thread::sleep(due - now);
                } else if now - due > Duration::from_millis(250) {
                    // Behind (a slow decode): drop this frame, keep the pace.
                    k += 1;
                    continue;
                }
                let at = k as f64 / FPS as f64;
                if tx.send(AppEvent::Frame(Box::new(Frame { seq, picture, segment: si, at }))).is_err() {
                    let _ = child.kill();
                    return;
                }
                k += 1;
            }
            let _ = child.kill();
            let _ = child.wait();
            // A stretch that decoded short (the very end of a file) still
            // takes its time, so the sound keeps up.
            let full = seg_start + Duration::from_secs_f64(*len);
            while Instant::now() < full && !cancel.load(Ordering::Relaxed) {
                std::thread::sleep(Duration::from_millis(20));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn edl_escapes_names() {
        let e = edl(std::path::Path::new("/a,b;c.mp3"), &[(0.0, 3.0), (47.0, 6.0)]);
        assert_eq!(e, "edl://%10%/a,b;c.mp3,0.000,3.000;%10%/a,b;c.mp3,47.000,6.000");
    }
}
