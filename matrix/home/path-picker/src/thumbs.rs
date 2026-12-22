// thumbs — the pictures of the tiles view (alt+t): one per file, made on
// worker threads for the tiles on screen, kept in memory and on disk
// ($XDG_CACHE_HOME/matrix-path-picker/thumbnails), so a folder shows its
// pictures at once the second time. Thumbnails other programs made (the
// freedesktop ~/.cache/thumbnails: Nautilus, Thunar, …) are used as they are.
//
// What gets one: pictures, SVG and what ImageMagick reads, a frame of a
// video, a song's cover, a PDF's first page. A photo on another machine
// shows the small copy the camera keeps inside it, so only its first bytes
// travel. Everything else shows its icon.

use std::collections::{HashMap, HashSet, VecDeque};
use std::io::{BufReader, Read};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

use crossbeam_channel::Sender;
use image::{DynamicImage, ImageDecoder, ImageReader, RgbaImage};
use sha2::Digest;

use crate::app::AppEvent;
use crate::graphics::{Fit, Picture};
use crate::preview::Kind;
use crate::util::{have, run};

/// The size thumbnails are made at (the freedesktop "large").
const SIZE: u32 = 256;
/// How many are kept in memory.
const KEEP: usize = 800;
/// Bigger files on another machine are not read whole for a thumbnail.
const REMOTE_MAX: u64 = 24 << 20;

#[derive(Clone, Debug)]
pub struct Job {
    pub key: String,
    pub path: PathBuf,
    pub fit: Fit,
    /// On another machine: read as little as possible.
    pub remote: bool,
}

enum Slot {
    Ready(Arc<Picture>),
    /// Asked for; or it has none.
    Waiting,
    None,
}

#[derive(Default)]
struct Queue {
    jobs: VecDeque<Job>,
    /// Being made, or made and not taken by the app yet: not asked again.
    busy: HashSet<String>,
}

pub struct Thumbs {
    slots: HashMap<String, Slot>,
    order: VecDeque<String>,
    queue: Arc<(Mutex<Queue>, Condvar)>,
}

pub fn key(path: &Path, size: u64, mtime: i64, fit: &Fit) -> String {
    format!("{}\0{size}\0{mtime}\0{}x{}\0{}x{}\0{}", path.display(), fit.cols, fit.rows, fit.cell_w, fit.cell_h, fit.proto_kitty)
}

impl Thumbs {
    pub fn new(workers: usize, tx: Sender<AppEvent>) -> Thumbs {
        let queue: Arc<(Mutex<Queue>, Condvar)> = Arc::default();
        for i in 0..workers {
            let (queue, tx) = (queue.clone(), tx.clone());
            std::thread::Builder::new()
                .name(format!("thumbs-{i}"))
                .spawn(move || work(queue, tx))
                .ok();
        }
        Thumbs { slots: HashMap::new(), order: VecDeque::new(), queue }
    }

    /// The thumbnail made for `key`, if there is one yet.
    pub fn get(&self, key: &str) -> Option<Arc<Picture>> {
        match self.slots.get(key) {
            Some(Slot::Ready(p)) => Some(p.clone()),
            _ => None,
        }
    }

    /// Made, or known to have none: nothing more to ask for.
    pub fn settled(&self, key: &str) -> bool {
        matches!(self.slots.get(key), Some(Slot::Ready(_) | Slot::None))
    }

    /// Every thumbnail the tiles on screen still want, the most wanted
    /// first: the queue becomes these. Jobs for tiles scrolled away are
    /// dropped (and asked for again if they come back).
    pub fn want(&mut self, jobs: Vec<Job>) {
        let (lock, cv) = &*self.queue;
        let mut q = lock.lock().unwrap();
        let wanted: HashSet<String> = jobs.iter().map(|j| j.key.clone()).collect();
        for j in q.jobs.drain(..) {
            if !wanted.contains(&j.key) && matches!(self.slots.get(&j.key), Some(Slot::Waiting)) {
                self.slots.remove(&j.key);
            }
        }
        let fresh: Vec<Job> = jobs.into_iter().filter(|j| !self.settled(&j.key) && !q.busy.contains(&j.key)).collect();
        for j in &fresh {
            self.slots.insert(j.key.clone(), Slot::Waiting);
        }
        q.jobs.extend(fresh);
        cv.notify_all();
    }

