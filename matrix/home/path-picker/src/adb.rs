// adb — the adb server's own protocol (what `adb push`, `adb pull` and
// `adb shell` speak to it), so files go to and from a phone the fastest way
// it is connected, not through adbfs:
//   1. A path below an adbfs mount (a phone the picker opened, as a machine
//      or from alt+p) is a place on that phone: the mount's name says which
//      ("adb:<serial>", given when it is mounted), the rest of the path is
//      the path there.
//   2. Files go with the sync protocol, as adb push and pull send them:
//      64 KiB at a time, each file after the last on one connection. adbfs
//      runs several adb commands for every file and drops a failed one
//      without a word; this says what failed.
//   3. Folders are made, and things moved or removed on the phone, with its
//      own shell (mkdir, mv, cp, rm), through adb.
// The server is the one `adb` started (127.0.0.1:5037, or
// $ANDROID_ADB_SERVER_PORT); it is started when it is not running.

use std::collections::HashMap;
use std::io::{self, BufReader, BufWriter, Read, Write};
use std::net::TcpStream;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use crate::util::{have, sh_quote};

/// The most one DATA message holds.
pub const CHUNK: usize = 64 * 1024;

fn port() -> u16 {
    std::env::var("ANDROID_ADB_SERVER_PORT").ok().and_then(|p| p.parse().ok()).unwrap_or(5037)
}

fn dial() -> io::Result<TcpStream> {
    let addr = ("127.0.0.1", port());
    let s = match TcpStream::connect(addr) {
        Ok(s) => s,
        // Not running: started the way any adb command starts it.
        Err(e) if e.kind() == io::ErrorKind::ConnectionRefused && have("adb") => {
            let _ = Command::new("adb").arg("start-server").stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).status();
            TcpStream::connect(addr)?
        }
        Err(e) => return Err(e),
    };
    // A phone pulled out mid-copy must not hold the copy for ever.
    s.set_read_timeout(Some(Duration::from_secs(60)))?;
    s.set_write_timeout(Some(Duration::from_secs(60)))?;
    let _ = s.set_nodelay(true);
    Ok(s)
}

fn other(msg: impl Into<String>) -> io::Error {
    io::Error::other(msg.into())
}

/// "0012<text>": the server's length-prefixed strings.
fn read_hex_string(s: &mut impl Read) -> io::Result<String> {
    let mut len = [0u8; 4];
    s.read_exact(&mut len)?;
    let n = usize::from_str_radix(std::str::from_utf8(&len).map_err(|_| other("adb answered garbage"))?, 16)
        .map_err(|_| other("adb answered garbage"))?;
    let mut buf = vec![0u8; n];
    s.read_exact(&mut buf)?;
    Ok(String::from_utf8_lossy(&buf).into_owned())
}

/// One request to the server; what it says when it refuses.
fn ask(s: &mut TcpStream, req: &str) -> io::Result<()> {
    s.write_all(format!("{:04x}{req}", req.len()).as_bytes())?;
    let mut st = [0u8; 4];
    s.read_exact(&mut st)?;
    match &st {
        b"OKAY" => Ok(()),
        b"FAIL" => Err(other(read_hex_string(s)?)),
        _ => Err(other("adb answered something unexpected")),
    }
}

/// A question for the server itself ("host:devices"), and its answer.
pub fn host(req: &str) -> io::Result<String> {
    let mut s = dial()?;
    ask(&mut s, req)?;
    read_hex_string(&mut s)
}

/// A connection to one of the phone's services ("sync:", "shell,v2,raw:…").
fn service(serial: &str, what: &str) -> io::Result<TcpStream> {
    let mut s = dial()?;
    ask(&mut s, &format!("host:transport:{serial}"))?;
    ask(&mut s, what)?;
    Ok(s)
}

/// What the phone's adbd can do (stat_v2, ls_v2, shell_v2, …), asked once.
pub fn features(serial: &str) -> Vec<String> {
    static CACHE: OnceLock<Mutex<HashMap<String, Vec<String>>>> = OnceLock::new();
    let cache = CACHE.get_or_init(Default::default);
    if let Some(f) = cache.lock().unwrap().get(serial) {
        return f.clone();
    }
    let Ok(text) = host(&format!("host-serial:{serial}:features")) else { return Vec::new() };
    let f: Vec<String> = text.split(',').map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect();
    cache.lock().unwrap().insert(serial.to_string(), f.clone());
    f
}

