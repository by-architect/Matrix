// preview — the right-hand pane. A worker thread turns the focused path into
// a Preview: a few lines about the file, then (by type) a picture, the text
// inside, the files inside an archive, an app's details, … Video and audio
// also name what to play; app.rs runs the player.
//
// Every type's code is in its own file here; this one picks the type (by
// name first, by the file's first bytes when the name says nothing) and
// keeps the last previews, so going back to a file is instant.

pub mod apk;
pub mod archive;
pub mod docs;
pub mod folder;
pub mod image;
pub mod media;
pub mod text;
pub mod torrent;

use std::collections::VecDeque;
use std::fs::Metadata;
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use crossbeam_channel::{Receiver, Sender};
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};

use crate::config::Theme;
use crate::graphics::{Fit, Picture};
use crate::util::{abs_time, ago, human_size, perms_string, system_time_secs, user_name};

#[derive(Clone, Debug)]
pub struct Request {
    pub seq: u64,
    pub path: PathBuf,
    /// The pane's inside, in cells, and the cell size: pictures are made to
    /// fit it.
    pub fit: Fit,
    pub hidden: bool,
    pub theme: Theme,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MediaKind {
    Video,
    Audio,
}

/// What the player plays: the stretches of the file, in seconds.
#[derive(Clone, Debug)]
pub struct Media {
    pub kind: MediaKind,
    pub path: PathBuf,
    pub duration: f64,
    pub segments: Vec<(f64, f64)>,
    pub has_audio: bool,
    /// The cells the video plays in (worked out like a picture's).
    pub cols: u16,
    pub rows: u16,
}

#[derive(Clone, Debug, Default)]
pub struct Preview {
    pub path: PathBuf,
    pub head: Vec<Line<'static>>,
    pub picture: Option<Picture>,
    pub body: Vec<Line<'static>>,
    /// Prose wraps; code and listings do not.
    pub wrap: bool,
    pub media: Option<Media>,
}

pub struct Done {
    pub seq: u64,
    pub preview: Arc<Preview>,
}

// ------------------------------------------------------------- the types

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Compressor {
    None,
    Gzip,
    Bzip2,
    Xz,
    Zstd,
    Lz4,
    Lzma,
    Compress,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Dir,
    Image,
    Svg,
    /// Pictures only ImageMagick reads: HEIC, AVIF, JPEG XL, camera raw, PSD, …
    Magick,
    Video,
    Audio,
    Pdf,
    Docx,
    Odt,
    Ods,
    Pptx,
    Xlsx,
    Epub,
    LegacyDoc,
    LegacyXls,
    LegacyPpt,
    Zip,
    Tar(Compressor),
    SevenZ,
    Compressed(Compressor),
    Apk,
    Aab,
    Torrent,
    Font,
    Sqlite,
    Text,
    Binary,
    Empty,
}

impl Kind {
    pub fn label(self) -> &'static str {
        match self {
            Kind::Dir => "Folder",
            Kind::Image | Kind::Magick => "Image",
            Kind::Svg => "SVG image",
            Kind::Video => "Video",
            Kind::Audio => "Audio",
            Kind::Pdf => "PDF document",
            Kind::Docx | Kind::LegacyDoc => "Word document",
            Kind::Odt => "OpenDocument",
            Kind::Ods => "OpenDocument spreadsheet",
            Kind::Pptx | Kind::LegacyPpt => "Presentation",
            Kind::Xlsx | Kind::LegacyXls => "Spreadsheet",
            Kind::Epub => "E-book",
            Kind::Zip | Kind::SevenZ => "Archive",
            Kind::Tar(_) => "Tar archive",
            Kind::Compressed(_) => "Compressed file",
            Kind::Apk => "Android app (APK)",
            Kind::Aab => "Android app bundle (AAB)",
            Kind::Torrent => "Torrent",
            Kind::Font => "Font",
            Kind::Sqlite => "SQLite database",
            Kind::Text => "Text",
            Kind::Binary => "Binary file",
            Kind::Empty => "Empty file",
        }
    }
}

