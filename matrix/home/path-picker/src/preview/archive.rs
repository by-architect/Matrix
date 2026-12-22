// archive — the files inside, without unpacking anything, the way `ll`
// (lx in zsh/list-script.nix) lists an archive: newest first, with date and
// size, then how many files and folders and their size unpacked. Zip and
// its relatives (jar, whl, …) are read here from their index; tar.gz/.xz/
// .zst/.bz2/.lz4 stream through the decompressor; 7z, rar, iso, deb, rpm and
// the rest go through 7z, as lx does. A lone .gz/.xz/.zst shows the start of
// what is inside.

use std::io::Read;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use ratatui::style::Style;
use ratatui::text::{Line, Span};

use super::{Compressor, Preview, Request, kv, note};
use crate::util::{abs_time, have, human_size, pad_left, plain_lines, run};

struct Item {
    path: String,
    size: u64,
    /// Sortable, and as shown.
    when: Option<(i64, String)>,
    dir: bool,
    link: Option<String>,
    locked: bool,
}

fn show(items: Vec<Item>, packed: Option<u64>, cut: Option<&str>, req: &Request, p: &mut Preview) {
    let t = &req.theme;
    let mut items = items;
    items.sort_by(|a, b| {
        let ka = a.when.as_ref().map(|w| w.0).unwrap_or(i64::MIN);
        let kb = b.when.as_ref().map(|w| w.0).unwrap_or(i64::MIN);
        kb.cmp(&ka).then_with(|| a.path.cmp(&b.path))
    });
    let files = items.iter().filter(|i| !i.dir).count();
    let dirs = items.len() - files;
    let total: u64 = items.iter().filter(|i| !i.dir).map(|i| i.size).sum();
    let mut summary = format!(
        "{files} file{}, {dirs} folder{} · {} unpacked",
        if files == 1 { "" } else { "s" },
        if dirs == 1 { "" } else { "s" },
        human_size(total)
    );
    if let Some(c) = packed
        && total > 0
    {
        summary.push_str(&format!(" · packed to {}%", (c * 100 / total.max(1)).min(999)));
    }
    p.head.push(kv("inside", summary, t));
    if items.iter().any(|i| i.locked) {
        p.head.push(note("some files are encrypted (🔒)", t));
    }
    if let Some(c) = cut {
        p.head.push(note(c.to_string(), t));
    }
    p.head.push(Line::raw(""));
    for i in items.into_iter().take(3000) {
        let when = i.when.map(|w| w.1).unwrap_or_else(|| "-".repeat(16));
        let size = if i.dir { "-".to_string() } else { human_size(i.size) };
        let mut spans = vec![
            Span::styled(format!("{when}  "), Style::new().fg(t.fg_dim)),
            Span::styled(format!("{}  ", pad_left(&size, 9)), Style::new().fg(t.fg)),
        ];
        if i.dir {
            spans.push(Span::styled(format!("{}/", i.path.trim_end_matches('/')), Style::new().fg(t.accent)));
        } else {
            spans.push(Span::styled(i.path, Style::new().fg(t.fg)));
        }
        if let Some(l) = i.link {
            spans.push(Span::styled(format!(" → {l}"), Style::new().fg(t.fg_dim)));
        }
        if i.locked {
            spans.push(Span::raw(" 🔒"));
        }
        p.body.push(Line::from(spans));
    }
}

