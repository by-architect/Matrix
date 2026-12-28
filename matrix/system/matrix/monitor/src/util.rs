// util — numbers as a person reads them, time, and running a command
// without letting it hang the caller.

use std::io::{Read, Write};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use unicode_width::{UnicodeWidthChar, UnicodeWidthStr};

pub fn now() -> f64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0)
}

/// 1.2 KB, 340 MB, 2.1 GB — decimal, like rsync and the sync logs.
pub fn bytes(n: u64) -> String {
    let n = n as f64;
    const UNITS: [&str; 6] = ["B", "KB", "MB", "GB", "TB", "PB"];
    let mut v = n;
    let mut i = 0;
    while v >= 1000.0 && i < UNITS.len() - 1 {
        v /= 1000.0;
        i += 1;
    }
    if i == 0 {
        format!("{} B", n as u64)
    } else if v >= 100.0 {
        format!("{:.0} {}", v, UNITS[i])
    } else if v >= 10.0 {
        format!("{:.1} {}", v, UNITS[i])
    } else {
        format!("{:.2} {}", v, UNITS[i])
    }
}

/// GiB for memory, which is counted in powers of two everywhere else.
pub fn gib(n: u64) -> String {
    let g = n as f64 / 1_073_741_824.0;
    if g >= 100.0 { format!("{g:.0}G") } else if g >= 10.0 { format!("{g:.1}G") } else { format!("{g:.2}G") }
}

pub fn rate(bps: f64) -> String {
    if bps < 1.0 {
        return "0 B/s".into();
    }
    format!("{}/s", bytes(bps as u64))
}

/// Short rate for tight cells: 1.2M, 340K, 12B.
pub fn rate_short(bps: f64) -> String {
    let v = bps.max(0.0);
    if v >= 1e9 {
        format!("{:.1}G", v / 1e9)
    } else if v >= 1e6 {
        format!("{:.1}M", v / 1e6)
    } else if v >= 1e3 {
        format!("{:.0}K", v / 1e3)
    } else {
        format!("{:.0}B", v)
    }
}

/// 45s, 4m 10s, 2h 5m, 3d 4h — two units at most, like matrix's own.
pub fn dur(secs: f64) -> String {
    let s = secs.max(0.0) as u64;
    if s < 60 {
        format!("{s}s")
    } else if s < 3600 {
        format!("{}m {}s", s / 60, s % 60)
    } else if s < 86400 {
        format!("{}h {}m", s / 3600, s % 3600 / 60)
    } else {
        format!("{}d {}h", s / 86400, s % 86400 / 3600)
    }
}

/// The same, one unit only: 45s, 4m, 2h, 3d.
pub fn dur_short(secs: f64) -> String {
    let s = secs.max(0.0) as u64;
    if s < 60 {
        format!("{s}s")
    } else if s < 3600 {
        format!("{}m", s / 60)
    } else if s < 86400 {
        format!("{}h", s / 3600)
    } else {
        format!("{}d", s / 86400)
    }
}

/// "just now", "4m ago", "2h ago", "3d ago" — relative_time from the CLI.
pub fn ago(epoch: f64) -> String {
    if epoch <= 0.0 {
        return "never".into();
    }
    let d = now() - epoch;
    if d < 0.0 {
        return format!("in {}", dur_short(-d));
    }
    if d < 45.0 {
        "just now".into()
    } else {
        format!("{} ago", dur_short(d))
    }
}

/// "in 4m", "in 2h"; past times read as "due".
pub fn until(epoch: f64) -> String {
    let d = epoch - now();
    if d <= 0.0 { "due".into() } else { format!("in {}", dur_short(d)) }
}

pub fn clock(epoch: f64) -> String {
    use chrono::{Local, TimeZone};
    match Local.timestamp_opt(epoch as i64, 0) {
        chrono::LocalResult::Single(t) => t.format("%H:%M:%S").to_string(),
        _ => "--:--:--".into(),
    }
}