fn by_name(name: &str) -> Option<Kind> {
    let n = name.to_lowercase();
    let two = |a: &str| n.ends_with(a);
    if two(".tar.gz") || two(".tgz") {
        return Some(Kind::Tar(Compressor::Gzip));
    }
    if two(".tar.bz2") || two(".tbz") || two(".tbz2") {
        return Some(Kind::Tar(Compressor::Bzip2));
    }
    if two(".tar.xz") || two(".txz") {
        return Some(Kind::Tar(Compressor::Xz));
    }
    if two(".tar.zst") || two(".tzst") {
        return Some(Kind::Tar(Compressor::Zstd));
    }
    if two(".tar.lz4") {
        return Some(Kind::Tar(Compressor::Lz4));
    }
    if two(".tar.lzma") || two(".tlz") {
        return Some(Kind::Tar(Compressor::Lzma));
    }
    if two(".tar.z") || two(".taz") {
        return Some(Kind::Tar(Compressor::Compress));
    }
    let ext = match n.rfind('.') {
        Some(i) if i > 0 => &n[i + 1..],
        _ => return None,
    };
    Some(match ext {
        "jpg" | "jpeg" | "jpe" | "jfif" | "png" | "gif" | "webp" | "bmp" | "ico" | "tif" | "tiff"
        | "tga" | "pnm" | "pbm" | "pgm" | "ppm" | "qoi" => Kind::Image,
        "svg" | "svgz" => Kind::Svg,
        "heic" | "heif" | "avif" | "jxl" | "psd" | "xcf" | "cr2" | "cr3" | "nef" | "arw" | "dng"
        | "orf" | "rw2" | "raf" | "srw" | "pef" | "eps" | "ai" | "jp2" | "exr" | "hdr" | "dds" => {
            Kind::Magick
        }
        "mp4" | "mkv" | "webm" | "mov" | "avi" | "m4v" | "wmv" | "flv" | "mpg" | "mpeg" | "3gp"
        | "m2ts" | "mts" | "ogv" | "vob" | "asf" | "rmvb" => Kind::Video,
        "mp3" | "flac" | "ogg" | "oga" | "opus" | "m4a" | "m4b" | "wav" | "aac" | "wma" | "aiff"
        | "aif" | "alac" | "ape" | "mka" | "amr" | "wv" | "dsf" | "spx" | "caf" | "ac3" => {
            Kind::Audio
        }
        "pdf" => Kind::Pdf,
        "docx" | "docm" | "dotx" => Kind::Docx,
        "odt" | "ott" | "odp" | "otp" => Kind::Odt,
        "ods" | "ots" => Kind::Ods,
        "pptx" | "ppsx" | "potx" | "pptm" => Kind::Pptx,
        "xlsx" | "xlsm" | "xltx" => Kind::Xlsx,
        "epub" => Kind::Epub,
        "doc" | "dot" => Kind::LegacyDoc,
        "xls" => Kind::LegacyXls,
        "ppt" | "pps" => Kind::LegacyPpt,
        "zip" | "jar" | "war" | "ear" | "whl" | "xpi" | "cbz" | "nupkg" | "vsix" | "ipa" | "appx"
        | "msix" | "kmz" | "xapk" | "apks" | "apkm" | "aar" | "crx" => Kind::Zip,
        "7z" | "rar" | "iso" | "cab" | "wim" | "dmg" | "msi" | "deb" | "rpm" | "cpio" | "arj"
        | "squashfs" | "img" | "qcow2" | "vhd" | "vhdx" | "vmdk" | "lzh" | "lha" | "cbr"
        | "cb7" | "xar" | "udf" => Kind::SevenZ,
        "tar" => Kind::Tar(Compressor::None),
        "gz" => Kind::Compressed(Compressor::Gzip),
        "bz2" => Kind::Compressed(Compressor::Bzip2),
        "xz" => Kind::Compressed(Compressor::Xz),
        "zst" => Kind::Compressed(Compressor::Zstd),
        "lz4" => Kind::Compressed(Compressor::Lz4),
        "lzma" => Kind::Compressed(Compressor::Lzma),
        "z" => Kind::Compressed(Compressor::Compress),
        "apk" => Kind::Apk,
        "aab" => Kind::Aab,
        "torrent" => Kind::Torrent,
        "ttf" | "otf" | "ttc" | "woff" | "woff2" | "pfb" => Kind::Font,
        "sqlite" | "sqlite3" | "db3" => Kind::Sqlite,
        _ => return None,
    })
}

