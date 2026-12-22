// apk — Android apps. An APK's name, version, SDK levels, permissions and
// icon come from `aapt2 dump badging`; an app bundle (.aab) has its manifest
// in protobuf, read here. Both get the file's SHA-256 and the signing
// certificate's SHA-256 (the same digest `apksigner verify --print-certs`
// prints, which F-Droid and Obtainium check), read from the APK signing
// block (v2/v3) or the JAR signature (v1).

use std::io::{Read, Seek, SeekFrom};
use std::process::Command;
use std::time::Duration;

use ratatui::style::Style;
use ratatui::text::{Line, Span};
use sha2::{Digest, Sha256};

use super::{Preview, Request, kv, note, section};
use crate::graphics::{Fit, Picture};
use crate::util::{have, run};

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn file_sha256(path: &std::path::Path) -> Option<String> {
    let mut f = std::fs::File::open(path).ok()?;
    let mut h = Sha256::new();
    let mut buf = vec![0u8; 1 << 20];
    loop {
        let n = f.read(&mut buf).ok()?;
        if n == 0 {
            break;
        }
        h.update(&buf[..n]);
    }
    Some(hex(&h.finalize()))
}

// ------------------------------------------------------------- DER

/// One DER element: its tag, its content, and all its bytes.
struct Tlv<'a> {
    tag: u8,
    content: &'a [u8],
    whole: &'a [u8],
}

fn tlv(b: &[u8]) -> Option<(Tlv<'_>, &[u8])> {
    let tag = *b.first()?;
    let first = *b.get(1)? as usize;
    let (len, hdr) = if first < 0x80 {
        (first, 2)
    } else {
        let n = first & 0x7f;
        if n == 0 || n > 4 {
            return None;
        }
        let mut len = 0usize;
        for i in 0..n {
            len = (len << 8) | *b.get(2 + i)? as usize;
        }
        (len, 2 + n)
    };
    let end = hdr.checked_add(len)?;
    if end > b.len() {
        return None;
    }
    Some((Tlv { tag, content: &b[hdr..end], whole: &b[..end] }, &b[end..]))
}

fn children(b: &[u8]) -> Vec<Tlv<'_>> {
    let mut out = Vec::new();
    let mut rest = b;
    while !rest.is_empty() {
        let Some((t, r)) = tlv(rest) else { break };
        out.push(t);
        rest = r;
    }
    out
}

/// The first certificate inside a PKCS#7 SignedData (a v1 .RSA/.DSA/.EC).
fn pkcs7_cert(der: &[u8]) -> Option<Vec<u8>> {
    let (ci, _) = tlv(der)?;
    let parts = children(ci.content);
    let explicit = parts.iter().find(|t| t.tag == 0xa0)?;
    let (signed, _) = tlv(explicit.content)?;
    let certs = children(signed.content).into_iter().find(|t| t.tag == 0xa0)?;
    let (first, _) = tlv(certs.content)?;
    Some(first.whole.to_vec())
}

struct CertInfo {
    subject: String,
    valid: String,
}

fn der_time(t: &Tlv) -> String {
    let s = String::from_utf8_lossy(t.content);
    let (y, rest) = if t.tag == 0x17 {
        let yy: u32 = s.get(0..2).and_then(|v| v.parse().ok()).unwrap_or(0);
        (if yy >= 50 { 1900 + yy } else { 2000 + yy }, s.get(2..).unwrap_or(""))
    } else {
        (s.get(0..4).and_then(|v| v.parse().ok()).unwrap_or(0), s.get(4..).unwrap_or(""))
    };
    format!("{y:04}-{}-{}", rest.get(0..2).unwrap_or("??"), rest.get(2..4).unwrap_or("??"))
}

