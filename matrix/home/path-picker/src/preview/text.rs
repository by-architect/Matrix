// text — text files (colored by bat, in the terminal's own colors, when bat
// is there) and, for anything else, what `file` says plus the first bytes in
// hex.

use std::io::Read;
use std::process::Command;
use std::time::Duration;

use ratatui::style::Style;
use ratatui::text::{Line, Span};

use super::{Preview, Request, kv, note};
use crate::util::{ansi_lines, have, plain_lines, run};

pub fn looks_like_text(head: &[u8]) -> bool {
    if head.contains(&0) {
        return false;
    }
    match std::str::from_utf8(head) {
        Ok(_) => true,
        // Cut in the middle of a character at the end: still text.
        Err(e) if e.error_len().is_none() => true,
        Err(_) => {
            let printable = head
                .iter()
                .filter(|&&b| b == b'\n' || b == b'\r' || b == b'\t' || (0x20..0x7f).contains(&b) || b >= 0xa0)
                .count();
            printable * 100 >= head.len() * 95
        }
    }
}

/// Prose reads better wrapped; code and data keep their lines.
fn is_prose(name: &str) -> bool {
    let n = name.to_lowercase();
    [".md", ".markdown", ".txt", ".rst", ".org", ".adoc", ".tex", ".rtf", ".srt", ".vtt", ".nfo"]
        .iter()
        .any(|e| n.ends_with(e))
        || matches!(n.as_str(), "readme" | "license" | "copying" | "authors" | "changelog" | "news" | "todo")
}

const MAX_READ: usize = 256 * 1024;

pub fn text(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    let mut buf = Vec::new();
    let size = std::fs::metadata(&req.path).map(|m| m.len()).unwrap_or(0);
    if let Ok(f) = std::fs::File::open(&req.path) {
        let _ = f.take(MAX_READ as u64).read_to_end(&mut buf);
    }
    let lines_here = buf.iter().filter(|&&b| b == b'\n').count();
    let count = if (buf.len() as u64) < size {
        format!("{lines_here}+ lines (first {} shown)", crate::util::human_size(buf.len() as u64))
    } else {
        let n = lines_here + usize::from(!buf.ends_with(b"\n") && !buf.is_empty());
        format!("{n} line{}", if n == 1 { "" } else { "s" })
    };
    p.head.push(Line::from(vec![super::label("text", t), Span::styled(count, Style::new().fg(t.fg_dim))]));
    p.head.push(Line::raw(""));
    p.wrap = is_prose(&crate::util::file_name(&req.path));

    // bat colors code in the terminal's own 16 colors (--theme=ansi), so it
    // matches the theme. Big files skip it: plain is instant.
    if size <= 2 * 1024 * 1024 && have("bat") {
        let mut cmd = Command::new("bat");
        cmd.args([
            "--color=always",
            "--style=plain",
            "--theme=ansi",
            "--paging=never",
            "--wrap=never",
            "--tabs=4",
            "--line-range=:800",
            "--",
        ])
        .arg(&req.path);
        if let Ok(out) = run(&mut cmd, Duration::from_secs(3), 2 * 1024 * 1024)
            && out.ok
            && !out.stdout.is_empty()
        {
            p.body = ansi_lines(&String::from_utf8_lossy(&out.stdout), 800);
            return;
        }
    }
    let text = String::from_utf8_lossy(&buf);
    p.body = plain_lines(&text, 800, Style::new().fg(t.fg));
}

pub fn binary(req: &Request, meta: &std::fs::Metadata, p: &mut Preview) {
    let t = &req.theme;
    if have("file") {
        let mut cmd = Command::new("file");
        cmd.arg("-b").arg("--").arg(&req.path);
        if let Ok(out) = run(&mut cmd, Duration::from_secs(2), 4096) {
            let d = String::from_utf8_lossy(&out.stdout).trim().to_string();
            if !d.is_empty() {
                for (i, part) in d.split(", ").enumerate() {
                    if i == 0 {
                        p.head.push(kv("type", part.to_string(), t));
                    } else if i < 8 {
                        p.head.push(Line::styled(format!("     {part}"), Style::new().fg(t.fg_dim)));
                    }
                }
            }
        }
    }
    p.head.push(Line::raw(""));
    let mut buf = vec![0u8; 512.min(meta.len() as usize)];
    let n = std::fs::File::open(&req.path)
        .and_then(|mut f| f.read(&mut buf))
        .unwrap_or(0);
    buf.truncate(n);
    p.body.push(note("first bytes:", t));
    p.body.extend(hexdump(&buf, t));
}

pub fn hexdump(bytes: &[u8], t: &crate::config::Theme) -> Vec<Line<'static>> {
    bytes
        .chunks(16)
        .enumerate()
        .map(|(i, row)| {
            let mut hex = String::new();
            for (j, b) in row.iter().enumerate() {
                if j == 8 {
                    hex.push(' ');
                }
                hex.push_str(&format!("{b:02x} "));
            }
            let ascii: String = row
                .iter()
                .map(|&b| if (0x20..0x7f).contains(&b) { b as char } else { '·' })
                .collect();
            Line::from(vec![
                Span::styled(format!("{:08x}  ", i * 16), Style::new().fg(t.fg_muted)),
                Span::styled(format!("{hex:<50}"), Style::new().fg(t.fg)),
                Span::styled(ascii, Style::new().fg(t.fg_dim)),
            ])
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn text_detection() {
        assert!(looks_like_text(b"plain ascii\n"));
        assert!(looks_like_text("türkçe metin ğüşiöç".as_bytes()));
        // A UTF-8 character cut at the end of the sample.
        let s = "abc ğ".as_bytes();
        assert!(looks_like_text(&s[..s.len() - 1]));
        assert!(!looks_like_text(b"\x7fELF\x02\x01\x01\0\0\0"));
    }
}