/// Looks at the first bytes: what a name did not say, or said wrongly.
fn by_content(head: &[u8]) -> Kind {
    if head.is_empty() {
        return Kind::Empty;
    }
    let starts = |m: &[u8]| head.starts_with(m);
    if starts(b"SQLite format 3\0") {
        return Kind::Sqlite;
    }
    if starts(b"%PDF") {
        return Kind::Pdf;
    }
    if starts(b"\x89PNG") || starts(b"\xff\xd8\xff") || starts(b"GIF8") || starts(b"BM")
        || (starts(b"RIFF") && head.get(8..12) == Some(b"WEBP"))
    {
        return Kind::Image;
    }
    if starts(b"PK\x03\x04") {
        return Kind::Zip;
    }
    if starts(b"\x1f\x8b") {
        return Kind::Compressed(Compressor::Gzip);
    }
    if starts(b"BZh") {
        return Kind::Compressed(Compressor::Bzip2);
    }
    if starts(b"\xfd7zXZ\0") {
        return Kind::Compressed(Compressor::Xz);
    }
    if starts(b"\x28\xb5\x2f\xfd") {
        return Kind::Compressed(Compressor::Zstd);
    }
    if starts(b"7z\xbc\xaf\x27\x1c") || starts(b"Rar!") {
        return Kind::SevenZ;
    }
    if head.len() > 262 && &head[257..262] == b"ustar" {
        return Kind::Tar(Compressor::None);
    }
    if head.len() >= 12 && &head[4..8] == b"ftyp" {
        // MP4 family: audio-only brands are M4A.
        return if &head[8..11] == b"M4A" { Kind::Audio } else { Kind::Video };
    }
    if starts(b"\x1a\x45\xdf\xa3") {
        return Kind::Video;
    }
    if starts(b"ID3") || starts(b"fLaC") || starts(b"OggS") || (starts(b"RIFF") && head.get(8..12) == Some(b"WAVE")) {
        return Kind::Audio;
    }
    if starts(b"d8:announce") || starts(b"d4:info") || starts(b"d13:announce-list") {
        return Kind::Torrent;
    }
    if text::looks_like_text(head) { Kind::Text } else { Kind::Binary }
}

pub fn classify(path: &Path, meta: &Metadata) -> Kind {
    if meta.is_dir() {
        return Kind::Dir;
    }
    let name = crate::util::file_name(path);
    let mut first = [0u8; 512];
    let n = std::fs::File::open(path)
        .and_then(|mut f| f.read(&mut first))
        .unwrap_or(0);
    let head = &first[..n];
    if n == 0 && meta.len() == 0 {
        return Kind::Empty;
    }
    match by_name(&name) {
        // ".ts" is TypeScript as often as a video stream; ".db" is anything.
        Some(Kind::Video) if name.to_lowercase().ends_with(".ts") => {
            if text::looks_like_text(head) { Kind::Text } else { Kind::Video }
        }
        Some(k) => k,
        None => {
            let lower = name.to_lowercase();
            if lower.ends_with(".db") {
                return by_content(head);
            }
            if lower.ends_with(".ts") {
                return if text::looks_like_text(head) { Kind::Text } else { Kind::Video };
            }
            by_content(head)
        }
    }
}

// ------------------------------------------------------------- the head

pub fn label(text: &str, t: &Theme) -> Span<'static> {
    Span::styled(format!("{text} "), Style::new().fg(t.fg_dim))
}

pub fn value(text: impl Into<String>, t: &Theme) -> Span<'static> {
    Span::styled(text.into(), Style::new().fg(t.fg))
}

/// "label  value", the label dimmed: the pattern every preview's facts use.
pub fn kv(l: &str, v: impl Into<String>, t: &Theme) -> Line<'static> {
    Line::from(vec![label(l, t), value(v, t)])
}

pub fn section(title: &str, t: &Theme) -> Line<'static> {
    Line::styled(title.to_string(), Style::new().fg(t.accent).add_modifier(Modifier::BOLD))
}

pub fn note(text: impl Into<String>, t: &Theme) -> Line<'static> {
    Line::styled(text.into(), Style::new().fg(t.fg_dim).add_modifier(Modifier::ITALIC))
}