fn cert_info(der: &[u8]) -> Option<CertInfo> {
    let (cert, _) = tlv(der)?;
    let (tbs, _) = tlv(cert.content)?;
    let mut f = children(tbs.content);
    if f.first().is_some_and(|t| t.tag == 0xa0) {
        f.remove(0);
    }
    // serial, signature, issuer, validity, subject
    let validity = f.get(3)?;
    let subject = f.get(4)?;
    let v = children(validity.content);
    let valid = match (v.first(), v.get(1)) {
        (Some(a), Some(b)) => format!("{} → {}", der_time(a), der_time(b)),
        _ => String::new(),
    };
    let mut names = Vec::new();
    for rdn in children(subject.content) {
        for atv in children(rdn.content) {
            let kv = children(atv.content);
            let (Some(oid), Some(val)) = (kv.first(), kv.get(1)) else { continue };
            let key = match oid.content {
                [0x55, 0x04, 0x03] => "CN",
                [0x55, 0x04, 0x0a] => "O",
                [0x55, 0x04, 0x0b] => "OU",
                [0x55, 0x04, 0x06] => "C",
                [0x55, 0x04, 0x07] => "L",
                [0x55, 0x04, 0x08] => "ST",
                _ => continue,
            };
            names.push(format!("{key}={}", String::from_utf8_lossy(val.content)));
        }
    }
    Some(CertInfo { subject: names.join(", "), valid })
}

// ------------------------------------------------------------- signing block

fn u32le(b: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_le_bytes(b.get(at..at + 4)?.try_into().ok()?))
}

fn u64le(b: &[u8], at: usize) -> Option<u64> {
    Some(u64::from_le_bytes(b.get(at..at + 8)?.try_into().ok()?))
}

/// A length-prefixed (u32) piece at the start of `b`, and what follows it.
fn lp(b: &[u8]) -> Option<(&[u8], &[u8])> {
    let n = u32le(b, 0)? as usize;
    let end = 4usize.checked_add(n)?;
    Some((b.get(4..end)?, b.get(end..)?))
}

/// The schemes an APK is signed with (2 and 3 here) and the first signer's
/// certificate.
fn signing_block(path: &std::path::Path) -> Option<(Vec<u8>, Vec<u8>)> {
    let mut f = std::fs::File::open(path).ok()?;
    let len = f.metadata().ok()?.len();
    let tail_len = len.min(65_535 + 22);
    f.seek(SeekFrom::Start(len - tail_len)).ok()?;
    let mut tail = vec![0u8; tail_len as usize];
    f.read_exact(&mut tail).ok()?;
    let eocd = (0..tail.len().saturating_sub(21)).rev().find(|&i| tail[i..i + 4] == [0x50, 0x4b, 0x05, 0x06])?;
    let cd_offset = u32le(&tail, eocd + 16)? as u64;
    if cd_offset < 32 {
        return None;
    }
    f.seek(SeekFrom::Start(cd_offset - 24)).ok()?;
    let mut footer = [0u8; 24];
    f.read_exact(&mut footer).ok()?;
    if &footer[8..24] != b"APK Sig Block 42" {
        return None;
    }
    let size = u64le(&footer, 0)?;
    if size > 64 * 1024 * 1024 || size + 8 > cd_offset {
        return None;
    }
    let start = cd_offset - size - 8;
    f.seek(SeekFrom::Start(start + 8)).ok()?;
    let mut block = vec![0u8; (size - 24) as usize];
    f.read_exact(&mut block).ok()?;
    let mut schemes = Vec::new();
    let mut cert = None;
    let mut i = 0usize;
    while i + 12 <= block.len() {
        let pair_len = u64le(&block, i)? as usize;
        let id = u32le(&block, i + 8)?;
        let value = block.get(i + 12..i + 8 + pair_len)?;
        let scheme = match id {
            0x7109_871a => Some(2u8),
            0xf053_68c0 => Some(3),
            0x1b93_ad61 => Some(31),
            _ => None,
        };
        if let Some(s) = scheme {
            schemes.push(s);
            if cert.is_none()
                && let Some((signers, _)) = lp(value)
                && let Some((signer, _)) = lp(signers)
                && let Some((signed, _)) = lp(signer)
                && let Some((_digests, rest)) = lp(signed)
                && let Some((certs, _)) = lp(rest)
                && let Some((c, _)) = lp(certs)
            {
                cert = Some(c.to_vec());
            }
        }
        i += 8 + pair_len;
    }
    Some((schemes, cert?))
}

fn v1_cert(z: &mut zip::ZipArchive<std::fs::File>) -> Option<Vec<u8>> {
    let name = z
        .file_names()
        .find(|n| {
            let u = n.to_uppercase();
            u.starts_with("META-INF/") && (u.ends_with(".RSA") || u.ends_with(".DSA") || u.ends_with(".EC"))
        })?
        .to_string();
    let mut f = z.by_name(&name).ok()?;
    let mut der = Vec::new();
    f.read_to_end(&mut der).ok()?;
    pkcs7_cert(&der)
}