/// 18:42 today, "Mon 18:42" this week, "12 Oct 18:42" before.
pub fn when(epoch: f64) -> String {
    use chrono::{Local, TimeZone};
    let Some(t) = Local.timestamp_opt(epoch as i64, 0).single() else { return "?".into() };
    let today = Local::now().date_naive();
    let days = (today - t.date_naive()).num_days();
    if days == 0 {
        t.format("%H:%M").to_string()
    } else if days < 7 {
        t.format("%a %H:%M").to_string()
    } else {
        t.format("%d %b %H:%M").to_string()
    }
}

/// Cut a string to `w` display columns, with … where it was cut.
pub fn trunc(s: &str, w: usize) -> String {
    if w == 0 {
        return String::new();
    }
    if UnicodeWidthStr::width(s) <= w {
        return s.to_string();
    }
    let mut out = String::new();
    let mut used = 0;
    for c in s.chars() {
        let cw = UnicodeWidthChar::width(c).unwrap_or(0);
        if used + cw + 1 > w {
            break;
        }
        out.push(c);
        used += cw;
    }
    out.push('…');
    out
}

/// Keep the end of a path, which is the part that says what it is:
/// …/Download/photo.jpg
pub fn trunc_left(s: &str, w: usize) -> String {
    if w == 0 {
        return String::new();
    }
    if UnicodeWidthStr::width(s) <= w {
        return s.to_string();
    }
    let chars: Vec<char> = s.chars().collect();
    let mut out: Vec<char> = Vec::new();
    let mut used = 0;
    for &c in chars.iter().rev() {
        let cw = UnicodeWidthChar::width(c).unwrap_or(0);
        if used + cw + 1 > w {
            break;
        }
        out.push(c);
        used += cw;
    }
    out.push('…');
    out.reverse();
    out.into_iter().collect()
}

pub fn width(s: &str) -> usize {
    UnicodeWidthStr::width(s)
}

/// Pad (or cut) to exactly `w` columns.
pub fn pad(s: &str, w: usize) -> String {
    let t = trunc(s, w);
    let n = width(&t);
    format!("{t}{}", " ".repeat(w.saturating_sub(n)))
}

pub fn pad_left(s: &str, w: usize) -> String {
    let t = trunc(s, w);
    let n = width(&t);
    format!("{}{t}", " ".repeat(w.saturating_sub(n)))
}

/// /home/sam/Downloads -> ~/Downloads, for any user's home.
pub fn tilde(path: &str) -> String {
    if let Some(rest) = path.strip_prefix("/home/") {
        if let Some(i) = rest.find('/') {
            return format!("~{}", &rest[i..]);
        }
        return "~".into();
    }
    path.to_string()
}

/// The last part of a path, which is what a person calls the file.
pub fn base(path: &str) -> &str {
    let p = path.trim_end_matches('/');
    p.rsplit('/').next().unwrap_or(p)
}

/// Run a command, give up after `limit`, and return what it printed.
/// stderr is dropped; an exit status other than 0 still returns stdout,
/// because several matrix commands say "something failed" that way while
/// printing a perfectly good answer.
pub fn run(cmd: &str, args: &[&str], limit: Duration) -> Option<String> {
    run_env(cmd, args, &[], limit).map(|(out, _)| out)
}

pub fn run_env(cmd: &str, args: &[&str], env: &[(&str, &str)], limit: Duration) -> Option<(String, i32)> {
    let mut c = Command::new(cmd);
    c.args(args).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
    for (k, v) in env {
        c.env(k, v);
    }
    let mut child = c.spawn().ok()?;
    let mut stdout = child.stdout.take()?;
    // Read on a thread: a chatty command fills the pipe and would block
    // forever on its own write while we sat in try_wait.
    let reader = std::thread::spawn(move || {
        let mut buf = Vec::new();
        let _ = stdout.read_to_end(&mut buf);
        buf
    });
    let start = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(s)) => break Some(s),
            Ok(None) => {
                if start.elapsed() > limit {
                    let _ = child.kill();
                    let _ = child.wait();
                    break None;
                }
                std::thread::sleep(Duration::from_millis(15));
            }
            Err(_) => break None,
        }
    };
    let buf = reader.join().unwrap_or_default();
    let status = status?;
    Some((String::from_utf8_lossy(&buf).into_owned(), status.code().unwrap_or(-1)))
}