/// "device" when the phone is there and lets this machine in.
pub fn state(serial: &str) -> Option<String> {
    host(&format!("host-serial:{serial}:get-state")).ok().map(|s| s.trim().to_string())
}

/// Every phone the server knows: (serial, state).
pub fn devices() -> Vec<(String, String)> {
    host("host:devices")
        .unwrap_or_default()
        .lines()
        .filter_map(|l| l.split_once('\t'))
        .map(|(s, st)| (s.trim().to_string(), st.trim().to_string()))
        .collect()
}

// ------------------------------------------------------------- sync

/// What lstat says on the phone.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Stat {
    pub mode: u32,
    pub size: u64,
    pub mtime: i64,
}

const S_IFMT: u32 = 0o170000;

impl Stat {
    pub fn is_dir(&self) -> bool {
        self.mode & S_IFMT == 0o040000
    }
    pub fn is_file(&self) -> bool {
        self.mode & S_IFMT == 0o100000
    }
}

/// A sync connection: lstat, list, receive and send files. Buffered both
/// ways: many small messages go out in one write, the way adb push sends
/// them.
pub struct Sync {
    r: BufReader<TcpStream>,
    w: BufWriter<TcpStream>,
    stat_v2: bool,
    ls_v2: bool,
    /// Files sent whose OKAY is still to be read (send_done_later).
    pending: usize,
}

fn u32_at(b: &[u8], at: usize) -> u32 {
    u32::from_le_bytes(b[at..at + 4].try_into().unwrap())
}

fn u64_at(b: &[u8], at: usize) -> u64 {
    u64::from_le_bytes(b[at..at + 8].try_into().unwrap())
}

/// The sync protocol has room for this much path.
const PATH_MAX: usize = 1024;

impl Sync {
    pub fn open(serial: &str) -> io::Result<Sync> {
        let f = features(serial);
        Sync::over(service(serial, "sync:")?, f.iter().any(|x| x == "stat_v2"), f.iter().any(|x| x == "ls_v2"))
    }

    fn over(s: TcpStream, stat_v2: bool, ls_v2: bool) -> io::Result<Sync> {
        Ok(Sync {
            r: BufReader::with_capacity(256 * 1024, s.try_clone()?),
            w: BufWriter::with_capacity(1024 * 1024, s),
            stat_v2,
            ls_v2,
            pending: 0,
        })
    }

    fn request(&mut self, id: &[u8; 4], arg: &[u8]) -> io::Result<()> {
        if arg.len() > PATH_MAX {
            return Err(other("the path is too long for adb (1024 bytes at most)"));
        }
        self.w.write_all(id)?;
        self.w.write_all(&(arg.len() as u32).to_le_bytes())?;
        self.w.write_all(arg)
    }

    /// Reads an answer, sending what waits to be sent first.
    fn read(&mut self, n: usize) -> io::Result<Vec<u8>> {
        self.w.flush()?;
        let mut b = vec![0u8; n];
        self.r.read_exact(&mut b)?;
        Ok(b)
    }

    /// A FAIL's message (its length was read with its id).
    fn fail(&mut self, len: u32) -> io::Error {
        match self.read(len as usize) {
            Ok(m) => other(String::from_utf8_lossy(&m).into_owned()),
            Err(e) => e,
        }
    }

    /// What is at `path` on the phone, not following a link; None when
    /// nothing is.
    pub fn lstat(&mut self, path: &Path) -> io::Result<Option<Stat>> {
        if self.stat_v2 {
            self.request(b"LST2", path.as_os_str().as_bytes())?;
            let b = self.read(72)?;
            if &b[0..4] != b"LST2" {
                return Err(other("adb answered something unexpected"));
            }
            let error = u32_at(&b, 4);
            if error == libc::ENOENT as u32 || error == libc::ENOTDIR as u32 {
                return Ok(None);
            }
            if error != 0 {
                return Err(io::Error::from_raw_os_error(error as i32));
            }
            let st = Stat { mode: u32_at(&b, 24), size: u64_at(&b, 40), mtime: u64_at(&b, 56) as i64 };
            return Ok((st.mode != 0).then_some(st));
        }
        self.request(b"STAT", path.as_os_str().as_bytes())?;
        let b = self.read(16)?;
        let st = Stat { mode: u32_at(&b, 4), size: u32_at(&b, 8) as u64, mtime: u32_at(&b, 12) as i64 };
        Ok((st.mode != 0).then_some(st))
    }