fn signer_lines(path: &std::path::Path, z: Option<&mut zip::ZipArchive<std::fs::File>>, t: &crate::config::Theme) -> Vec<Line<'static>> {
    let mut out = vec![section("Signed", t)];
    let block = signing_block(path);
    let mut v1 = None;
    let has_v1 = if let Some(z) = z {
        v1 = v1_cert(z);
        v1.is_some()
    } else {
        false
    };
    let mut schemes: Vec<String> = Vec::new();
    if has_v1 {
        schemes.push("v1".into());
    }
    let cert = match block {
        Some((s, c)) => {
            schemes.extend(s.iter().map(|v| if *v == 31 { "v3.1".to_string() } else { format!("v{v}") }));
            Some(c)
        }
        None => v1,
    };
    let Some(cert) = cert else {
        out.push(note("not signed", t));
        return out;
    };
    out.push(kv("schemes", schemes.join(" "), t));
    if let Some(info) = cert_info(&cert) {
        if !info.subject.is_empty() {
            out.push(kv("signer", info.subject, t));
        }
        if !info.valid.is_empty() {
            out.push(kv("valid", info.valid, t));
        }
    }
    out.push(kv("cert SHA-256", hex(&Sha256::digest(&cert)), t));
    out
}

// ------------------------------------------------------------- icons

fn density_rank(path: &str) -> u32 {
    for (d, r) in [("xxxhdpi", 6), ("xxhdpi", 5), ("xhdpi", 4), ("hdpi", 3), ("mdpi", 2), ("ldpi", 1), ("anydpi", 0)] {
        if path.contains(d) {
            return r;
        }
    }
    0
}

fn is_bitmap(p: &str) -> bool {
    let l = p.to_lowercase();
    l.ends_with(".png") || l.ends_with(".webp") || l.ends_with(".jpg")
}

/// The best icon file in the archive: the named one when it is a bitmap,
/// else a bitmap of the same name in another density, else ic_launcher.
fn pick_icon(names: &[String], wanted: &[String], prefix: &str) -> Option<String> {
    if let Some(w) = wanted.iter().find(|w| is_bitmap(w) && names.contains(w)) {
        return Some(w.clone());
    }
    let stems: Vec<String> = wanted
        .iter()
        .filter_map(|w| w.rsplit('/').next())
        .map(|f| f.rsplit_once('.').map(|(s, _)| s.to_string()).unwrap_or_else(|| f.to_string()))
        .chain(["ic_launcher".to_string(), "ic_launcher_round".into(), "ic_launcher_foreground".into()])
        .collect();
    for stem in stems {
        let mut found: Vec<&String> = names
            .iter()
            .filter(|n| {
                n.starts_with(&format!("{prefix}res/"))
                    && is_bitmap(n)
                    && n.rsplit('/').next().and_then(|f| f.rsplit_once('.')).map(|(s, _)| s) == Some(stem.as_str())
            })
            .collect();
        found.sort_by_key(|n| std::cmp::Reverse(density_rank(n)));
        if let Some(f) = found.first() {
            return Some((*f).clone());
        }
    }
    None
}

fn icon_picture(z: &mut zip::ZipArchive<std::fs::File>, name: &str, req: &Request, rows: u16) -> Option<Picture> {
    let mut f = z.by_name(name).ok()?;
    let mut bytes = Vec::new();
    f.read_to_end(&mut bytes).ok()?;
    let img = image::load_from_memory(&bytes).ok()?.to_rgba8();
    let fit = Fit { rows, ..req.fit };
    Some(Picture::new(&img, fit))
}

fn contents_line(names: &[String], prefix: &str, t: &crate::config::Theme) -> Line<'static> {
    let dex = names.iter().filter(|n| n.starts_with(&format!("{prefix}dex/")) || (n.starts_with("classes") && n.ends_with(".dex"))).count();
    let mut abis: Vec<String> = names
        .iter()
        .filter_map(|n| n.strip_prefix(&format!("{prefix}lib/"))?.split('/').next().map(String::from))
        .collect();
    abis.sort();
    abis.dedup();
    let mut parts = vec![format!("{} entries", names.len())];
    if dex > 0 {
        parts.push(format!("{dex} dex"));
    }
    if !abis.is_empty() {
        parts.push(format!("native: {}", abis.join(" ")));
    }
    kv("contents", parts.join(" · "), t)
}