/// The two lines every preview starts with: what it is, size, mode and
/// owner; then when it changed.
fn head(path: &Path, lmeta: &Metadata, meta: &Metadata, kind: Kind, t: &Theme) -> Vec<Line<'static>> {
    let sep = Span::styled(" · ", Style::new().fg(t.fg_muted));
    let kind_char = if meta.is_dir() { 'd' } else { '-' };
    let mut first = vec![Span::styled(kind.label().to_string(), Style::new().fg(t.accent).add_modifier(Modifier::BOLD))];
    if !meta.is_dir() {
        first.push(sep.clone());
        first.push(value(human_size(meta.len()), t));
    }
    first.push(sep.clone());
    first.push(Span::styled(perms_string(meta.mode(), kind_char), Style::new().fg(t.fg_dim)));
    first.push(Span::raw(" "));
    first.push(Span::styled(user_name(meta.uid()), Style::new().fg(t.fg_dim)));
    let mut lines = vec![Line::from(first)];

    let mtime = meta.modified().map(system_time_secs).unwrap_or_else(|_| meta.mtime());
    let mut second = vec![label("modified", t), value(ago(mtime), t), sep.clone(), Span::styled(abs_time(mtime), Style::new().fg(t.fg_dim))];
    if let Ok(b) = meta.created() {
        let b = system_time_secs(b);
        if (b - mtime).abs() > 60 {
            second.push(sep.clone());
            second.push(label("created", t));
            second.push(Span::styled(abs_time(b), Style::new().fg(t.fg_dim)));
        }
    }
    lines.push(Line::from(second));
    if lmeta.file_type().is_symlink() {
        let target = std::fs::read_link(path)
            .map(|p| p.display().to_string())
            .unwrap_or_else(|_| "?".into());
        lines.push(Line::from(vec![label("link to", t), Span::styled(target, Style::new().fg(t.accent_alt))]));
    }
    lines
}

/// How many rows a picture may take, after `used` rows of text and with
/// `after` rows still wanted below it.
pub fn rows_left(fit: &Fit, used: usize, after: usize) -> u16 {
    (fit.rows as usize).saturating_sub(used + after + 1).max(3) as u16
}

/// The biggest file on a phone (through adbfs) a preview opens.
const PHONE_MAX: u64 = 24 << 20;

pub fn build(req: &Request) -> Preview {
    let t = &req.theme;
    let path = &req.path;
    let lmeta = match std::fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) => {
            return Preview { path: path.clone(), head: vec![note(format!("cannot read: {e}"), t)], ..Default::default() };
        }
    };
    let meta = match std::fs::metadata(path) {
        Ok(m) => m,
        Err(_) => {
            let target = std::fs::read_link(path).map(|p| p.display().to_string()).unwrap_or_default();
            return Preview {
                path: path.clone(),
                head: vec![
                    Line::styled("Broken link", Style::new().fg(t.error).add_modifier(Modifier::BOLD)),
                    kv("points to", target, t),
                ],
                ..Default::default()
            };
        }
    };
    let kind = classify(path, &meta);
    let mut p = Preview { path: path.clone(), head: head(path, &lmeta, &meta, kind, t), ..Default::default() };
    // On a phone through adbfs, a file is copied here whole before its
    // first byte can be read: a big one is not opened just for a look.
    if kind != Kind::Dir && meta.len() > PHONE_MAX && crate::adb::on_phone(path) {
        p.body.push(note("not opened: on a phone through adb, a file is copied here whole before it can be read (copy it, or open it)", t));
        return p;
    }
    match kind {
        Kind::Dir => folder::dir(req, &mut p),
        Kind::Image => image::raster(req, &mut p),
        Kind::Svg => image::svg(req, &mut p),
        Kind::Magick => image::magick(req, &mut p),
        Kind::Font => image::font(req, &mut p),
        Kind::Video => media::video(req, &mut p),
        Kind::Audio => media::audio(req, &mut p),
        Kind::Pdf => docs::pdf(req, &mut p),
        Kind::Docx => docs::docx(req, &mut p),
        Kind::Odt => docs::odt(req, &mut p),
        Kind::Ods => docs::ods(req, &mut p),
        Kind::Pptx => docs::pptx(req, &mut p),
        Kind::Xlsx => docs::xlsx(req, &mut p),
        Kind::Epub => docs::epub(req, &mut p),
        Kind::LegacyDoc => docs::legacy(req, &mut p, "catdoc", &["-w"]),
        Kind::LegacyXls => docs::legacy(req, &mut p, "xls2csv", &[]),
        Kind::LegacyPpt => docs::legacy(req, &mut p, "catppt", &[]),
        Kind::Zip => archive::zip(req, &mut p),
        Kind::Tar(c) => archive::tar(req, c, &mut p),
        Kind::SevenZ => archive::seven(req, &mut p),
        Kind::Compressed(c) => archive::compressed(req, c, &mut p),
        Kind::Apk => apk::apk(req, &mut p),
        Kind::Aab => apk::aab(req, &mut p),
        Kind::Torrent => torrent::torrent(req, &mut p),
        Kind::Sqlite => folder::sqlite(req, &mut p),
        Kind::Text => text::text(req, &mut p),
        Kind::Binary => text::binary(req, &meta, &mut p),
        Kind::Empty => p.body.push(note("(empty)", t)),
    }
    p
}

