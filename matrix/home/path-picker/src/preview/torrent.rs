// torrent — a .torrent's files, read from its bencoded metadata, the way
// `ll` lists one (index, size, path; torrents carry no per-file dates), plus
// what the torrent itself says: info hash, pieces, trackers, creation.

use ratatui::style::Style;
use ratatui::text::{Line, Span};
use sha1::{Digest, Sha1};

use super::{Preview, Request, kv, note, section};
use crate::util::{abs_time, human_size, pad_left};

#[derive(Debug)]
enum B<'a> {
    Int(i64),
    Bytes(&'a [u8]),
    List(Vec<B<'a>>),
    /// The entries, and the dictionary's own bytes (the info hash is the
    /// SHA-1 of the "info" dictionary exactly as written).
    Dict(Vec<(&'a [u8], B<'a>)>, &'a [u8]),
}

fn parse<'a>(b: &'a [u8], i: &mut usize, depth: usize) -> Option<B<'a>> {
    if depth > 64 {
        return None;
    }
    match *b.get(*i)? {
        b'i' => {
            let end = b[*i..].iter().position(|&c| c == b'e')? + *i;
            let n = std::str::from_utf8(&b[*i + 1..end]).ok()?.parse().ok()?;
            *i = end + 1;
            Some(B::Int(n))
        }
        b'l' => {
            *i += 1;
            let mut v = Vec::new();
            while *b.get(*i)? != b'e' {
                v.push(parse(b, i, depth + 1)?);
            }
            *i += 1;
            Some(B::List(v))
        }
        b'd' => {
            let start = *i;
            *i += 1;
            let mut v = Vec::new();
            while *b.get(*i)? != b'e' {
                let B::Bytes(k) = parse(b, i, depth + 1)? else { return None };
                let val = parse(b, i, depth + 1)?;
                v.push((k, val));
            }
            *i += 1;
            Some(B::Dict(v, &b[start..*i]))
        }
        b'0'..=b'9' => {
            let colon = b[*i..].iter().position(|&c| c == b':')? + *i;
            let n: usize = std::str::from_utf8(&b[*i..colon]).ok()?.parse().ok()?;
            let s = b.get(colon + 1..colon + 1 + n)?;
            *i = colon + 1 + n;
            Some(B::Bytes(s))
        }
        _ => None,
    }
}

impl<'a> B<'a> {
    fn get(&self, key: &str) -> Option<&B<'a>> {
        match self {
            B::Dict(v, _) => v.iter().find(|(k, _)| *k == key.as_bytes()).map(|(_, v)| v),
            _ => None,
        }
    }

    fn str(&self) -> Option<String> {
        match self {
            B::Bytes(s) => Some(String::from_utf8_lossy(s).into_owned()),
            _ => None,
        }
    }

    fn int(&self) -> Option<i64> {
        match self {
            B::Int(n) => Some(*n),
            _ => None,
        }
    }
}

/// BEP 52 (v2) torrents keep files in a tree; v1 in a list.
fn tree_files(node: &B, prefix: &str, out: &mut Vec<(u64, String)>) {
    if let B::Dict(entries, _) = node {
        for (name, child) in entries {
            if name.is_empty() {
                let len = child.get("length").and_then(B::int).unwrap_or(0);
                out.push((len as u64, prefix.trim_end_matches('/').to_string()));
            } else {
                let n = String::from_utf8_lossy(name);
                tree_files(child, &format!("{prefix}{n}/"), out);
            }
        }
    }
}

fn url_encode(s: &str) -> String {
    s.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => (b as char).to_string(),
            _ => format!("%{b:02X}"),
        })
        .collect()
}