    /// A thumbnail is made (None: the file has none). It is kept even when
    /// its tile scrolled away meanwhile: scrolling back shows it at once.
    pub fn done(&mut self, key: String, picture: Option<Picture>) {
        self.queue.0.lock().unwrap().busy.remove(&key);
        match picture {
            Some(p) => {
                self.slots.insert(key.clone(), Slot::Ready(Arc::new(p)));
                self.order.push_back(key);
                while self.order.len() > KEEP {
                    if let Some(old) = self.order.pop_front() {
                        self.slots.remove(&old);
                    }
                }
            }
            None => {
                self.slots.insert(key, Slot::None);
            }
        }
    }
}

fn work(queue: Arc<(Mutex<Queue>, Condvar)>, tx: Sender<AppEvent>) {
    let (lock, cv) = &*queue;
    loop {
        let job = {
            let mut q = lock.lock().unwrap();
            loop {
                if let Some(j) = q.jobs.pop_front() {
                    q.busy.insert(j.key.clone());
                    break j;
                }
                q = cv.wait(q).unwrap();
            }
        };
        let picture = source(&job).map(|img| Picture::new(&img, job.fit));
        if tx.send(AppEvent::Thumb { key: job.key, picture: picture.map(Box::new) }).is_err() {
            return;
        }
    }
}

// ------------------------------------------------------------- the caches

fn cache_home() -> PathBuf {
    std::env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .unwrap_or_else(|| crate::util::home().join(".cache"))
}

/// Ours: one PNG per file, named by its path, size and date.
fn own_path(path: &Path, size: u64, mtime: i64) -> PathBuf {
    let mut h = sha2::Sha256::new();
    h.update(format!("{}\0{size}\0{mtime}", path.display()).as_bytes());
    let hex: String = h.finalize().iter().take(16).map(|b| format!("{b:02x}")).collect();
    cache_home().join("matrix-path-picker/thumbnails").join(format!("{hex}.png"))
}

