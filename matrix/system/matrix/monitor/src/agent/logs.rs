// logs — every log `matrix log <kind>` can read on this host, followed.
//
// The files are the ones MATRIX_LOG_PATHS_JSON names for this host (logPaths
// and matrix-logger targets, from its host file's matrix.machine.logs): one JSON
// record per line, in the shape log_output writes. They are sent as they
// are; the screen reads the same fields `matrix log` does.
//
// On start each file's recent past is sent (the backlog: the last two days,
// at most a few thousand lines), then every line appended from then on.
// matrix-logger rolls a file over by renaming it to <file>.1 and starting
// an empty one; a new inode (or a file that got shorter) is reopened from
// its start.

use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::os::unix::fs::MetadataExt;
use std::sync::Arc;
use std::time::Duration;

use serde_json::Value;

use crate::agent::{Ctx, Emit};
use crate::proto::{BacklogDone, Msg, Rec};
use crate::util;

/// Not event logs: the network-device ones are a scan of every device every
/// minute (the Security tab asks for the device list instead), and the
/// -list/-names files are JSON state, not records.
const SKIP: [&str; 3] = ["network-device-logs", "network-device-list", "network-device-names"];

const BACKLOG_SECS: f64 = 2.0 * 86400.0;

fn cap(kind: &str) -> usize {
    match kind {
        "sync-backup" => 4000,
        "file-changes" | "file-watch" | "syncthing" | "login" => 1500,
        _ => 800,
    }
}

struct Follow {
    kind: String,
    path: String,
    ino: u64,
    offset: u64,
    partial: Vec<u8>,
}

/// The worker names its logs in start order and publishes a status only
/// after the scan, any switch and the final log line. Manual runs count too.
pub fn last_security_run(builds: &std::path::Path) -> Option<std::ffi::OsString> {
    std::fs::read_dir(builds).ok()?
        .flatten()
        .map(|entry| entry.file_name())
        .filter(|name| name.to_str().is_some_and(|s| s.starts_with("security-") && s.ends_with(".log.status")))
        .max()
}

pub fn run(ctx: Arc<Ctx>, emit: Emit) {
    let targets: Vec<(String, String)> =
        crate::config::own_logs(&ctx.host).into_iter().filter(|(k, _)| !SKIP.contains(&k.as_str())).collect();

    let since = util::now() - BACKLOG_SECS;
    let mut follows: Vec<Follow> = Vec::new();
    let mut kinds = Vec::new();
    for (kind, path) in &targets {
        if !looks_like_records(path) {
            continue;
        }
        let (lines, ino, size) = backlog(path, cap(kind), since);
        for line in lines {
            if let Some(r) = record(&line) {
                emit(Msg::Rec(Rec { kind: kind.clone(), backlog: true, r }));
            }
        }
        kinds.push(kind.clone());
        follows.push(Follow { kind: kind.clone(), path: path.clone(), ino, offset: size, partial: Vec::new() });
    }
    emit(Msg::BacklogDone(BacklogDone { kinds }));

    loop {
        std::thread::sleep(Duration::from_millis(700));
        for f in follows.iter_mut() {
            for line in f.poll() {
                if let Some(r) = record(&line) {
                    emit(Msg::Rec(Rec { kind: f.kind.clone(), backlog: false, r }));
                }
            }
        }
    }
}

/// A file of records, or a JSON document that only happens to be in the
/// list? A missing or empty file counts as records: it is one that has not
/// been written yet.
fn looks_like_records(path: &str) -> bool {
    let Ok(mut f) = File::open(path) else { return true };
    let mut buf = vec![0u8; 4096];
    let n = f.read(&mut buf).unwrap_or(0);
    if n == 0 {
        return true;
    }
    let text = String::from_utf8_lossy(&buf[..n]);
    let first = text.lines().next().unwrap_or("").trim();
    match serde_json::from_str::<Value>(first) {
        Ok(Value::Object(o)) => o.contains_key("epoch") || o.contains_key("date") || o.contains_key("service"),
        _ => false,
    }
}

/// The last `max` lines written since `since`, oldest first — read from the
/// end of the file in blocks, so a 26 MB log costs what its tail costs. When
/// the live file is short (just rolled over), the rest comes from <file>.1.
fn backlog(path: &str, max: usize, since: f64) -> (Vec<String>, u64, u64) {
    let meta = std::fs::metadata(path).ok();
    let ino = meta.as_ref().map(|m| m.ino()).unwrap_or(0);
    let size = meta.as_ref().map(|m| m.len()).unwrap_or(0);
    let (mut lines, done) = tail_lines(path, max, since);
    if lines.len() < max && !done {
        let (mut older, _) = tail_lines(&format!("{path}.1"), max - lines.len(), since);
        older.append(&mut lines);
        lines = older;
    }
    (lines, ino, size)
}

