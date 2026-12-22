// listing — one folder's entries with what the list shows (size, date,
// icon), and the four sort orders. Searches reuse Entry for their results.

use std::cmp::Ordering;
use std::path::{Path, PathBuf};
use std::os::unix::fs::MetadataExt;

use ratatui::style::Color;

use crate::state::SortKey;
use crate::util::{natural_cmp, system_time_secs};

#[derive(Clone, Copy, Debug, Default)]
pub struct Meta {
    pub size: u64,
    pub mtime: i64,
    pub is_dir: bool,
    /// A link whose target is gone.
    pub broken: bool,
}

impl Meta {
    pub fn of(path: &Path) -> Option<Meta> {
        let lm = std::fs::symlink_metadata(path).ok()?;
        let is_link = lm.file_type().is_symlink();
        let m = if is_link { std::fs::metadata(path).ok() } else { Some(lm.clone()) };
        Some(match m {
            Some(m) => Meta {
                size: m.len(),
                mtime: m.modified().map(system_time_secs).unwrap_or_else(|_| m.mtime()),
                is_dir: m.is_dir(),
                broken: false,
            },
            None => Meta {
                size: 0,
                mtime: lm.mtime(),
                is_dir: false,
                broken: true,
            },
        })
    }
}

#[derive(Clone, Debug)]
pub struct Entry {
    pub path: PathBuf,
    /// The file name, as shown.
    pub name: String,
    /// For search results: the path below the search root ("Docs/a.pdf").
    pub rel: Option<String>,
    pub is_dir: bool,
    /// Size and date; search results get them only when shown.
    pub meta: Option<Meta>,
}

/// The entries of `dir`, hidden ones only when asked. A folder that opens
/// but may not be read (a mount over SSH says so only then) is an error,
/// not an empty folder.
pub fn read_dir(dir: &Path, hidden: bool) -> std::io::Result<Vec<Entry>> {
    let mut out = Vec::new();
    let mut failed = None;
    for e in std::fs::read_dir(dir)? {
        let e = match e {
            Ok(e) => e,
            Err(err) => {
                failed.get_or_insert(err);
                continue;
            }
        };
        let name = e.file_name().to_string_lossy().into_owned();
        if !hidden && name.starts_with('.') {
            continue;
        }
        let path = e.path();
        let Some(meta) = Meta::of(&path) else { continue };
        out.push(Entry {
            name,
            is_dir: meta.is_dir,
            meta: Some(meta),
            rel: None,
            path,
        });
    }
    match failed {
        Some(err) if out.is_empty() => Err(err),
        _ => Ok(out),
    }
}

pub fn extension(name: &str) -> &str {
    match name.rfind('.') {
        Some(i) if i > 0 => &name[i + 1..],
        _ => "",
    }
}

pub fn sort(entries: &mut [Entry], key: SortKey, reverse: bool) {
    let meta = |e: &Entry| e.meta.unwrap_or_default();
    entries.sort_by(|a, b| {
        let ord = match key {
            SortKey::Modified => meta(b).mtime.cmp(&meta(a).mtime),
            SortKey::Name => Ordering::Equal,
            // Folders have no size worth comparing; they go after the files.
            SortKey::Size => match (a.is_dir, b.is_dir) {
                (true, false) => Ordering::Greater,
                (false, true) => Ordering::Less,
                (true, true) => Ordering::Equal,
                _ => meta(b).size.cmp(&meta(a).size),
            },
            SortKey::Type => match (a.is_dir, b.is_dir) {
                (true, false) => Ordering::Less,
                (false, true) => Ordering::Greater,
                _ => extension(&a.name)
                    .to_lowercase()
                    .cmp(&extension(&b.name).to_lowercase()),
            },
        };
        let ord = ord.then_with(|| natural_cmp(&a.name, &b.name));
        if reverse { ord.reverse() } else { ord }
    });
}

// ------------------------------------------------------------------ icons