/// Open a link with this machine's browser, without waiting for it. False
/// when xdg-open could not start.
pub fn open(url: &str) -> bool {
    match Command::new("xdg-open").arg(url).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn() {
        Ok(mut child) => {
            std::thread::spawn(move || child.wait());
            true
        }
        Err(_) => false,
    }
}

/// Put text on the clipboard of whoever sits at this screen: the desktop's
/// through wl-copy, and the terminal's own (which reaches over SSH) when
/// there is no desktop here or this may be an SSH session. True when the
/// desktop took it: a terminal does not answer.
pub fn copy(text: &str) -> bool {
    let env = crate::agent::actions::session_env(&crate::agent::Ctx::detect());
    let taken = wl_copy(text, env);
    let set = |var: &str| std::env::var_os(var).is_some_and(|v| !v.is_empty());
    if !taken || set("SSH_CONNECTION") {
        let mut out = std::io::stdout();
        let _ = out.write_all(osc52(text, set("TMUX")).as_bytes()).and_then(|_| out.flush());
    }
    taken
}

/// wl-copy goes on in the background once the desktop has the text; one that
/// does not get that far in two seconds never will.
fn wl_copy(text: &str, env: Vec<(String, String)>) -> bool {
    let spawned = Command::new("wl-copy").args(["--type", "text/plain"]).envs(env).stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::null()).spawn();
    let Ok(mut child) = spawned else { return false };
    let sent = child.stdin.take().is_some_and(|mut pipe| pipe.write_all(text.as_bytes()).is_ok());
    let start = Instant::now();
    while sent && start.elapsed() < Duration::from_secs(2) {
        match child.try_wait() {
            Ok(None) => std::thread::sleep(Duration::from_millis(10)),
            ended => return ended.ok().flatten().is_some_and(|s| s.success()),
        }
    }
    let _ = child.kill();
    let _ = child.wait();
    false
}

/// The escape code that sets a terminal's clipboard. tmux hands one on only
/// in a wrapper of its own (allow-passthrough).
fn osc52(text: &str, tmux: bool) -> String {
    let code = format!("\x1b]52;c;{}\x07", crate::actions::b64(text.as_bytes()));
    if tmux { format!("\x1bPtmux;{}\x1b\\", code.replace('\x1b', "\x1b\x1b")) } else { code }
}

pub fn which(name: &str) -> Option<String> {
    if name.contains('/') {
        return std::path::Path::new(name).exists().then(|| name.to_string());
    }
    let path = std::env::var("PATH").unwrap_or_default();
    for dir in path.split(':') {
        let p = std::path::Path::new(dir).join(name);
        if p.is_file() {
            return Some(p.to_string_lossy().into_owned());
        }
    }
    None
}

/// A field of a log record, whatever type its writer gave it, as text.
pub fn field(v: &serde_json::Value, key: &str) -> String {
    match v.get(key) {
        Some(serde_json::Value::String(s)) => s.clone(),
        Some(serde_json::Value::Null) | None => String::new(),
        Some(other) => other.to_string(),
    }
}

/// Is this a tailnet address (100.64.0.0/10, or Tailscale's IPv6 range)?
pub fn is_tailnet(ip: &str) -> bool {
    if let Some(rest) = ip.strip_prefix("100.") {
        if let Some(second) = rest.split('.').next().and_then(|s| s.parse::<u8>().ok()) {
            return (64..=127).contains(&second);
        }
    }
    ip.to_ascii_lowercase().starts_with("fd7a:115c:a1e0:")
}