// ------------------------------------------------------------- workers

/// The last previews made, newest last. Keyed by path, size, date and the
/// pane's size, so a changed file or a resized window makes a new one.
#[derive(Default)]
pub struct Cache {
    entries: VecDeque<(String, Arc<Preview>)>,
}

pub fn cache_key(req: &Request) -> String {
    let (size, mtime) = std::fs::metadata(&req.path)
        .map(|m| (m.len(), m.mtime_nsec() ^ m.mtime()))
        .unwrap_or((0, 0));
    format!(
        "{}\0{size}\0{mtime}\0{}x{}\0{}\0{}",
        req.path.display(),
        req.fit.cols,
        req.fit.rows,
        req.hidden,
        req.fit.proto_kitty
    )
}

impl Cache {
    pub fn get(&mut self, key: &str) -> Option<Arc<Preview>> {
        let pos = self.entries.iter().position(|(k, _)| k == key)?;
        let e = self.entries.remove(pos)?;
        let p = e.1.clone();
        self.entries.push_back(e);
        Some(p)
    }

    pub fn put(&mut self, key: String, p: Arc<Preview>) {
        self.entries.retain(|(k, _)| k != &key);
        self.entries.push_back((key, p));
        while self.entries.len() > 48 {
            self.entries.pop_front();
        }
    }

    pub fn clear(&mut self) {
        self.entries.clear();
    }
}

/// Starts `n` workers. Each takes the newest request waiting (older ones
/// are for files already scrolled past) and sends back its preview.
pub fn spawn_workers(
    n: usize,
    rx: Receiver<Request>,
    tx: Sender<crate::app::AppEvent>,
    cache: Arc<Mutex<Cache>>,
    latest: Arc<std::sync::atomic::AtomicU64>,
) {
    for i in 0..n {
        let (rx, tx, cache, latest) = (rx.clone(), tx.clone(), cache.clone(), latest.clone());
        std::thread::Builder::new()
            .name(format!("preview-{i}"))
            .spawn(move || {
                while let Ok(mut req) = rx.recv() {
                    while let Ok(newer) = rx.try_recv() {
                        req = newer;
                    }
                    if req.seq < latest.load(std::sync::atomic::Ordering::Relaxed) {
                        continue;
                    }
                    let key = cache_key(&req);
                    let cached = cache.lock().unwrap().get(&key);
                    let preview = match cached {
                        Some(p) => p,
                        None => {
                            let p = Arc::new(build(&req));
                            cache.lock().unwrap().put(key, p.clone());
                            p
                        }
                    };
                    let _ = tx.send(crate::app::AppEvent::Preview(Box::new(Done { seq: req.seq, preview })));
                }
            })
            .ok();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names() {
        assert_eq!(by_name("a.tar.gz"), Some(Kind::Tar(Compressor::Gzip)));
        assert_eq!(by_name("x.TGZ"), Some(Kind::Tar(Compressor::Gzip)));
        assert_eq!(by_name("log.gz"), Some(Kind::Compressed(Compressor::Gzip)));
        assert_eq!(by_name("IMG_1.JPG"), Some(Kind::Image));
        assert_eq!(by_name("app.apk"), Some(Kind::Apk));
        assert_eq!(by_name("noext"), None);
        assert_eq!(by_name(".bashrc"), None);
    }

    #[test]
    fn contents() {
        assert_eq!(by_content(b"%PDF-1.7"), Kind::Pdf);
        assert_eq!(by_content(b"hello\nworld\n"), Kind::Text);
        assert_eq!(by_content(&[0u8, 1, 2, 3, 0, 0, 7]), Kind::Binary);
        assert_eq!(by_content(b"SQLite format 3\0rest"), Kind::Sqlite);
        let mut mp4 = b"\0\0\0\x20ftypisom".to_vec();
        mp4.extend_from_slice(&[0; 20]);
        assert_eq!(by_content(&mp4), Kind::Video);
    }
}