/// A Nerd Font icon and its color for an entry, picked by name.
pub fn icon(name: &str, is_dir: bool, t: &crate::config::Theme) -> (&'static str, Color) {
    if is_dir {
        let i = match name {
            "Downloads" => "󰉍",
            "Documents" => "󱧶",
            "Pictures" | "Photos" => "󰉏",
            "Music" => "󱍙",
            "Videos" => "󰕧",
            "Desktop" => "󰇄",
            "Projects" | "src" | "code" => "󰲋",
            ".git" => "",
            ".config" => "󱁿",
            _ => "󰉋",
        };
        return (i, t.accent);
    }
    let lower = name.to_lowercase();
    let ext = extension(&lower);
    let (i, c): (&str, Color) = match ext {
        "jpg" | "jpeg" | "png" | "gif" | "webp" | "bmp" | "tif" | "tiff" | "heic" | "heif"
        | "avif" | "jxl" | "ico" | "svg" | "psd" | "xcf" | "raw" | "cr2" | "nef" | "arw"
        | "dng" | "orf" | "rw2" | "qoi" | "tga" => ("󰈟", Color::Indexed(5)),
        "mp4" | "mkv" | "webm" | "mov" | "avi" | "m4v" | "wmv" | "flv" | "mpg" | "mpeg"
        | "3gp" | "m2ts" | "ogv" => ("󰈫", Color::Indexed(13)),
        "mp3" | "flac" | "ogg" | "opus" | "m4a" | "wav" | "aac" | "wma" | "aiff" | "aif"
        | "alac" | "ape" | "mka" | "amr" | "mid" | "midi" => ("󰈣", Color::Indexed(6)),
        "zip" | "7z" | "rar" | "tar" | "gz" | "tgz" | "xz" | "txz" | "bz2" | "tbz" | "tbz2"
        | "zst" | "tzst" | "lz4" | "lzma" | "cab" | "iso" | "img" | "dmg" | "deb" | "rpm"
        | "jar" | "war" | "whl" | "cpio" | "squashfs" | "wim" => ("󰛫", Color::Indexed(3)),
        "apk" | "aab" | "xapk" | "apks" | "apkm" => ("󰀲", Color::Indexed(2)),
        "pdf" => ("󰈦", Color::Indexed(1)),
        "doc" | "docx" | "odt" | "rtf" => ("󰈬", Color::Indexed(4)),
        "xls" | "xlsx" | "ods" | "csv" | "tsv" => ("󰈛", Color::Indexed(2)),
        "ppt" | "pptx" | "odp" => ("󰈧", Color::Indexed(3)),
        "epub" | "mobi" | "azw3" | "fb2" | "djvu" => ("󰂺", Color::Indexed(4)),
        "md" | "markdown" | "rst" | "org" | "txt" | "log" => ("󰈙", t.fg),
        "torrent" => ("", Color::Indexed(2)),
        "nix" => ("", Color::Indexed(4)),
        "rs" => ("", Color::Indexed(3)),
        "py" => ("", Color::Indexed(3)),
        "js" | "mjs" | "cjs" => ("", Color::Indexed(3)),
        "ts" | "tsx" => ("", Color::Indexed(4)),
        "go" => ("", Color::Indexed(6)),
        "c" | "h" => ("", Color::Indexed(4)),
        "cpp" | "cc" | "hpp" => ("", Color::Indexed(4)),
        "java" | "kt" | "kts" => ("", Color::Indexed(1)),
        "lua" => ("", Color::Indexed(4)),
        "sh" | "bash" | "zsh" | "fish" => ("", Color::Indexed(2)),
        "html" | "htm" => ("", Color::Indexed(1)),
        "css" | "scss" => ("", Color::Indexed(4)),
        "json" | "jsonc" | "yaml" | "yml" | "toml" | "ini" | "conf" | "cfg" | "xml" => {
            ("", Color::Indexed(3))
        }
        "ttf" | "otf" | "woff" | "woff2" => ("", t.fg),
        "db" | "sqlite" | "sqlite3" => ("", Color::Indexed(6)),
        "exe" | "msi" | "appimage" | "bin" | "run" => ("", t.fg_dim),
        "key" | "pem" | "crt" | "gpg" | "asc" | "pub" => ("󰌋", Color::Indexed(3)),
        _ => match lower.as_str() {
            "makefile" | "justfile" | "dockerfile" | "cargo.toml" | "flake.nix" => {
                ("", Color::Indexed(3))
            }
            "license" | "copying" => ("", t.fg_dim),
            "readme" => ("󰈙", t.fg),
            _ => ("󰈔", t.fg),
        },
    };
    (i, c)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn e(name: &str, is_dir: bool, size: u64, mtime: i64) -> Entry {
        Entry {
            path: PathBuf::from(format!("/x/{name}")),
            name: name.into(),
            rel: None,
            is_dir,
            meta: Some(Meta { size, mtime, is_dir, broken: false }),
        }
    }

    #[test]
    fn sorting() {
        let mut v = vec![e("b.txt", false, 10, 5), e("a", true, 0, 9), e("c.png", false, 99, 1)];
        sort(&mut v, SortKey::Modified, false);
        assert_eq!(v.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(), ["a", "b.txt", "c.png"]);
        sort(&mut v, SortKey::Size, false);
        assert_eq!(v.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(), ["c.png", "b.txt", "a"]);
        sort(&mut v, SortKey::Name, true);
        assert_eq!(v.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(), ["c.png", "b.txt", "a"]);
        sort(&mut v, SortKey::Type, false);
        assert_eq!(v.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(), ["a", "c.png", "b.txt"]);
    }

    #[test]
    fn extensions() {
        assert_eq!(extension("a.tar.gz"), "gz");
        assert_eq!(extension(".bashrc"), "");
        assert_eq!(extension("noext"), "");
    }
}