    /// The entries of a folder on the phone (not "." and "..").
    pub fn list(&mut self, path: &Path) -> io::Result<Vec<(Vec<u8>, Stat)>> {
        let mut out = Vec::new();
        if self.ls_v2 {
            self.request(b"LIS2", path.as_os_str().as_bytes())?;
            loop {
                let b = self.read(76)?;
                match &b[0..4] {
                    b"DONE" => break,
                    b"DNT2" => {}
                    _ => return Err(other("adb answered something unexpected")),
                }
                let name = self.read(u32_at(&b, 72) as usize)?;
                // An entry it could not stat: left out, as `ls` leaves it.
                if u32_at(&b, 4) != 0 {
                    continue;
                }
                out.push((name, Stat { mode: u32_at(&b, 24), size: u64_at(&b, 40), mtime: u64_at(&b, 56) as i64 }));
            }
        } else {
            self.request(b"LIST", path.as_os_str().as_bytes())?;
            loop {
                let b = self.read(20)?;
                match &b[0..4] {
                    b"DONE" => break,
                    b"DENT" => {}
                    _ => return Err(other("adb answered something unexpected")),
                }
                let name = self.read(u32_at(&b, 16) as usize)?;
                out.push((name, Stat { mode: u32_at(&b, 4), size: u32_at(&b, 8) as u64, mtime: u32_at(&b, 12) as i64 }));
            }
        }
        out.retain(|(n, _)| n != b"." && n != b"..");
        Ok(out)
    }

    /// Receives a file from the phone, handing each piece to `sink`.
    pub fn recv(&mut self, path: &Path, mut sink: impl FnMut(Vec<u8>) -> io::Result<()>) -> io::Result<()> {
        self.request(b"RECV", path.as_os_str().as_bytes())?;
        loop {
            let b = self.read(8)?;
            let len = u32_at(&b, 4);
            match &b[0..4] {
                b"DATA" => {
                    if len as usize > CHUNK * 4 {
                        return Err(other("adb sent too big a piece"));
                    }
                    let data = self.read(len as usize)?;
                    sink(data)?;
                }
                b"DONE" => return Ok(()),
                b"FAIL" => return Err(self.fail(len)),
                _ => return Err(other("adb answered something unexpected")),
            }
        }
    }

    /// Starts sending a file to the phone (its parent folders are made);
    /// then `send_data`, then `send_done`.
    pub fn send_start(&mut self, path: &Path, mode: u32) -> io::Result<()> {
        let mut spec = path.as_os_str().as_bytes().to_vec();
        spec.extend_from_slice(format!(",{mode}").as_bytes());
        self.request(b"SEND", &spec)
    }

    pub fn send_data(&mut self, data: &[u8]) -> io::Result<()> {
        for piece in data.chunks(CHUNK) {
            let r = self.w.write_all(b"DATA").and_then(|_| self.w.write_all(&(piece.len() as u32).to_le_bytes())).and_then(|_| self.w.write_all(piece));
            if let Err(e) = r {
                // The phone gave up first (no room, no right to write
                // there): it said why before it closed.
                return Err(self.why_failed().unwrap_or(e));
            }
        }
        Ok(())
    }

    /// Ends the file (with its modification time), and goes on without
    /// waiting for the phone's answer, as adb push does: `settle` reads
    /// the answers.
    pub fn send_done_later(&mut self, mtime: i64) -> io::Result<()> {
        let r = self.w.write_all(b"DONE").and_then(|_| self.w.write_all(&(mtime.clamp(0, u32::MAX as i64) as u32).to_le_bytes()));
        if let Err(e) = r {
            return Err(self.why_failed().unwrap_or(e));
        }
        self.pending += 1;
        // A few in flight are enough to keep the cable busy.
        if self.pending >= 64 { self.settle() } else { Ok(()) }
    }