// ------------------------------------------------------------- apk

fn quoted<'a>(line: &'a str, key: &str) -> Option<&'a str> {
    let pat = format!("{key}='");
    let start = line.find(&pat)? + pat.len();
    let end = line[start..].find('\'')? + start;
    Some(&line[start..end])
}

pub fn apk(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    let mut z = std::fs::File::open(&req.path).ok().and_then(|f| zip::ZipArchive::new(f).ok());
    let names: Vec<String> = z.as_ref().map(|z| z.file_names().map(String::from).collect()).unwrap_or_default();
    let mut icons: Vec<(u32, String)> = Vec::new();
    let mut lines: Vec<Line<'static>> = Vec::new();
    let mut perms = Vec::new();
    if have("aapt2") {
        let mut cmd = Command::new("aapt2");
        cmd.args(["dump", "badging"]).arg(&req.path);
        if let Ok(out) = run(&mut cmd, Duration::from_secs(10), 4 * 1024 * 1024) {
            let text = String::from_utf8_lossy(&out.stdout);
            let (mut label, mut pkg, mut vname, mut vcode, mut min, mut target, mut launch) = Default::default();
            let mut native = String::new();
            for l in text.lines() {
                if l.starts_with("package:") {
                    pkg = quoted(l, "name").map(String::from);
                    vname = quoted(l, "versionName").map(String::from);
                    vcode = quoted(l, "versionCode").map(String::from);
                } else if let Some(v) = l.strip_prefix("application-label:") {
                    label = Some(v.trim_matches('\'').to_string());
                } else if let Some(v) = l.strip_prefix("minSdkVersion:").or_else(|| l.strip_prefix("sdkVersion:")) {
                    min = Some(v.trim_matches('\'').to_string());
                } else if let Some(v) = l.strip_prefix("targetSdkVersion:") {
                    target = Some(v.trim_matches('\'').to_string());
                } else if l.starts_with("uses-permission:") {
                    if let Some(n) = quoted(l, "name") {
                        perms.push(n.trim_start_matches("android.permission.").to_string());
                    }
                } else if let Some(rest) = l.strip_prefix("application-icon-") {
                    if let Some((d, path)) = rest.split_once(':') {
                        icons.push((d.parse().unwrap_or(0), path.trim_matches('\'').to_string()));
                    }
                } else if l.starts_with("launchable-activity:") {
                    launch = quoted(l, "name").map(String::from);
                } else if let Some(v) = l.strip_prefix("native-code:") {
                    native = v.replace('\'', "").trim().to_string();
                }
            }
            if let Some(l) = label {
                lines.push(Line::styled(l, Style::new().fg(t.fg).add_modifier(ratatui::style::Modifier::BOLD)));
            }
            if let Some(v) = pkg {
                lines.push(kv("package", v, t));
            }
            match (vname, vcode) {
                (Some(n), Some(c)) => lines.push(kv("version", format!("{n} (code {c})"), t)),
                (Some(n), None) => lines.push(kv("version", n, t)),
                (None, Some(c)) => lines.push(kv("version", format!("code {c}"), t)),
                _ => {}
            }
            let sdk: Vec<String> = [min.map(|m| format!("min {m} ({})", android_name(&m))), target.map(|m| format!("target {m} ({})", android_name(&m)))]
                .into_iter()
                .flatten()
                .collect();
            if !sdk.is_empty() {
                lines.push(kv("Android", sdk.join(" · "), t));
            }
            if !native.is_empty() {
                lines.push(kv("native", native, t));
            }
            if let Some(a) = launch {
                lines.push(kv("opens", a, t));
            }
        }
    } else {
        lines.push(note("aapt2 is not installed: no name or version", t));
    }
    let size_hash = file_sha256(&req.path).unwrap_or_else(|| "?".into());
    lines.push(kv("SHA-256", size_hash, t));
    lines.push(contents_line(&names, "", t));

    icons.sort_by_key(|(d, _)| std::cmp::Reverse(*d));
    let wanted: Vec<String> = icons.into_iter().map(|(_, p)| p).collect();
    if let Some(z) = z.as_mut()
        && let Some(icon) = pick_icon(&names, &wanted, "")
    {
        p.picture = icon_picture(z, &icon, req, 6);
    }
    p.head.push(Line::raw(""));
    p.body = lines;
    p.body.push(Line::raw(""));
    p.body.extend(signer_lines(&req.path, z.as_mut(), t));
    if !perms.is_empty() {
        p.body.push(Line::raw(""));
        p.body.push(section(&format!("Permissions ({})", perms.len()), t));
        for perm in perms {
            p.body.push(Line::from(vec![Span::styled(format!("  {perm}"), Style::new().fg(t.fg_dim))]));
        }
    }
}