pub fn zip(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    let Ok(file) = std::fs::File::open(&req.path) else { return };
    let mut z = match zip::ZipArchive::new(file) {
        Ok(z) => z,
        Err(_) => {
            // Some "zip" names hold something else (a .crx header, a 7z).
            seven(req, p);
            return;
        }
    };
    let mut items = Vec::with_capacity(z.len());
    let mut packed = 0u64;
    for i in 0..z.len() {
        let Ok(f) = z.by_index_raw(i) else { continue };
        packed += f.compressed_size();
        let when = f.last_modified().map(|d| {
            let key = (d.year() as i64) * 10_000_000_000
                + (d.month() as i64) * 100_000_000
                + (d.day() as i64) * 1_000_000
                + (d.hour() as i64) * 10_000
                + (d.minute() as i64) * 100;
            (key, format!("{:04}-{:02}-{:02} {:02}:{:02}", d.year(), d.month(), d.day(), d.hour(), d.minute()))
        });
        items.push(Item {
            path: f.name().to_string(),
            size: f.size(),
            when,
            dir: f.is_dir(),
            link: None,
            locked: f.encrypted(),
        });
    }
    show(items, Some(packed), None, req, p);
    let _ = t;
}

fn decompressor(c: Compressor) -> Option<(&'static str, &'static [&'static str])> {
    Some(match c {
        Compressor::None => return None,
        Compressor::Gzip | Compressor::Compress => ("gzip", &["-dc"]),
        Compressor::Bzip2 => ("bzip2", &["-dc"]),
        Compressor::Xz => ("xz", &["-dc"]),
        Compressor::Lzma => ("xz", &["--format=lzma", "-dc"]),
        Compressor::Zstd => ("zstd", &["-dcq"]),
        Compressor::Lz4 => ("lz4", &["-dc"]),
    })
}

/// A tar has no index: the whole stream is read. A big one is cut short
/// after a few seconds, and says so.
pub fn tar(req: &Request, c: Compressor, p: &mut Preview) {
    let t = &req.theme;
    let mut child = None;
    let input: Box<dyn Read> = match decompressor(c) {
        None => match std::fs::File::open(&req.path) {
            Ok(f) => Box::new(f),
            Err(e) => {
                p.head.push(note(format!("cannot open: {e}"), t));
                return;
            }
        },
        Some((tool, args)) => {
            if !have(tool) {
                p.head.push(note(format!("{tool} is not installed"), t));
                return;
            }
            let mut cmd = Command::new(tool);
            cmd.args(args).arg("--").arg(&req.path).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
            crate::util::die_with_parent(&mut cmd);
            match cmd.spawn() {
                Ok(mut ch) => {
                    let out = ch.stdout.take().unwrap();
                    child = Some(ch);
                    Box::new(out)
                }
                Err(e) => {
                    p.head.push(note(format!("{tool}: {e}"), t));
                    return;
                }
            }
        }
    };
    let started = Instant::now();
    let mut items = Vec::new();
    let mut cut = None;
    let mut ar = tar::Archive::new(input);
    if let Ok(entries) = ar.entries() {
        for e in entries {
            let Ok(e) = e else { break };
            let h = e.header();
            let path = e.path().map(|p| p.display().to_string()).unwrap_or_default();
            let path = path.trim_start_matches("./").to_string();
            if path.is_empty() {
                continue;
            }
            let kind = h.entry_type();
            let mtime = h.mtime().ok().map(|m| m as i64);
            items.push(Item {
                path,
                size: h.size().unwrap_or(0),
                when: mtime.map(|m| (m, abs_time(m))),
                dir: kind.is_dir(),
                link: if kind.is_symlink() || kind.is_hard_link() {
                    e.link_name().ok().flatten().map(|l| l.display().to_string())
                } else {
                    None
                },
                locked: false,
            });
            if items.len() >= 100_000 || started.elapsed() > Duration::from_secs(4) {
                cut = Some(format!("stopped after {} entries: the archive is big", items.len()));
                break;
            }
        }
    }
    if let Some(mut ch) = child {
        let _ = ch.kill();
        let _ = ch.wait();
    }
    if items.is_empty() {
        p.head.push(note("could not read a file list (damaged, or not a tar?)", t));
        return;
    }
    show(items, None, cut.as_deref(), req, p);
}

/// `7z l -slt`: one "Key = value" per line, which does not shift like the
/// table does. A made-up password makes an archive with encrypted names
/// fail instead of asking for one on the terminal.
pub fn seven(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    let tool = if have("7z") {
        "7z"
    } else if have("7zz") {
        "7zz"
    } else {
        p.head.push(note("7z is not installed", t));
        return;
    };
    let mut cmd = Command::new(tool);
    cmd.args(["l", "-slt", "-pmatrix-picker-no-password", "--"]).arg(&req.path);
    let out = match run(&mut cmd, Duration::from_secs(10), 32 * 1024 * 1024) {
        Ok(o) => o,
        Err(e) => {
            p.head.push(note(format!("7z: {e}"), t));
            return;
        }
    };
    let text = String::from_utf8_lossy(&out.stdout);
    let mut items = Vec::new();
    let mut in_list = false;
    let mut cur: Option<Item> = None;
    let mut kind = None;
    for line in text.lines() {
        if line == "----------" {
            in_list = true;
            continue;
        }
        if !in_list {
            if let Some(k) = line.strip_prefix("Type = ") {
                kind = Some(k.to_string());
            }
            continue;
        }
        if let Some(v) = line.strip_prefix("Path = ") {
            if let Some(i) = cur.take()
                && !i.path.is_empty()
            {
                items.push(i);
            }
            cur = Some(Item { path: v.to_string(), size: 0, when: None, dir: false, link: None, locked: false });
        } else if let Some(i) = cur.as_mut() {
            if let Some(v) = line.strip_prefix("Size = ") {
                i.size = v.trim().parse().unwrap_or(0);
            } else if let Some(v) = line.strip_prefix("Modified = ") {
                let v = v.trim();
                if v.len() >= 16 {
                    let key: i64 = v.chars().filter(|c| c.is_ascii_digit()).take(14).collect::<String>().parse().unwrap_or(0);
                    i.when = Some((key, v[..16].to_string()));
                }
            } else if line == "Folder = +" {
                i.dir = true;
            } else if let Some(v) = line.strip_prefix("Attributes = ") {
                if v.starts_with('D') {
                    i.dir = true;
                }
            } else if line == "Encrypted = +" {
                i.locked = true;
            } else if let Some(v) = line.strip_prefix("Symbolic Link = ")
                && !v.is_empty()
            {
                i.link = Some(v.to_string());
            }
        }
    }
    if let Some(i) = cur.take()
        && !i.path.is_empty()
    {
        items.push(i);
    }
    if let Some(k) = kind {
        p.head.push(kv("format", k, t));
    }
    if items.is_empty() {
        p.head.push(note("could not read a file list (encrypted, damaged, or not an archive)", t));
        return;
    }
    show(items, None, None, req, p);
}

/// One compressed file: the start of what is inside.
pub fn compressed(req: &Request, c: Compressor, p: &mut Preview) {
    let t = &req.theme;
    let name = crate::util::file_name(&req.path);
    let inner = name.rsplit_once('.').map(|(a, _)| a.to_string()).unwrap_or(name);
    p.head.push(kv("inside", inner, t));
    p.head.push(Line::raw(""));
    let Some((tool, args)) = decompressor(c) else { return };
    if !have(tool) {
        p.body.push(note(format!("{tool} is not installed"), t));
        return;
    }
    let mut cmd = Command::new(tool);
    cmd.args(args).arg("--").arg(&req.path);
    let Ok(out) = run(&mut cmd, Duration::from_secs(5), 128 * 1024) else {
        p.body.push(note("could not decompress", t));
        return;
    };
    let head = &out.stdout[..out.stdout.len().min(512)];
    if super::text::looks_like_text(head) {
        p.body = plain_lines(&String::from_utf8_lossy(&out.stdout), 800, Style::new().fg(t.fg));
    } else if head.len() > 262 && &head[257..262] == b"ustar" {
        // A tar under a plain .gz name: list it as one.
        p.head.pop();
        tar(req, c, p);
    } else {
        p.body.push(note("binary inside; first bytes:", t));
        p.body.extend(super::text::hexdump(&out.stdout[..out.stdout.len().min(256)], t));
    }
}