pub fn torrent(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    let Ok(bytes) = std::fs::read(&req.path) else { return };
    let mut i = 0;
    let Some(root) = parse(&bytes, &mut i, 0) else {
        p.head.push(note("not a valid torrent file", t));
        return;
    };
    let Some(info) = root.get("info") else {
        p.head.push(note("no info dictionary in this torrent", t));
        return;
    };
    let name = info.get("name").and_then(B::str).unwrap_or_else(|| "?".into());
    let mut files: Vec<(u64, String)> = Vec::new();
    if let Some(B::List(list)) = info.get("files") {
        for f in list {
            let len = f.get("length").and_then(B::int).unwrap_or(0) as u64;
            let path = match f.get("path") {
                Some(B::List(parts)) => parts.iter().filter_map(B::str).collect::<Vec<_>>().join("/"),
                _ => String::new(),
            };
            files.push((len, path));
        }
    } else if let Some(tree) = info.get("file tree") {
        tree_files(tree, "", &mut files);
    } else {
        files.push((info.get("length").and_then(B::int).unwrap_or(0) as u64, name.clone()));
    }
    let total: u64 = files.iter().map(|f| f.0).sum();
    p.head.push(Line::styled(name.clone(), Style::new().fg(t.fg).add_modifier(ratatui::style::Modifier::BOLD)));
    p.head.push(kv("size", format!("{} in {} file{}", human_size(total), files.len(), if files.len() == 1 { "" } else { "s" }), t));
    if let (Some(pl), Some(B::Bytes(pieces))) = (info.get("piece length").and_then(B::int), info.get("pieces")) {
        p.head.push(kv("pieces", format!("{} × {}", pieces.len() / 20, human_size(pl as u64)), t));
    }
    if let B::Dict(_, raw) = info {
        let hash: String = Sha1::digest(raw).iter().map(|b| format!("{b:02x}")).collect();
        p.head.push(kv("info hash", hash.clone(), t));
        p.head.push(kv("magnet", format!("magnet:?xt=urn:btih:{hash}&dn={}", url_encode(&name)), t));
    }
    if info.get("private").and_then(B::int) == Some(1) {
        p.head.push(kv("private", "yes (trackers only, no DHT)", t));
    }
    if let Some(d) = root.get("creation date").and_then(B::int) {
        p.head.push(kv("created", abs_time(d), t));
    }
    if let Some(c) = root.get("created by").and_then(B::str) {
        p.head.push(kv("made with", c, t));
    }
    if let Some(c) = root.get("comment").and_then(B::str) {
        p.head.push(kv("comment", c, t));
    }
    let mut trackers: Vec<String> = Vec::new();
    if let Some(B::List(tiers)) = root.get("announce-list") {
        for tier in tiers {
            if let B::List(urls) = tier {
                trackers.extend(urls.iter().filter_map(B::str));
            }
        }
    }
    if trackers.is_empty()
        && let Some(a) = root.get("announce").and_then(B::str)
    {
        trackers.push(a);
    }
    if !trackers.is_empty() {
        let more = if trackers.len() > 3 { format!(" (+{} more)", trackers.len() - 3) } else { String::new() };
        p.head.push(kv("trackers", format!("{}{more}", trackers[..trackers.len().min(3)].join(", ")), t));
    }
    p.head.push(Line::raw(""));
    p.body.push(section("Files (in torrent order: torrents carry no dates)", t));
    let w = files.len().to_string().len();
    for (n, (len, path)) in files.into_iter().enumerate().take(5000) {
        p.body.push(Line::from(vec![
            Span::styled(format!("{}  ", pad_left(&(n + 1).to_string(), w)), Style::new().fg(t.accent)),
            Span::styled(format!("{}  ", pad_left(&human_size(len), 9)), Style::new().fg(t.fg)),
            Span::styled(path, Style::new().fg(t.fg)),
        ]));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn single_and_multi() {
        let single = b"d8:announce3:url4:infod6:lengthi1234e4:name5:a.iso12:piece lengthi16384e6:pieces20:aaaaaaaaaaaaaaaaaaaaee";
        let mut i = 0;
        let root = parse(single, &mut i, 0).unwrap();
        let info = root.get("info").unwrap();
        assert_eq!(info.get("length").and_then(B::int), Some(1234));
        if let B::Dict(_, raw) = info {
            assert!(raw.starts_with(b"d6:length"));
            assert!(raw.ends_with(b"e"));
        } else {
            panic!();
        }
        let multi = b"d4:infod5:filesld6:lengthi10e4:pathl1:a5:b.txteed6:lengthi5e4:pathl4:c.mdeee4:name1:xee";
        let mut i = 0;
        let root = parse(multi, &mut i, 0).unwrap();
        let Some(B::List(files)) = root.get("info").unwrap().get("files") else { panic!() };
        assert_eq!(files.len(), 2);
    }

    #[test]
    fn magnet_name() {
        assert_eq!(url_encode("a b+c"), "a%20b%2Bc");
    }
}
