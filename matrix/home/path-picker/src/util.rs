// util — small helpers every part uses: paths written the way the user
// writes them, sizes and dates for people, natural name order, ANSI colors
// turned into ratatui text, and running a helper tool with a time limit.

use std::cmp::Ordering;
use std::io::Read;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::OnceLock;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use unicode_width::{UnicodeWidthChar, UnicodeWidthStr};

pub fn home() -> &'static Path {
    static HOME: OnceLock<PathBuf> = OnceLock::new();
    HOME.get_or_init(|| {
        std::env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/"))
    })
}

/// "~/Documents" for anything below home, "mjolnir:~/Music" for a path on
/// another machine (machines.rs); the path itself otherwise.
pub fn tilde(p: &Path) -> String {
    if let Some(s) = crate::machines::show(p) {
        return s;
    }
    let h = home();
    if p == h {
        return "~".into();
    }
    match p.strip_prefix(h) {
        Ok(rest) if h != Path::new("/") => format!("~/{}", rest.display()),
        _ => p.display().to_string(),
    }
}

/// What the user typed, as an absolute path: "~", "~/x", "/x", or a name
/// below `cwd`.
pub fn expand(s: &str, cwd: &Path) -> PathBuf {
    if s == "~" {
        home().to_path_buf()
    } else if let Some(rest) = s.strip_prefix("~/") {
        home().join(rest)
    } else if s.starts_with('/') {
        PathBuf::from(s)
    } else {
        cwd.join(s)
    }
}

/// No trailing slashes (an app handed "/x/" may not cope), no "." parts.
pub fn normalize(p: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for c in p.components() {
        match c {
            std::path::Component::CurDir => {}
            std::path::Component::ParentDir => {
                out.pop();
            }
            other => out.push(other.as_os_str()),
        }
    }
    if out.as_os_str().is_empty() {
        out.push("/");
    }
    out
}

/// `s` as one word for a POSIX shell: 'it'\''s'.
pub fn sh_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

pub fn file_name(p: &Path) -> String {
    p.file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| p.display().to_string())
}

/// "3.1 MB": decimal units, like Nautilus and eza.
pub fn human_size(bytes: u64) -> String {
    const UNITS: [&str; 6] = ["kB", "MB", "GB", "TB", "PB", "EB"];
    if bytes < 1000 {
        return format!("{bytes} B");
    }
    let mut v = bytes as f64 / 1000.0;
    let mut i = 0;
    while v >= 1000.0 && i < UNITS.len() - 1 {
        v /= 1000.0;
        i += 1;
    }
    if v >= 100.0 {
        format!("{:.0} {}", v, UNITS[i])
    } else {
        format!("{:.1} {}", v, UNITS[i])
    }
}

pub fn now_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

pub fn system_time_secs(t: SystemTime) -> i64 {
    match t.duration_since(UNIX_EPOCH) {
        Ok(d) => d.as_secs() as i64,
        Err(e) => -(e.duration().as_secs() as i64),
    }
}

/// "now", "5m", "3h", "2d", "3w", "5mo", "2y": how long ago, in the space a
/// list column has.
pub fn rel_time(ts: i64) -> String {
    let d = now_secs() - ts;
    if d < 0 {
        return "future".into();
    }
    match d {
        0..=59 => "now".into(),
        60..=3599 => format!("{}m", d / 60),
        3600..=86_399 => format!("{}h", d / 3600),
        86_400..=604_799 => format!("{}d", d / 86_400),
        604_800..=2_629_799 => format!("{}w", d / 604_800),
        2_629_800..=31_557_599 => format!("{}mo", d / 2_629_800),
        _ => format!("{}y", d / 31_557_600),
    }
}

/// "2 hours ago": the same, written out, for the preview.
pub fn ago(ts: i64) -> String {
    let d = now_secs() - ts;
    let (n, unit) = match d {
        i64::MIN..=-1 => return "in the future".into(),
        0..=59 => return "just now".into(),
        60..=3599 => (d / 60, "minute"),
        3600..=86_399 => (d / 3600, "hour"),
        86_400..=2_629_799 => (d / 86_400, "day"),
        2_629_800..=31_557_599 => (d / 2_629_800, "month"),
        _ => (d / 31_557_600, "year"),
    };
    format!("{n} {unit}{} ago", if n == 1 { "" } else { "s" })
}