    /// Reads the answers to the files sent: Err at the first that failed.
    pub fn settle(&mut self) -> io::Result<()> {
        while self.pending > 0 {
            self.pending -= 1;
            self.status()?;
        }
        Ok(())
    }

    /// After a write failed: the FAIL the phone sent before it closed.
    fn why_failed(&mut self) -> Option<io::Error> {
        let _ = self.r.get_ref().set_read_timeout(Some(Duration::from_secs(2)));
        loop {
            let mut b = [0u8; 8];
            self.r.read_exact(&mut b).ok()?;
            match &b[0..4] {
                b"OKAY" => continue,
                b"FAIL" => return Some(self.fail(u32_at(&b, 4))),
                _ => return None,
            }
        }
    }

    fn status(&mut self) -> io::Result<()> {
        let b = self.read(8)?;
        match &b[0..4] {
            b"OKAY" => Ok(()),
            b"FAIL" => Err(self.fail(u32_at(&b, 4))),
            _ => Err(other("adb answered something unexpected")),
        }
    }

    pub fn quit(mut self) {
        let _ = self.w.write_all(b"QUIT\0\0\0\0");
        let _ = self.w.flush();
    }
}

// ------------------------------------------------------------- shell

/// Runs `command` in the phone's shell, as adb's own user. Its output, or
/// what went wrong. `cancel` stops it (and what it started) on the phone.
pub fn shell(serial: &str, command: &str, cancel: Option<&AtomicBool>) -> Result<String, String> {
    let v2 = features(serial).iter().any(|f| f == "shell_v2");
    // Started in the background and waited for, so that a cancel can stop
    // it: closing the connection would leave it running there.
    let wrapped = format!("{command} & p=$!; echo \"@pid:$p\" >&2; wait $p");
    let what = if v2 { format!("shell,v2,raw:{wrapped}") } else { format!("shell:{wrapped}; echo \"@exit:$?\"") };
    let mut s = service(serial, &what).map_err(|e| e.to_string())?;
    let _ = s.set_read_timeout(Some(Duration::from_millis(300)));
    let (mut out, mut err) = (Vec::new(), Vec::new());
    let mut pid: Option<String> = None;
    let mut buf: Vec<u8> = Vec::new();
    let mut code: Option<u8> = None;
    let mut stopped = false;
    let started = Instant::now();
    let mut chunk = [0u8; 16 * 1024];
    loop {
        if let Some(c) = cancel
            && c.load(Ordering::Relaxed)
            && !stopped
        {
            stopped = true;
            if let Some(p) = &pid {
                let _ = shell_plain(serial, &format!("kill {p} 2>/dev/null"));
            }
        }
        match s.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => buf.extend_from_slice(&chunk[..n]),
            Err(e) if matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) => {
                // A shell that says nothing for this long is not coming back.
                if started.elapsed() > Duration::from_secs(24 * 3600) {
                    return Err("the phone stopped answering".into());
                }
                continue;
            }
            Err(e) => return Err(e.to_string()),
        }
        if v2 {
            // Packets: kind (1 stdout, 2 stderr, 3 exit), length, data.
            while buf.len() >= 5 {
                let len = u32::from_le_bytes(buf[1..5].try_into().unwrap()) as usize;
                if buf.len() < 5 + len {
                    break;
                }
                let kind = buf[0];
                let data: Vec<u8> = buf[5..5 + len].to_vec();
                buf.drain(..5 + len);
                match kind {
                    1 => out.extend_from_slice(&data),
                    2 => err.extend_from_slice(&data),
                    3 => code = data.first().copied(),
                    _ => {}
                }
            }
            if pid.is_none() {
                pid = pid_in(&err);
            }
            if code.is_some() {
                break;
            }
        } else {
            out = std::mem::take(&mut buf);
            if pid.is_none() {
                pid = pid_in(&out);
            }
        }
    }
    if !v2 {
        let text = String::from_utf8_lossy(&out).into_owned();
        code = text.lines().rev().find_map(|l| l.trim().strip_prefix("@exit:")).and_then(|c| c.parse().ok());
        out = text.lines().filter(|l| !l.starts_with("@exit:") && !l.starts_with("@pid:")).collect::<Vec<_>>().join("\n").into_bytes();
    }
    if stopped {
        return Err("cancelled".into());
    }
    let errs: String = String::from_utf8_lossy(&err).lines().filter(|l| !l.starts_with("@pid:")).collect::<Vec<_>>().join("\n");
    match code {
        Some(0) => Ok(String::from_utf8_lossy(&out).into_owned()),
        Some(c) => Err(errs.lines().map(str::trim).rfind(|l| !l.is_empty()).map(String::from).unwrap_or_else(|| format!("it exited {c} on the phone"))),
        None => Err("the phone closed the connection".into()),
    }
}