/// The freedesktop thumbnail cache's name for a file: the MD5 of its URI.
fn freedesktop(path: &Path) -> Vec<PathBuf> {
    let name = format!("{}.png", hex(&md5(file_uri(path).as_bytes())));
    ["large", "x-large", "normal"].iter().map(|d| cache_home().join("thumbnails").join(d).join(&name)).collect()
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

/// The file's URI as GLib writes it (what the thumbnail names hash).
pub fn file_uri(path: &Path) -> String {
    use std::os::unix::ffi::OsStrExt;
    let mut s = String::from("file://");
    for &b in path.as_os_str().as_bytes() {
        if b.is_ascii_alphanumeric() || b"!$&'()*+,-./:=@_~".contains(&b) {
            s.push(b as char);
        } else {
            s.push_str(&format!("%{b:02X}"));
        }
    }
    s
}

fn load_png(p: &Path) -> Option<RgbaImage> {
    image::open(p).ok().map(|i| i.to_rgba8())
}

/// A cached thumbnail, when one is there and no older than the file.
fn cached(path: &Path, size: u64, mtime: i64) -> Option<RgbaImage> {
    if let Some(img) = load_png(&own_path(path, size, mtime)) {
        return Some(img);
    }
    for p in freedesktop(path) {
        let newer = std::fs::metadata(&p)
            .and_then(|m| m.modified())
            .map(crate::util::system_time_secs)
            .is_ok_and(|t| t >= mtime);
        if newer && let Some(img) = load_png(&p) {
            return Some(img);
        }
    }
    None
}

fn save(path: &Path, size: u64, mtime: i64, img: &RgbaImage) {
    let p = own_path(path, size, mtime);
    if let Some(dir) = p.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    let tmp = p.with_extension(format!("tmp{}", std::process::id()));
    if img.save_with_format(&tmp, image::ImageFormat::Png).is_ok() {
        let _ = std::fs::rename(&tmp, &p);
    } else {
        let _ = std::fs::remove_file(&tmp);
    }
}

// ------------------------------------------------------------- making one

/// The thumbnail as pixels, at most SIZE on its longer side.
fn source(job: &Job) -> Option<RgbaImage> {
    let meta = std::fs::metadata(&job.path).ok()?;
    if meta.is_dir() {
        return None;
    }
    let (size, mtime) = (meta.len(), meta.modified().map(crate::util::system_time_secs).unwrap_or(0));
    if let Some(img) = cached(&job.path, size, mtime) {
        return Some(img);
    }
    let img = shrink(make(job, size, crate::preview::classify(&job.path, &meta))?);
    save(&job.path, size, mtime, &img);
    Some(img)
}

/// At most SIZE on the longer side, keeping the shape.
fn shrink(img: RgbaImage) -> RgbaImage {
    if img.width() > SIZE || img.height() > SIZE {
        DynamicImage::ImageRgba8(img).thumbnail(SIZE, SIZE).to_rgba8()
    } else {
        img
    }
}

fn png_from(mut cmd: Command, secs: u64) -> Option<RgbaImage> {
    let out = run(&mut cmd, Duration::from_secs(secs), 64 << 20).ok()?;
    image::load_from_memory(&out.stdout).ok().map(|i| i.to_rgba8())
}

fn make(job: &Job, size: u64, kind: Kind) -> Option<RgbaImage> {
    let path = &job.path;
    let big = job.remote && size > REMOTE_MAX;
    match kind {
        Kind::Image => {
            if (job.remote || size > 8 << 20)
                && let Some(img) = exif_thumbnail(path)
            {
                return Some(img);
            }
            if big {
                return None;
            }
            raster(path)
        }
        Kind::Magick if !big && have("magick") => {
            if let Some(img) = exif_thumbnail(path) {
                return Some(img);
            }
            let mut cmd = Command::new("magick");
            cmd.arg(format!("{}[0]", path.display()))
                .args(["-auto-orient", "-thumbnail"])
                .arg(format!("{SIZE}x{SIZE}>"))
                .args(["-strip", "png:-"]);
            png_from(cmd, 15)
        }
        Kind::Svg if !big && have("rsvg-convert") => {
            let mut cmd = Command::new("rsvg-convert");
            cmd.arg("--keep-aspect-ratio").arg(format!("--width={SIZE}")).arg(format!("--height={SIZE}")).arg("--").arg(path);
            png_from(cmd, 8)
        }
        Kind::Video if have("ffmpeg") => {
            // A few seconds in (the first frame is often black); the very
            // start for a clip shorter than that.
            for at in ["3", "0"] {
                let mut cmd = Command::new("ffmpeg");
                cmd.args(["-nostdin", "-hide_banner", "-loglevel", "error", "-ss", at, "-i"])
                    .arg(path)
                    .args(["-frames:v", "1", "-vf"])
                    .arg(format!("scale={SIZE}:{SIZE}:force_original_aspect_ratio=decrease"))
                    .args(["-f", "image2pipe", "-c:v", "png", "-"]);
                if let Some(img) = png_from(cmd, 15) {
                    return Some(img);
                }
            }
            None
        }
        Kind::Audio if have("ffmpeg") => {
            let mut cmd = Command::new("ffmpeg");
            cmd.args(["-nostdin", "-hide_banner", "-loglevel", "error", "-i"])
                .arg(path)
                .args(["-an", "-map", "0:v:0", "-frames:v", "1", "-vf"])
                .arg(format!("scale={SIZE}:{SIZE}:force_original_aspect_ratio=decrease"))
                .args(["-f", "image2pipe", "-c:v", "png", "-"]);
            png_from(cmd, 10)
        }
        Kind::Pdf if !big && have("pdftoppm") => {
            let mut cmd = Command::new("pdftoppm");
            cmd.args(["-png", "-f", "1", "-l", "1", "-singlefile", "-scale-to"]).arg(SIZE.to_string()).arg("--").arg(path).arg("-");
            png_from(cmd, 12)
        }
        _ => None,
    }
}

/// A picture the decoder here reads, upright.
fn raster(path: &Path) -> Option<RgbaImage> {
    let reader = ImageReader::open(path).ok()?.with_guessed_format().ok()?;
    let mut d = reader.into_decoder().ok()?;
    let orientation = d.orientation().ok();
    let mut img = DynamicImage::from_decoder(d).ok()?;
    if let Some(o) = orientation {
        img.apply_orientation(o);
    }
    Some(img.thumbnail(SIZE, SIZE).to_rgba8())
}

/// The small copy a camera keeps inside a photo's EXIF, turned upright.
/// Only the start of the file is read.
fn exif_thumbnail(path: &Path) -> Option<RgbaImage> {
    let f = std::fs::File::open(path).ok()?;
    let mut head = Vec::new();
    f.take(256 << 10).read_to_end(&mut head).ok()?;
    let ex = exif::Reader::new().read_from_container(&mut BufReader::new(std::io::Cursor::new(&head))).ok()?;
    let uint = |tag, ifd| ex.get_field(tag, ifd).and_then(|f| f.value.get_uint(0));
    let at = uint(exif::Tag::JPEGInterchangeFormat, exif::In::THUMBNAIL)? as usize;
    let len = uint(exif::Tag::JPEGInterchangeFormatLength, exif::In::THUMBNAIL)? as usize;
    let bytes = ex.buf().get(at..at.checked_add(len)?)?;
    let mut img = image::load_from_memory_with_format(bytes, image::ImageFormat::Jpeg).ok()?;
    if let Some(o) = uint(exif::Tag::Orientation, exif::In::PRIMARY).and_then(|v| image::metadata::Orientation::from_exif(v as u8)) {
        img.apply_orientation(o);
    }
    Some(img.to_rgba8())
}

// ------------------------------------------------------------- md5

/// MD5, only for the freedesktop cache's file names.
pub fn md5(data: &[u8]) -> [u8; 16] {
    const S: [u32; 64] = [
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 4, 11, 16, 23, 4,
        11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
    ];
    let k: Vec<u32> = (0..64).map(|i| ((i as f64 + 1.0).sin().abs() * 4294967296.0) as u32).collect();
    let (mut a0, mut b0, mut c0, mut d0) = (0x67452301u32, 0xefcdab89u32, 0x98badcfeu32, 0x10325476u32);
    let mut msg = data.to_vec();
    msg.push(0x80);
    while msg.len() % 64 != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&((data.len() as u64).wrapping_mul(8)).to_le_bytes());
    for chunk in msg.chunks(64) {
        let m: Vec<u32> = chunk.chunks(4).map(|w| u32::from_le_bytes([w[0], w[1], w[2], w[3]])).collect();
        let (mut a, mut b, mut c, mut d) = (a0, b0, c0, d0);
        for i in 0..64 {
            let (f, g) = match i {
                0..=15 => ((b & c) | (!b & d), i),
                16..=31 => ((d & b) | (!d & c), (5 * i + 1) % 16),
                32..=47 => (b ^ c ^ d, (3 * i + 5) % 16),
                _ => (c ^ (b | !d), (7 * i) % 16),
            };
            let f = f.wrapping_add(a).wrapping_add(k[i]).wrapping_add(m[g]);
            a = d;
            d = c;
            c = b;
            b = b.wrapping_add(f.rotate_left(S[i]));
        }
        a0 = a0.wrapping_add(a);
        b0 = b0.wrapping_add(b);
        c0 = c0.wrapping_add(c);
        d0 = d0.wrapping_add(d);
    }
    let mut out = [0u8; 16];
    for (i, v) in [a0, b0, c0, d0].iter().enumerate() {
        out[i * 4..i * 4 + 4].copy_from_slice(&v.to_le_bytes());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn md5_vectors() {
        assert_eq!(hex(&md5(b"")), "d41d8cd98f00b204e9800998ecf8427e");
        assert_eq!(hex(&md5(b"abc")), "900150983cd24fb0d6963f7d28e17f72");
        assert_eq!(hex(&md5(b"The quick brown fox jumps over the lazy dog")), "9e107d9d372bb6826bd81d3542a419d6");
        // Longer than one block.
        assert_eq!(hex(&md5(&[b'a'; 100])), "36a92cc94a9e0fa21f625f8bfb007adf");
    }

    #[test]
    fn uris_as_glib_writes_them() {
        assert_eq!(file_uri(Path::new("/home/u/My Photos/a+b(1).jpg")), "file:///home/u/My%20Photos/a+b(1).jpg");
        assert_eq!(file_uri(Path::new("/x/ğ#?.png")), "file:///x/%C4%9F%23%3F.png");
    }

    #[test]
    fn a_picture_gets_one() {
        let dir = std::env::temp_dir().join(format!("mpp-thumbs-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let p = dir.join("big.png");
        RgbaImage::from_pixel(800, 400, image::Rgba([200, 10, 10, 255])).save(&p).unwrap();
        let job = Job { key: String::new(), path: p.clone(), fit: Fit { cols: 10, rows: 5, cell_w: 10, cell_h: 20, proto_kitty: true }, remote: false };
        let img = make(&job, 1, Kind::Image).unwrap();
        let img = shrink(img);
        assert_eq!((img.width(), img.height()), (256, 128));
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