/// Every address of this machine's network cards, as (card, address), from
/// getifaddrs: which card an address (a listening socket's, a connection's
/// own end) belongs to.
pub fn if_addrs() -> Vec<(String, String)> {
    let mut out = Vec::new();
    let mut head: *mut libc::ifaddrs = std::ptr::null_mut();
    if unsafe { libc::getifaddrs(&mut head) } != 0 {
        return out;
    }
    let mut cur = head;
    while !cur.is_null() {
        let ifa = unsafe { &*cur };
        cur = ifa.ifa_next;
        if ifa.ifa_addr.is_null() || ifa.ifa_name.is_null() {
            continue;
        }
        let name = unsafe { std::ffi::CStr::from_ptr(ifa.ifa_name) }.to_string_lossy().into_owned();
        let family = unsafe { (*ifa.ifa_addr).sa_family } as i32;
        let addr = match family {
            libc::AF_INET => {
                let sa = unsafe { &*(ifa.ifa_addr as *const libc::sockaddr_in) };
                std::net::Ipv4Addr::from(u32::from_be(sa.sin_addr.s_addr)).to_string()
            }
            libc::AF_INET6 => {
                let sa = unsafe { &*(ifa.ifa_addr as *const libc::sockaddr_in6) };
                std::net::Ipv6Addr::from(sa.sin6_addr.s6_addr).to_string()
            }
            _ => continue,
        };
        out.push((name, addr));
    }
    unsafe { libc::freeifaddrs(head) };
    out
}

pub fn is_loopback(ip: &str) -> bool {
    ip.starts_with("127.") || ip == "::1" || ip.starts_with("::ffff:127.")
}

pub fn is_private(ip: &str) -> bool {
    let ip = ip.trim_start_matches("::ffff:");
    if ip.starts_with("10.") || ip.starts_with("192.168.") || ip.starts_with("169.254.") {
        return true;
    }
    if let Some(rest) = ip.strip_prefix("172.") {
        if let Some(second) = rest.split('.').next().and_then(|s| s.parse::<u8>().ok()) {
            return (16..=31).contains(&second);
        }
    }
    let l = ip.to_ascii_lowercase();
    l.starts_with("fe80") || l.starts_with("fc") || (l.starts_with("fd") && !l.starts_with("fd7a:115c:a1e0:"))
}

/// What a port usually is, for a person who does not know port numbers.
pub fn port_name(port: u16) -> &'static str {
    match port {
        20 | 21 => "ftp",
        22 | 2422 => "ssh",
        25 | 465 | 587 => "mail",
        53 => "dns",
        80 | 8080 | 8000 | 3000 => "http",
        443 | 8443 => "https",
        110 | 995 => "pop3",
        143 | 993 => "imap",
        123 => "ntp",
        631 => "printing",
        1080 => "socks",
        1194 => "openvpn",
        1704 | 1705 | 1780 => "snapcast",
        3389 => "rdp",
        5037 | 5555 => "adb",
        5353 => "mdns",
        5432 => "postgres",
        3306 => "mysql",
        6379 => "redis",
        6600 => "mpd",
        8384 => "syncthing ui",
        21027 | 22000 | 22067 => "syncthing",
        41641 => "tailscale",
        51820 => "wireguard",
        1714..=1764 => "kdeconnect",
        8008..=8009 => "matrix",
        _ => "",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn numbers_read_like_the_cli() {
        assert_eq!(bytes(999), "999 B");
        assert_eq!(bytes(1_500), "1.50 KB");
        assert_eq!(bytes(16_300_000_000), "16.3 GB");
        assert_eq!(dur(45.0), "45s");
        assert_eq!(dur(250.0), "4m 10s");
        assert_eq!(dur(7500.0), "2h 5m");
    }

    #[test]
    fn text_is_cut_to_width() {
        assert_eq!(trunc("matrix-security-manager", 10), "matrix-se…");
        assert_eq!(trunc_left("/storage/emulated/0/Download", 12), "…/0/Download");
        assert_eq!(width(&pad("ab", 5)), 5);
        assert_eq!(tilde("/home/riley/Storage"), "~/Storage");
    }

    #[test]
    fn the_terminal_is_asked_to_copy_through_tmux_too() {
        assert_eq!(osc52("a log", false), "\x1b]52;c;YSBsb2c=\x07");
        assert_eq!(osc52("a log", true), "\x1bPtmux;\x1b\x1b]52;c;YSBsb2c=\x07\x1b\\");
    }

    #[test]
    fn addresses_are_told_apart() {
        assert!(is_tailnet("100.64.0.12"));
        assert!(!is_tailnet("100.200.1.1"));
        assert!(is_private("192.168.1.149"));
        assert!(is_private("172.17.0.1"));
        assert!(!is_private("140.82.114.25"));
        assert!(is_loopback("127.0.0.53"));
    }
}