fn epoch_of(line: &str) -> Option<f64> {
    // Cheap: find "epoch":"123" without parsing the whole record.
    let i = line.find("\"epoch\":")?;
    let rest = line[i + 8..].trim_start().trim_start_matches('"');
    let end = rest.find(|c: char| !c.is_ascii_digit() && c != '.').unwrap_or(rest.len());
    rest[..end].parse().ok()
}

/// The lines, and whether it stopped at a line older than `since` (so an
/// older file has nothing newer to add).
fn tail_lines(path: &str, max: usize, since: f64) -> (Vec<String>, bool) {
    let Ok(mut f) = File::open(path) else { return (Vec::new(), false) };
    let Ok(len) = f.seek(SeekFrom::End(0)) else { return (Vec::new(), false) };
    let mut done = false;
    let mut pos = len;
    let mut rest: Vec<u8> = Vec::new();
    let mut out: Vec<String> = Vec::new();
    const BLOCK: u64 = 64 * 1024;
    'outer: while pos > 0 && out.len() < max {
        let start = pos.saturating_sub(BLOCK);
        let mut buf = vec![0u8; (pos - start) as usize];
        if f.seek(SeekFrom::Start(start)).is_err() || f.read_exact(&mut buf).is_err() {
            break;
        }
        buf.extend_from_slice(&rest);
        // Everything before the first newline may be the end of an earlier
        // line: keep it for the next block, unless this is the file's start.
        let cut = if start == 0 { 0 } else { buf.iter().position(|b| *b == b'\n').map(|i| i + 1).unwrap_or(buf.len()) };
        rest = buf[..cut].to_vec();
        for line in buf[cut..].split(|b| *b == b'\n').rev() {
            if line.is_empty() {
                continue;
            }
            let s = String::from_utf8_lossy(line).into_owned();
            if let Some(e) = epoch_of(&s) {
                if e < since {
                    done = true;
                    break 'outer;
                }
            }
            out.push(s);
            if out.len() >= max {
                break 'outer;
            }
        }
        pos = start;
    }
    out.reverse();
    (out, done)
}

impl Follow {
    fn poll(&mut self) -> Vec<String> {
        let Ok(meta) = std::fs::metadata(&self.path) else { return Vec::new() };
        if meta.ino() != self.ino || meta.len() < self.offset {
            self.ino = meta.ino();
            self.offset = 0;
            self.partial.clear();
        }
        if meta.len() == self.offset {
            return Vec::new();
        }
        let Ok(mut f) = File::open(&self.path) else { return Vec::new() };
        if f.seek(SeekFrom::Start(self.offset)).is_err() {
            return Vec::new();
        }
        // At most 4 MB per round: a burst is caught up over a few rounds.
        let want = (meta.len() - self.offset).min(4 * 1024 * 1024);
        let mut buf = vec![0u8; want as usize];
        let Ok(n) = f.read(&mut buf) else { return Vec::new() };
        buf.truncate(n);
        self.offset += n as u64;
        let mut data = std::mem::take(&mut self.partial);
        data.extend_from_slice(&buf);
        let mut out = Vec::new();
        let mut start = 0;
        for (i, b) in data.iter().enumerate() {
            if *b == b'\n' {
                if i > start {
                    out.push(String::from_utf8_lossy(&data[start..i]).into_owned());
                }
                start = i + 1;
            }
        }
        self.partial = data[start..].to_vec();
        out
    }
}

/// One line as a record, with its long text fields cut: a failed rsync can
/// write pages into "log", and the screen shows one line of it.
fn record(line: &str) -> Option<Value> {
    let mut v: Value = serde_json::from_str(line).ok()?;
    let o = v.as_object_mut()?;
    for key in ["log", "data", "source", "target"] {
        if let Some(Value::String(s)) = o.get_mut(key) {
            if s.len() > 1200 {
                let mut end = 1200;
                while !s.is_char_boundary(end) {
                    end -= 1;
                }
                s.truncate(end);
                s.push('…');
            }
        }
    }
    Some(v)
}

/// Follow only new file records. Opening the bar must not replay old changes.
/// Sample live state even on machines without a configured journal export.
pub fn files(ctx: &Ctx, emit: Emit) {
    let mut tails: Vec<_> = crate::config::own_logs(&ctx.host).into_iter()
        .filter(|(kind, _)| matches!(kind.as_str(), "file" | "file-changes" | "file-watch"))
        .map(|(kind, path)| {
            let (ino, offset) = std::fs::metadata(&path).map(|m| (m.ino(), m.len())).unwrap_or_default();
            Follow { kind, path, ino, offset, partial: Vec::new() }
        }).collect();
    loop {
        emit(Msg::Ops(super::extras::fct_ops(ctx)));
        for tail in &mut tails {
            for line in tail.poll() {
                if let Some(r) = record(&line) {
                    emit(Msg::Rec(Rec { kind: tail.kind.clone(), backlog: false, r }));
                }
            }
        }
        std::thread::sleep(Duration::from_millis(750));
    }
}