pub fn abs_time(ts: i64) -> String {
    use chrono::{Local, TimeZone};
    match Local.timestamp_opt(ts, 0) {
        chrono::LocalResult::Single(t) | chrono::LocalResult::Ambiguous(t, _) => {
            t.format("%Y-%m-%d %H:%M").to_string()
        }
        chrono::LocalResult::None => "?".into(),
    }
}

/// "1:02:03" or "4:05".
pub fn clock(secs: f64) -> String {
    let s = secs.max(0.0).round() as u64;
    let (h, m, s) = (s / 3600, (s / 60) % 60, s % 60);
    if h > 0 {
        format!("{h}:{m:02}:{s:02}")
    } else {
        format!("{m}:{s:02}")
    }
}

/// Names in the order people expect: "file2" before "file10", case
/// ignored, the exact spelling only breaking ties.
pub fn natural_cmp(a: &str, b: &str) -> Ordering {
    let (mut ai, mut bi) = (a.char_indices().peekable(), b.char_indices().peekable());
    loop {
        match (ai.peek().copied(), bi.peek().copied()) {
            (None, None) => return a.cmp(b),
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some((_, ca)), Some((_, cb))) => {
                if ca.is_ascii_digit() && cb.is_ascii_digit() {
                    let mut na = String::new();
                    while let Some(&(_, c)) = ai.peek() {
                        if !c.is_ascii_digit() {
                            break;
                        }
                        na.push(c);
                        ai.next();
                    }
                    let mut nb = String::new();
                    while let Some(&(_, c)) = bi.peek() {
                        if !c.is_ascii_digit() {
                            break;
                        }
                        nb.push(c);
                        bi.next();
                    }
                    let ta = na.trim_start_matches('0');
                    let tb = nb.trim_start_matches('0');
                    let ord = ta.len().cmp(&tb.len()).then_with(|| ta.cmp(tb));
                    if ord != Ordering::Equal {
                        return ord;
                    }
                } else {
                    let la = ca.to_lowercase().next().unwrap_or(ca);
                    let lb = cb.to_lowercase().next().unwrap_or(cb);
                    if la != lb {
                        return la.cmp(&lb);
                    }
                    ai.next();
                    bi.next();
                }
            }
        }
    }
}

/// "drwxr-xr-x", the way ls writes a mode.
pub fn perms_string(mode: u32, kind: char) -> String {
    let mut s = String::with_capacity(10);
    s.push(kind);
    let bits = [
        (0o400, 'r'),
        (0o200, 'w'),
        (0o100, 'x'),
        (0o040, 'r'),
        (0o020, 'w'),
        (0o010, 'x'),
        (0o004, 'r'),
        (0o002, 'w'),
        (0o001, 'x'),
    ];
    for (i, (bit, c)) in bits.iter().enumerate() {
        let set = mode & bit != 0;
        let ch = match i {
            2 if mode & 0o4000 != 0 => {
                if set {
                    's'
                } else {
                    'S'
                }
            }
            5 if mode & 0o2000 != 0 => {
                if set {
                    's'
                } else {
                    'S'
                }
            }
            8 if mode & 0o1000 != 0 => {
                if set {
                    't'
                } else {
                    'T'
                }
            }
            _ if set => *c,
            _ => '-',
        };
        s.push(ch);
    }
    s
}

pub fn user_name(uid: u32) -> String {
    let mut pwd: libc::passwd = unsafe { std::mem::zeroed() };
    let mut buf = vec![0 as libc::c_char; 4096];
    let mut result: *mut libc::passwd = std::ptr::null_mut();
    let rc = unsafe { libc::getpwuid_r(uid, &mut pwd, buf.as_mut_ptr(), buf.len(), &mut result) };
    if rc == 0 && !result.is_null() && !pwd.pw_name.is_null() {
        unsafe { std::ffi::CStr::from_ptr(pwd.pw_name) }
            .to_string_lossy()
            .into_owned()
    } else {
        uid.to_string()
    }
}