/// "34" -> "Android 14".
fn android_name(sdk: &str) -> String {
    let n: u32 = sdk.parse().unwrap_or(0);
    let v = match n {
        36 => "16",
        35 => "15",
        34 => "14",
        33 => "13",
        32 => "12L",
        31 => "12",
        30 => "11",
        29 => "10",
        28 => "9",
        27 => "8.1",
        26 => "8.0",
        25 => "7.1",
        24 => "7.0",
        23 => "6.0",
        22 => "5.1",
        21 => "5.0",
        19 | 20 => "4.4",
        16..=18 => "4.1–4.3",
        n if n > 36 => return format!("Android {}", n - 20),
        _ => return format!("API {n}"),
    };
    format!("Android {v}")
}

// ------------------------------------------------------------- aab

/// Protocol buffers, just enough to walk aapt2's XmlNode.
struct Pb<'a> {
    b: &'a [u8],
    i: usize,
}

enum Wire<'a> {
    Varint(u64),
    Bytes(&'a [u8]),
    Skip,
}

impl<'a> Pb<'a> {
    fn new(b: &'a [u8]) -> Self {
        Self { b, i: 0 }
    }

    fn varint(&mut self) -> Option<u64> {
        let mut v = 0u64;
        for shift in (0..64).step_by(7) {
            let byte = *self.b.get(self.i)?;
            self.i += 1;
            v |= ((byte & 0x7f) as u64) << shift;
            if byte & 0x80 == 0 {
                return Some(v);
            }
        }
        None
    }

    fn next(&mut self) -> Option<(u32, Wire<'a>)> {
        if self.i >= self.b.len() {
            return None;
        }
        let key = self.varint()?;
        let field = (key >> 3) as u32;
        let wire = match key & 7 {
            0 => Wire::Varint(self.varint()?),
            1 => {
                self.i += 8;
                Wire::Skip
            }
            2 => {
                let n = self.varint()? as usize;
                let end = self.i.checked_add(n)?;
                let s = self.b.get(self.i..end)?;
                self.i = end;
                Wire::Bytes(s)
            }
            5 => {
                self.i += 4;
                Wire::Skip
            }
            _ => return None,
        };
        Some((field, wire))
    }
}

#[derive(Default, Debug)]
struct XmlEl {
    name: String,
    attrs: Vec<(String, String)>,
    children: Vec<XmlEl>,
}

/// An attribute's value: its text, else the int or the reference
/// ("mipmap/ic_launcher") compiled into it.
fn pb_attr(b: &[u8]) -> (String, String) {
    let (mut name, mut value, mut compiled) = (String::new(), String::new(), String::new());
    let mut pb = Pb::new(b);
    while let Some((f, w)) = pb.next() {
        match (f, w) {
            (2, Wire::Bytes(s)) => name = String::from_utf8_lossy(s).into_owned(),
            (3, Wire::Bytes(s)) => value = String::from_utf8_lossy(s).into_owned(),
            (6, Wire::Bytes(item)) => {
                let mut it = Pb::new(item);
                while let Some((f2, w2)) = it.next() {
                    match (f2, w2) {
                        // Reference { name = 3 }
                        (1, Wire::Bytes(r)) => {
                            let mut rp = Pb::new(r);
                            while let Some((f3, w3)) = rp.next() {
                                if let (3, Wire::Bytes(n)) = (f3, w3) {
                                    compiled = format!("@{}", String::from_utf8_lossy(n));
                                }
                            }
                        }
                        // String { value = 1 }
                        (2, Wire::Bytes(s)) | (3, Wire::Bytes(s)) => {
                            let mut sp = Pb::new(s);
                            while let Some((f3, w3)) = sp.next() {
                                if let (1, Wire::Bytes(v)) = (f3, w3) {
                                    compiled = String::from_utf8_lossy(v).into_owned();
                                }
                            }
                        }
                        // Primitive { int_decimal_value = 6, ... }
                        (7, Wire::Bytes(prim)) => {
                            let mut pp = Pb::new(prim);
                            while let Some((f3, w3)) = pp.next() {
                                if let (6 | 7, Wire::Varint(v)) = (f3, w3) {
                                    compiled = (v as u32 as i32).to_string();
                                }
                            }
                        }
                        _ => {}
                    }
                }
            }
            _ => {}
        }
    }
    (name, if value.is_empty() { compiled } else { value })
}