fn pid_in(b: &[u8]) -> Option<String> {
    String::from_utf8_lossy(b).lines().find_map(|l| l.trim().strip_prefix("@pid:").map(|p| p.trim().to_string())).filter(|p| p.chars().all(|c| c.is_ascii_digit()) && !p.is_empty())
}

/// A short command, not cancelled: its output.
fn shell_plain(serial: &str, command: &str) -> Result<String, String> {
    let mut s = service(serial, &format!("shell:{command}")).map_err(|e| e.to_string())?;
    let mut out = Vec::new();
    s.read_to_end(&mut out).map_err(|e| e.to_string())?;
    Ok(String::from_utf8_lossy(&out).into_owned())
}

/// A path on the phone, quoted for its shell. Never "/" or one folder
/// below it: nothing the picker does there is that wide.
pub fn quoted(path: &Path) -> Result<String, String> {
    if path.components().count() < 3 {
        return Err(format!("{} is too near the phone's / to touch", path.display()));
    }
    Ok(sh_quote(&path.display().to_string()))
}

/// rm -rf on the phone.
pub fn remove(serial: &str, path: &Path) -> Result<(), String> {
    shell(serial, &format!("rm -rf {}", quoted(path)?), None).map(|_| ())
}

/// mkdir -p on the phone, a few hundred at a time.
pub fn make_dirs(serial: &str, dirs: &[PathBuf]) -> Result<(), String> {
    let mut cmd = String::new();
    for (i, d) in dirs.iter().enumerate() {
        cmd.push(' ');
        cmd.push_str(&quoted(d)?);
        if cmd.len() > 64 * 1024 || i + 1 == dirs.len() {
            shell(serial, &format!("mkdir -p{cmd}"), None)?;
            cmd.clear();
        }
    }
    Ok(())
}

// ------------------------------------------------------------- where

/// A place on a phone: which one, and the path there.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Place {
    pub serial: String,
    pub path: PathBuf,
    /// Where the phone's "/" is mounted here.
    pub mount: PathBuf,
}

impl Place {
    /// Another path here, below the same mount, as a path on the phone.
    pub fn of(&self, here: &Path) -> PathBuf {
        match here.strip_prefix(&self.mount) {
            Ok(rel) => Path::new("/").join(rel),
            Err(_) => here.to_path_buf(),
        }
    }
}

/// The mounts here: (mount point, filesystem type, source), from
/// /proc/self/mountinfo.
fn mounts() -> Vec<(PathBuf, String, String)> {
    parse_mountinfo(&std::fs::read_to_string("/proc/self/mountinfo").unwrap_or_default())
}

fn parse_mountinfo(text: &str) -> Vec<(PathBuf, String, String)> {
    text.lines()
        .filter_map(|l| {
            let (left, right) = l.split_once(" - ")?;
            let point = left.split(' ').nth(4)?;
            let mut r = right.split(' ');
            let fstype = r.next()?.to_string();
            let source = crate::mounts::unescape(r.next().unwrap_or(""));
            Some((PathBuf::from(crate::mounts::unescape(point)), fstype, source))
        })
        .collect()
}

/// An adbfs mount: "fuse.adbfs", or plain "fuse" named "adb:<serial>" (a
/// name given without a subtype drops the default one).
fn is_adbfs(fstype: &str, source: &str) -> bool {
    fstype == "fuse.adbfs" || (fstype == "fuse" && source.starts_with("adb:"))
}

/// Where `p` is on a phone, when it is below an adbfs mount.
pub fn locate(p: &Path) -> Option<Place> {
    locate_in(&mounts(), p, devices)
}