/// Cuts `s` to `width` columns, ending in "…" when it had to cut.
pub fn fit(s: &str, width: usize) -> String {
    if s.width() <= width {
        return s.to_string();
    }
    if width == 0 {
        return String::new();
    }
    let mut out = String::new();
    let mut w = 0;
    for c in s.chars() {
        let cw = c.width().unwrap_or(0);
        if w + cw + 1 > width {
            break;
        }
        out.push(c);
        w += cw;
    }
    out.push('…');
    out
}

/// Cuts the start instead: "…/deep/folder/name" keeps the end in view.
pub fn fit_start(s: &str, width: usize) -> String {
    if s.width() <= width {
        return s.to_string();
    }
    if width == 0 {
        return String::new();
    }
    let chars: Vec<char> = s.chars().collect();
    let mut w = 0;
    let mut start = chars.len();
    while start > 0 {
        let cw = chars[start - 1].width().unwrap_or(0);
        if w + cw + 1 > width {
            break;
        }
        w += cw;
        start -= 1;
    }
    let mut out = String::from("…");
    out.extend(&chars[start..]);
    out
}

pub fn pad_right(s: &str, width: usize) -> String {
    let w = s.width();
    if w >= width {
        s.to_string()
    } else {
        format!("{s}{}", " ".repeat(width - w))
    }
}

pub fn pad_left(s: &str, width: usize) -> String {
    let w = s.width();
    if w >= width {
        s.to_string()
    } else {
        format!("{}{s}", " ".repeat(width - w))
    }
}

// ------------------------------------------------------------- tools

/// A helper tool's output, or why there is none.
pub struct Output {
    pub stdout: Vec<u8>,
    pub ok: bool,
}

/// Runs `cmd` with no input, its output capped at `max` bytes, and kills it
/// after `timeout`. The child dies with the picker (PR_SET_PDEATHSIG), so a
/// closed window never leaves a stray ffmpeg behind.
pub fn run(cmd: &mut Command, timeout: Duration, max: usize) -> std::io::Result<Output> {
    cmd.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
    die_with_parent(cmd);
    let mut child = cmd.spawn()?;
    let mut stdout = child.stdout.take().expect("piped stdout");
    let (tx, rx) = crossbeam_channel::bounded(1);
    let reader = std::thread::spawn(move || {
        let mut buf = Vec::new();
        let mut chunk = [0u8; 65536];
        loop {
            match stdout.read(&mut chunk) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    let room = max.saturating_sub(buf.len());
                    buf.extend_from_slice(&chunk[..n.min(room)]);
                    if buf.len() >= max {
                        break;
                    }
                }
            }
        }
        let _ = tx.send(buf);
    });
    let buf = match rx.recv_timeout(timeout) {
        Ok(b) => b,
        Err(_) => {
            // The reader ends by itself once the pipe closes; a grandchild
            // holding it open must not hang the picker, so it is not joined.
            let _ = child.kill();
            let _ = child.wait();
            return Err(std::io::Error::new(std::io::ErrorKind::TimedOut, "timed out"));
        }
    };
    // Enough was read: whatever the tool still wants to write, it can stop.
    let full = buf.len() >= max;
    if full {
        let _ = child.kill();
    }
    let status = child.wait()?;
    let _ = reader.join();
    Ok(Output {
        stdout: buf,
        ok: status.success() || full,
    })
}

/// `std::fs::metadata`, given up after `limit`: a mount whose drive went
/// away can hold the call for a long time (an automount waits for the
/// drive). The thread asking is left behind then. None: no answer in time.
pub fn metadata_within(p: &Path, limit: Duration) -> Option<std::io::Result<std::fs::Metadata>> {
    let p = p.to_path_buf();
    let (tx, rx) = crossbeam_channel::bounded(1);
    std::thread::Builder::new()
        .name("metadata".into())
        .spawn(move || {
            let _ = tx.send(std::fs::metadata(&p));
        })
        .ok()?;
    rx.recv_timeout(limit).ok()
}