fn pb_element(b: &[u8], depth: usize) -> XmlEl {
    let mut el = XmlEl::default();
    let mut pb = Pb::new(b);
    while let Some((f, w)) = pb.next() {
        match (f, w) {
            (3, Wire::Bytes(s)) => el.name = String::from_utf8_lossy(s).into_owned(),
            (4, Wire::Bytes(a)) => el.attrs.push(pb_attr(a)),
            (5, Wire::Bytes(node)) if depth < 6 => {
                if let Some(child) = pb_node(node, depth + 1) {
                    el.children.push(child);
                }
            }
            _ => {}
        }
    }
    el
}

fn pb_node(b: &[u8], depth: usize) -> Option<XmlEl> {
    let mut pb = Pb::new(b);
    while let Some((f, w)) = pb.next() {
        if let (1, Wire::Bytes(e)) = (f, w) {
            return Some(pb_element(e, depth));
        }
    }
    None
}

impl XmlEl {
    fn get(&self, key: &str) -> Option<&str> {
        self.attrs.iter().find(|(k, _)| k == key).map(|(_, v)| v.as_str())
    }
}

pub fn aab(req: &Request, p: &mut Preview) {
    let t = &req.theme;
    let Some(mut z) = std::fs::File::open(&req.path).ok().and_then(|f| zip::ZipArchive::new(f).ok()) else {
        p.head.push(note("not a readable bundle", t));
        return;
    };
    let names: Vec<String> = z.file_names().map(String::from).collect();
    let mut lines = Vec::new();
    let mut perms = Vec::new();
    let mut icon_ref = None;
    let manifest = z.by_name("base/manifest/AndroidManifest.xml").ok().and_then(|mut f| {
        let mut b = Vec::new();
        f.read_to_end(&mut b).ok()?;
        pb_node(&b, 0)
    });
    if let Some(m) = manifest {
        if let Some(app) = m.children.iter().find(|c| c.name == "application") {
            if let Some(l) = app.get("label") {
                lines.push(Line::styled(l.to_string(), Style::new().fg(t.fg).add_modifier(ratatui::style::Modifier::BOLD)));
            }
            icon_ref = app.get("icon").map(String::from);
        }
        if let Some(v) = m.get("package") {
            lines.push(kv("package", v.to_string(), t));
        }
        match (m.get("versionName"), m.get("versionCode")) {
            (Some(n), Some(c)) => lines.push(kv("version", format!("{n} (code {c})"), t)),
            (Some(n), None) => lines.push(kv("version", n.to_string(), t)),
            (None, Some(c)) => lines.push(kv("version", format!("code {c}"), t)),
            _ => {}
        }
        if let Some(sdk) = m.children.iter().find(|c| c.name == "uses-sdk") {
            let parts: Vec<String> = [
                sdk.get("minSdkVersion").map(|v| format!("min {v} ({})", android_name(v))),
                sdk.get("targetSdkVersion").map(|v| format!("target {v} ({})", android_name(v))),
            ]
            .into_iter()
            .flatten()
            .collect();
            if !parts.is_empty() {
                lines.push(kv("Android", parts.join(" · "), t));
            }
        }
        for c in m.children.iter().filter(|c| c.name == "uses-permission") {
            if let Some(n) = c.get("name") {
                perms.push(n.trim_start_matches("android.permission.").to_string());
            }
        }
    } else {
        lines.push(note("no manifest found (base/manifest/AndroidManifest.xml)", t));
    }
    lines.push(kv("SHA-256", file_sha256(&req.path).unwrap_or_else(|| "?".into()), t));
    let modules: Vec<String> = {
        let mut m: Vec<String> = names
            .iter()
            .filter_map(|n| n.split_once("/manifest/").map(|(m, _)| m.to_string()))
            .collect();
        m.sort();
        m.dedup();
        m
    };
    lines.push(kv("modules", modules.join(", "), t));
    lines.push(contents_line(&names, "base/", t));
    let wanted: Vec<String> = icon_ref
        .map(|r| r.trim_start_matches('@').rsplit('/').next().unwrap_or("").to_string())
        .into_iter()
        .collect();
    if let Some(icon) = pick_icon(&names, &wanted, "base/") {
        p.picture = icon_picture(&mut z, &icon, req, 6);
    }
    p.head.push(Line::raw(""));
    p.body = lines;
    p.body.push(Line::raw(""));
    p.body.extend(signer_lines(&req.path, Some(&mut z), t));
    if !perms.is_empty() {
        p.body.push(Line::raw(""));
        p.body.push(section(&format!("Permissions ({})", perms.len()), t));
        for perm in perms {
            p.body.push(Line::styled(format!("  {perm}"), Style::new().fg(t.fg_dim)));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn badging_values() {
        let l = "package: name='org.fdroid.fdroid' versionCode='1022050' versionName='1.22.0' platformBuildVersionName='15'";
        assert_eq!(quoted(l, "name"), Some("org.fdroid.fdroid"));
        assert_eq!(quoted(l, "versionName"), Some("1.22.0"));
        assert_eq!(quoted(l, "versionCode"), Some("1022050"));
    }

    #[test]
    fn icons() {
        let names: Vec<String> = [
            "res/mipmap-anydpi-v26/ic_launcher.xml",
            "res/mipmap-hdpi-v4/ic_launcher.png",
            "res/mipmap-xxxhdpi-v4/ic_launcher.png",
            "res/mipmap-xxxhdpi-v4/ic_launcher_round.png",
        ]
        .map(String::from)
        .to_vec();
        let wanted = vec!["res/mipmap-anydpi-v26/ic_launcher.xml".to_string()];
        assert_eq!(pick_icon(&names, &wanted, "").as_deref(), Some("res/mipmap-xxxhdpi-v4/ic_launcher.png"));
        let wanted = vec!["res/mipmap-hdpi-v4/ic_launcher.png".to_string()];
        assert_eq!(pick_icon(&names, &wanted, "").as_deref(), Some("res/mipmap-hdpi-v4/ic_launcher.png"));
    }

    #[test]
    fn der_walk() {
        // SEQUENCE { INTEGER 5, SEQUENCE { OCTET STRING "hi" } }
        let der = [0x30, 0x09, 0x02, 0x01, 0x05, 0x30, 0x04, 0x04, 0x02, b'h', b'i'];
        let (top, rest) = tlv(&der).unwrap();
        assert!(rest.is_empty());
        let kids = children(top.content);
        assert_eq!(kids.len(), 2);
        assert_eq!(kids[1].whole.len(), 6);
    }

    #[test]
    fn protobuf_element() {
        // XmlNode{ element = XmlElement{ name="manifest", attribute={name="package", value="a.b"} } }
        let attr = [0x12, 7, b'p', b'a', b'c', b'k', b'a', b'g', b'e', 0x1a, 3, b'a', b'.', b'b'];
        let mut el = vec![0x1a, 8];
        el.extend_from_slice(b"manifest");
        el.push(0x22);
        el.push(attr.len() as u8);
        el.extend_from_slice(&attr);
        let mut node = vec![0x0a, el.len() as u8];
        node.extend_from_slice(&el);
        let m = pb_node(&node, 0).unwrap();
        assert_eq!(m.name, "manifest");
        assert_eq!(m.get("package"), Some("a.b"));
    }

    #[test]
    fn sdk_names() {
        assert_eq!(android_name("34"), "Android 14");
        assert_eq!(android_name("21"), "Android 5.0");
    }
}