fn locate_in(list: &[(PathBuf, String, String)], p: &Path, known: impl FnOnce() -> Vec<(String, String)>) -> Option<Place> {
    let (point, fstype, source) = list.iter().filter(|(m, _, _)| p.starts_with(m)).max_by_key(|(m, _, _)| m.components().count())?;
    if !is_adbfs(fstype, source) {
        return None;
    }
    let serial = match source.strip_prefix("adb:") {
        Some(s) if !s.is_empty() => s.to_string(),
        // Mounted before mounts were named: "adb-<serial>" in devices/.
        _ => {
            let name = point.file_name()?.to_string_lossy().into_owned();
            known().into_iter().map(|(s, _)| s).find(|s| crate::devices::adb_mount_name(s) == name)?
        }
    };
    let rel = p.strip_prefix(point).ok()?;
    Some(Place { serial, path: Path::new("/").join(rel), mount: point.clone() })
}

/// Is `p` on a phone through adbfs, which copies a file whole to open it?
/// Asked for every tile drawn, so the mounts are looked at every 2 s only.
pub fn on_phone(p: &Path) -> bool {
    static CACHE: OnceLock<Mutex<(Option<Instant>, Vec<PathBuf>)>> = OnceLock::new();
    let cache = CACHE.get_or_init(Default::default);
    let mut c = cache.lock().unwrap();
    if c.0.is_none_or(|t| t.elapsed() > Duration::from_secs(2)) {
        c.1 = mounts().into_iter().filter(|(_, t, src)| is_adbfs(t, src)).map(|(m, _, _)| m).collect();
        c.0 = Some(Instant::now());
    }
    c.1.iter().any(|m| p.starts_with(m))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    #[test]
    fn places_from_mounts() {
        let info = "\
36 1 0:30 / / rw - btrfs /dev/mapper/root rw
80 36 0:60 / /run/user/1000/matrix-path-picker/machines/logos rw - fuse.adbfs adb:56853bd8 rw
81 36 0:61 / /run/user/1000/matrix-path-picker/devices/adb-RZ8N93CZ8NP rw - fuse.adbfs adbfs rw
82 36 0:62 / /run/user/1000/matrix-path-picker/machines/mjolnir rw - fuse.sshfs riley@1.2.3.4:/ rw
83 36 0:63 / /mnt/with\\040space rw - fuse.adbfs adb:logos:5555 rw
84 36 0:64 / /mnt/plain rw - fuse adb:RZ8N93CZ8NP rw
85 36 0:65 / /mnt/other rw - fuse something rw
";
        let list = parse_mountinfo(info);
        let none = Vec::new;
        let p = locate_in(&list, Path::new("/run/user/1000/matrix-path-picker/machines/logos/storage/emulated/0/DCIM"), none).unwrap();
        assert_eq!(p.serial, "56853bd8");
        assert_eq!(p.path, PathBuf::from("/storage/emulated/0/DCIM"));
        assert_eq!(p.of(&p.mount.join("sdcard/x")), PathBuf::from("/sdcard/x"));
        // An older mount, by its folder's name.
        let known = || vec![("RZ8N93CZ8NP".to_string(), "device".to_string())];
        let p = locate_in(&list, Path::new("/run/user/1000/matrix-path-picker/devices/adb-RZ8N93CZ8NP/storage"), known).unwrap();
        assert_eq!(p.serial, "RZ8N93CZ8NP");
        // A network serial, and an escaped mount point.
        let p = locate_in(&list, Path::new("/mnt/with space/sdcard"), none).unwrap();
        assert_eq!((p.serial.as_str(), p.path.as_path()), ("logos:5555", Path::new("/sdcard")));
        // Named without a subtype: still a phone; another FUSE mount is not.
        assert_eq!(locate_in(&list, Path::new("/mnt/plain/sdcard/x"), none).unwrap().serial, "RZ8N93CZ8NP");
        assert!(locate_in(&list, Path::new("/mnt/other/x"), none).is_none());
        // SSH and the disk here are not phones.
        assert!(locate_in(&list, Path::new("/run/user/1000/matrix-path-picker/machines/mjolnir/home"), none).is_none());
        assert!(locate_in(&list, Path::new("/home/sam"), none).is_none());
    }

    #[test]
    fn quoting_refuses_wide_paths() {
        assert!(quoted(Path::new("/")).is_err());
        assert!(quoted(Path::new("/sdcard")).is_err());
        assert_eq!(quoted(Path::new("/sdcard/it's")).unwrap(), "'/sdcard/it'\\''s'");
    }

    /// A pretend adbd on the other end of a socket: answers one STAT, one
    /// LIST, one RECV and one SEND the way the real one does.
    #[test]
    fn sync_messages() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let phone = std::thread::spawn(move || {
            let (mut s, _) = listener.accept().unwrap();
            let req = |s: &mut TcpStream| {
                let mut h = [0u8; 8];
                s.read_exact(&mut h).unwrap();
                let mut arg = vec![0u8; u32_at(&h, 4) as usize];
                s.read_exact(&mut arg).unwrap();
                (h[0..4].to_vec(), arg)
            };
            // STAT /sdcard/a: a file of 5 bytes.
            assert_eq!(req(&mut s), (b"STAT".to_vec(), b"/sdcard/a".to_vec()));
            let mut b = b"STAT".to_vec();
            for v in [0o100644u32, 5, 1000] {
                b.extend_from_slice(&v.to_le_bytes());
            }
            s.write_all(&b).unwrap();
            // LIST /sdcard: ".", "..", "a".
            assert_eq!(req(&mut s).0, b"LIST".to_vec());
            for (name, mode) in [(&b"."[..], 0o40755u32), (b"..", 0o40755), (b"a", 0o100644)] {
                let mut b = b"DENT".to_vec();
                for v in [mode, 5, 1000, name.len() as u32] {
                    b.extend_from_slice(&v.to_le_bytes());
                }
                b.extend_from_slice(name);
                s.write_all(&b).unwrap();
            }
            s.write_all(&[&b"DONE"[..], &[0u8; 16]].concat()).unwrap();
            // RECV: "hello" in two pieces.
            assert_eq!(req(&mut s).0, b"RECV".to_vec());
            for piece in [&b"hel"[..], b"lo"] {
                s.write_all(&[&b"DATA"[..], &(piece.len() as u32).to_le_bytes(), piece].concat()).unwrap();
            }
            s.write_all(b"DONE\0\0\0\0").unwrap();
            // SEND /sdcard/b,33188: DATA, DONE with the time; then OKAY.
            assert_eq!(req(&mut s), (b"SEND".to_vec(), b"/sdcard/b,33188".to_vec()));
            let (id, data) = req(&mut s);
            assert_eq!((id.as_slice(), data.as_slice()), (&b"DATA"[..], &b"hi"[..]));
            let mut h = [0u8; 8];
            s.read_exact(&mut h).unwrap();
            assert_eq!((&h[0..4], u32_at(&h, 4)), (&b"DONE"[..], 1234));
            s.write_all(b"OKAY\0\0\0\0").unwrap();
            // A second SEND that the phone refuses (and its DONE, read so
            // the socket closes cleanly).
            req(&mut s);
            s.write_all(&[&b"FAIL"[..], &9u32.to_le_bytes(), b"no space."].concat()).unwrap();
            let mut done = [0u8; 8];
            s.read_exact(&mut done).unwrap();
        });
        let mut sync = Sync::over(TcpStream::connect(addr).unwrap(), false, false).unwrap();
        let st = sync.lstat(Path::new("/sdcard/a")).unwrap().unwrap();
        assert!(st.is_file());
        assert_eq!(st.size, 5);
        let list = sync.list(Path::new("/sdcard")).unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].0, b"a".to_vec());
        let mut got = Vec::new();
        sync.recv(Path::new("/sdcard/a"), |d| {
            got.extend(d);
            Ok(())
        })
        .unwrap();
        assert_eq!(got, b"hello");
        sync.send_start(Path::new("/sdcard/b"), 0o100644).unwrap();
        sync.send_data(b"hi").unwrap();
        sync.send_done_later(1234).unwrap();
        sync.settle().unwrap();
        sync.send_start(Path::new("/sdcard/c"), 0o100644).unwrap();
        sync.send_done_later(0).unwrap();
        let e = sync.settle().unwrap_err();
        assert_eq!(e.to_string(), "no space.");
        phone.join().unwrap();
    }
}