pub fn die_with_parent(cmd: &mut Command) {
    unsafe {
        cmd.pre_exec(|| {
            libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL);
            Ok(())
        });
    }
}

/// Is `name` a program on PATH?
pub fn have(name: &str) -> bool {
    static CACHE: OnceLock<std::sync::Mutex<std::collections::HashMap<String, bool>>> =
        OnceLock::new();
    let cache = CACHE.get_or_init(Default::default);
    if let Some(&v) = cache.lock().unwrap().get(name) {
        return v;
    }
    let found = std::env::var_os("PATH")
        .map(|paths| {
            std::env::split_paths(&paths).any(|dir| {
                let p = dir.join(name);
                std::fs::metadata(&p)
                    .map(|m| m.is_file() && std::os::unix::fs::PermissionsExt::mode(&m.permissions()) & 0o111 != 0)
                    .unwrap_or(false)
            })
        })
        .unwrap_or(false);
    cache.lock().unwrap().insert(name.to_string(), found);
    found
}

// ------------------------------------------------------------- ANSI

/// Turns a tool's colored output (eza, bat) into ratatui lines: the SGR
/// colors and bold/dim/italic/underline, every other escape dropped, tabs
/// expanded.
pub fn ansi_lines(text: &str, max_lines: usize) -> Vec<Line<'static>> {
    let mut lines = Vec::new();
    let mut style = Style::default();
    for raw in text.split('\n') {
        if lines.len() >= max_lines {
            break;
        }
        let mut spans: Vec<Span<'static>> = Vec::new();
        let mut cur = String::new();
        let mut col = 0usize;
        let mut chars = raw.chars().peekable();
        while let Some(c) = chars.next() {
            match c {
                '\x1b' => {
                    match chars.peek() {
                        Some('[') => {
                            chars.next();
                            let mut params = String::new();
                            let mut fin = ' ';
                            for p in chars.by_ref() {
                                if ('@'..='~').contains(&p) {
                                    fin = p;
                                    break;
                                }
                                params.push(p);
                            }
                            if fin == 'm' {
                                if !cur.is_empty() {
                                    spans.push(Span::styled(std::mem::take(&mut cur), style));
                                }
                                style = apply_sgr(style, &params);
                            }
                        }
                        Some(']') => {
                            // OSC (hyperlinks): skip to BEL or ESC \.
                            chars.next();
                            while let Some(p) = chars.next() {
                                if p == '\x07' {
                                    break;
                                }
                                if p == '\x1b' {
                                    chars.next();
                                    break;
                                }
                            }
                        }
                        _ => {
                            chars.next();
                        }
                    }
                }
                '\t' => {
                    let n = 4 - (col % 4);
                    cur.push_str(&" ".repeat(n));
                    col += n;
                }
                '\r' => {}
                c if c.is_control() => {}
                c => {
                    cur.push(c);
                    col += c.width().unwrap_or(0);
                }
            }
        }
        if !cur.is_empty() {
            spans.push(Span::styled(cur, style));
        }
        lines.push(Line::from(spans));
    }
    while lines.last().is_some_and(|l| l.spans.is_empty()) {
        lines.pop();
    }
    lines
}

fn apply_sgr(mut style: Style, params: &str) -> Style {
    if params.is_empty() {
        return Style::default();
    }
    let nums: Vec<u16> = params
        .split([';', ':'])
        .map(|p| p.parse().unwrap_or(0))
        .collect();
    let mut i = 0;
    while i < nums.len() {
        match nums[i] {
            0 => style = Style::default(),
            1 => style = style.add_modifier(Modifier::BOLD),
            2 => style = style.add_modifier(Modifier::DIM),
            3 => style = style.add_modifier(Modifier::ITALIC),
            4 => style = style.add_modifier(Modifier::UNDERLINED),
            7 => style = style.add_modifier(Modifier::REVERSED),
            9 => style = style.add_modifier(Modifier::CROSSED_OUT),
            22 => style = style.remove_modifier(Modifier::BOLD | Modifier::DIM),
            23 => style = style.remove_modifier(Modifier::ITALIC),
            24 => style = style.remove_modifier(Modifier::UNDERLINED),
            27 => style = style.remove_modifier(Modifier::REVERSED),
            29 => style = style.remove_modifier(Modifier::CROSSED_OUT),
            n @ 30..=37 => style = style.fg(Color::Indexed((n - 30) as u8)),
            n @ 90..=97 => style = style.fg(Color::Indexed((n - 90 + 8) as u8)),
            n @ 40..=47 => style = style.bg(Color::Indexed((n - 40) as u8)),
            n @ 100..=107 => style = style.bg(Color::Indexed((n - 100 + 8) as u8)),
            39 => style = style.fg(Color::Reset),
            49 => style = style.bg(Color::Reset),
            n @ (38 | 48) => {
                let color = match nums.get(i + 1) {
                    Some(5) => {
                        let c = nums.get(i + 2).copied().unwrap_or(0) as u8;
                        i += 2;
                        Some(Color::Indexed(c))
                    }
                    Some(2) => {
                        let r = nums.get(i + 2).copied().unwrap_or(0) as u8;
                        let g = nums.get(i + 3).copied().unwrap_or(0) as u8;
                        let b = nums.get(i + 4).copied().unwrap_or(0) as u8;
                        i += 4;
                        Some(Color::Rgb(r, g, b))
                    }
                    _ => None,
                };
                if let Some(c) = color {
                    style = if n == 38 { style.fg(c) } else { style.bg(c) };
                }
            }
            _ => {}
        }
        i += 1;
    }
    style
}

/// Plain text as lines, tabs expanded and control characters dropped.
pub fn plain_lines(text: &str, max_lines: usize, style: Style) -> Vec<Line<'static>> {
    text.split('\n')
        .take(max_lines)
        .map(|l| {
            let mut s = String::with_capacity(l.len());
            let mut col = 0;
            for c in l.chars() {
                match c {
                    '\t' => {
                        let n = 4 - (col % 4);
                        s.push_str(&" ".repeat(n));
                        col += n;
                    }
                    c if c.is_control() => {}
                    c => {
                        s.push(c);
                        col += c.width().unwrap_or(0);
                    }
                }
            }
            Line::styled(s, style)
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn natural_order() {
        let mut v = vec!["file10", "File2", "file1", "a", "file02b"];
        v.sort_by(|a, b| natural_cmp(a, b));
        assert_eq!(v, vec!["a", "file1", "File2", "file02b", "file10"]);
    }

    #[test]
    fn sizes() {
        assert_eq!(human_size(999), "999 B");
        assert_eq!(human_size(1000), "1.0 kB");
        assert_eq!(human_size(3_100_000), "3.1 MB");
        assert_eq!(human_size(250_000_000), "250 MB");
    }

    #[test]
    fn perms() {
        assert_eq!(perms_string(0o755, 'd'), "drwxr-xr-x");
        assert_eq!(perms_string(0o4755, '-'), "-rwsr-xr-x");
        assert_eq!(perms_string(0o1777, 'd'), "drwxrwxrwt");
    }

    #[test]
    fn fitting() {
        assert_eq!(fit("hello world", 6), "hello…");
        assert_eq!(fit_start("/a/b/c/name", 6), "…/name");
        assert_eq!(fit("short", 10), "short");
    }

    #[test]
    fn ansi() {
        let l = ansi_lines("\x1b[1;34mblue\x1b[0m plain\tx", 10);
        assert_eq!(l.len(), 1);
        assert_eq!(l[0].spans[0].content, "blue");
        assert!(l[0].spans[0].style.add_modifier.contains(Modifier::BOLD));
        assert_eq!(l[0].spans[1].content, " plain  x");
    }

    #[test]
    fn quoting() {
        assert_eq!(sh_quote("plain"), "'plain'");
        assert_eq!(sh_quote("it's"), "'it'\\''s'");
    }

    #[test]
    fn normalizing() {
        assert_eq!(normalize(Path::new("/a/b/../c/./")), PathBuf::from("/a/c"));
        assert_eq!(normalize(Path::new("/")), PathBuf::from("/"));
    }
}
