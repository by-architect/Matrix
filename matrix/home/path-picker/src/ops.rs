// ops — what the picker does to files. Copy and move report their progress
// as they go (a move within one drive is a rename; across drives it is a
// copy, then the original goes); jobs.rs runs them, and deletes, in a
// process of their own. To or from a phone on adb they go with adb's own
// transfer (adb.rs), the fastest way there; on one phone, the phone copies
// or moves by itself. Nothing is ever overwritten: a name that is taken
// gets " (2)", " (3)", …; a rename to a taken name is refused. What a
// target cannot keep (permissions, links on a phone or a FAT stick) is
// left out, not the copy. Delete moves to the trash (fct-rm when fct is
// on, so `fct trash restore` brings it back; else `gio trash`); deleting
// for good is only offered when the trash cannot take something.

use std::ffi::CString;
use std::fs;
use std::io::{self, Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use crate::adb;
use crate::util::{file_name, have};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OpKind {
    Copy,
    Move,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Outcome {
    /// (from, to) for every top-level item done (a delete: to is empty).
    pub done: Vec<(PathBuf, PathBuf)>,
    pub errors: Vec<String>,
    /// How many got a new name because theirs was taken.
    pub renamed: usize,
    pub cancelled: bool,
    /// Files copied, and their bytes (a rename copies none).
    pub files: u64,
    pub bytes: u64,
    /// Links (and sockets, fifos) the target cannot hold, left out.
    pub skipped: Vec<String>,
}

/// Told how far a copy is: bytes done, bytes in all, the file under way.
pub type Report<'a> = &'a mut dyn FnMut(u64, u64, &Path);

// ------------------------------------------------------------- names

/// `dir/name`, or `dir/name (2).ext`, `(3)`, … when that is taken.
pub fn free_name(dir: &Path, name: &str) -> PathBuf {
    free_name_with(dir, name, |p| Ok(fs::symlink_metadata(p).is_ok())).unwrap_or_else(|_: io::Error| dir.join(name))
}

/// The same, asking `taken` (on a phone: adb) whether a name is taken.
pub fn free_name_with(dir: &Path, name: &str, mut taken: impl FnMut(&Path) -> io::Result<bool>) -> io::Result<PathBuf> {
    let first = dir.join(name);
    if !taken(&first)? {
        return Ok(first);
    }
    let (stem, ext) = match name.rfind('.') {
        Some(i) if i > 0 => (&name[..i], &name[i..]),
        _ => (name, ""),
    };
    for n in 2..100_000 {
        let p = dir.join(format!("{stem} ({n}){ext}"));
        if !taken(&p)? {
            return Ok(p);
        }
    }
    Err(io::Error::other("every name like it is taken"))
}

/// rename(2) that fails instead of replacing what is at `to`.
pub fn rename_noreplace(from: &Path, to: &Path) -> std::io::Result<()> {
    let a = CString::new(from.as_os_str().as_bytes())?;
    let b = CString::new(to.as_os_str().as_bytes())?;
    let rc = unsafe {
        libc::renameat2(libc::AT_FDCWD, a.as_ptr(), libc::AT_FDCWD, b.as_ptr(), libc::RENAME_NOREPLACE)
    };
    if rc == 0 {
        return Ok(());
    }
    let err = std::io::Error::last_os_error();
    match err.raw_os_error() {
        // The filesystem cannot promise no-replace (some FUSE mounts):
        // check, then rename.
        Some(libc::EINVAL) | Some(libc::ENOSYS) | Some(libc::ENOTSUP) => {
            if fs::symlink_metadata(to).is_ok() {
                return Err(std::io::Error::from(std::io::ErrorKind::AlreadyExists));
            }
            fs::rename(from, to)
        }
        _ => Err(err),
    }
}

/// Is `name` usable as one file name?
pub fn check_name(name: &str) -> Result<(), String> {
    if name.is_empty() {
        return Err("type a name".into());
    }
    if name.contains('/') {
        return Err("a name cannot hold /".into());
    }
    if name == "." || name == ".." {
        return Err("that name is taken by the system".into());
    }
    if name.contains('\0') || name.contains('\n') {
        return Err("a name cannot hold a line break".into());
    }
    Ok(())
}

// ------------------------------------------------------------- batch rename

/// The new names for `files` from a pattern: {name} the old name without
/// its extension, {ext} the extension with its dot, {n} a counter ({nn},
/// {nnn}: padded with zeros). Folders are left as they are.
pub fn batch_names(files: &[PathBuf], pattern: &str) -> Vec<String> {
    files
        .iter()
        .enumerate()
        .map(|(i, f)| {
            let name = file_name(f);
            let (stem, ext) = match name.rfind('.') {
                Some(d) if d > 0 => (name[..d].to_string(), name[d..].to_string()),
                _ => (name.clone(), String::new()),
            };
            let mut out = String::new();
            let mut rest = pattern;
            while let Some(open) = rest.find('{') {
                out.push_str(&rest[..open]);
                let after = &rest[open + 1..];
                match after.find('}') {
                    Some(close) => {
                        let key = &after[..close];
                        match key {
                            "name" => out.push_str(&stem),
                            "ext" => out.push_str(&ext),
                            k if !k.is_empty() && k.chars().all(|c| c == 'n') => {
                                out.push_str(&format!("{:0width$}", i + 1, width = k.len()));
                            }
                            other => {
                                out.push('{');
                                out.push_str(other);
                                out.push('}');
                            }
                        }
                        rest = &after[close + 1..];
                    }
                    None => {
                        out.push_str(&rest[open..]);
                        rest = "";
                    }
                }
            }
            out.push_str(rest);
            out
        })
        .collect()
}

/// What is wrong with renaming `files` to `names`, if anything.
pub fn batch_problem(files: &[PathBuf], names: &[String]) -> Option<String> {
    let mut seen = std::collections::HashSet::new();
    for (f, n) in files.iter().zip(names) {
        if let Err(e) = check_name(n) {
            return Some(format!("{}: {e}", file_name(f)));
        }
        let dir = f.parent().unwrap_or(Path::new("/"));
        let target = dir.join(n);
        if !seen.insert(target.clone()) {
            return Some(format!("two files would be named {n}: add {{n}}"));
        }
        if target != *f && fs::symlink_metadata(&target).is_ok() && !files.contains(&target) {
            return Some(format!("{n} already exists"));
        }
    }
    None
}

/// Renames in two steps (each to a temporary name, then to its new one), so
/// swapping two names works.
pub fn batch_rename(files: &[PathBuf], names: &[String]) -> Result<Vec<(PathBuf, PathBuf)>, String> {
    if let Some(p) = batch_problem(files, names) {
        return Err(p);
    }
    let pid = std::process::id();
    let mut moved: Vec<(PathBuf, PathBuf, PathBuf)> = Vec::new();
    for (i, (f, n)) in files.iter().zip(names).enumerate() {
        let dir = f.parent().unwrap_or(Path::new("/"));
        let target = dir.join(n);
        if &target == f {
            continue;
        }
        let tmp = dir.join(format!(".matrix-picker-rename-{pid}-{i}"));
        if let Err(e) = rename_noreplace(f, &tmp) {
            for (orig, tmp, _) in moved.iter().rev() {
                let _ = fs::rename(tmp, orig);
            }
            return Err(format!("{}: {e}", file_name(f)));
        }
        moved.push((f.clone(), tmp, target));
    }
    let mut done = Vec::new();
    let mut errors = Vec::new();
    for (orig, tmp, target) in moved {
        match rename_noreplace(&tmp, &target) {
            Ok(()) => done.push((orig, target)),
            Err(e) => {
                let _ = fs::rename(&tmp, &orig);
                errors.push(format!("{}: {e}", file_name(&orig)));
            }
        }
    }
    if errors.is_empty() { Ok(done) } else { Err(errors.join("; ")) }
}

// ------------------------------------------------------------- copy, move

/// Where a path is: here (this machine's disk, or anything mounted on it),
/// or on a phone through adb, whose own transfer is the fastest way there.
#[derive(Clone, Debug)]
enum Side {
    Here,
    Phone(adb::Place),
}

impl Side {
    fn of(p: &Path) -> Side {
        adb::locate(p).map(Side::Phone).unwrap_or(Side::Here)
    }
}

fn tree_size(p: &Path) -> u64 {
    let Ok(m) = fs::symlink_metadata(p) else { return 0 };
    if m.is_dir() {
        fs::read_dir(p)
            .map(|rd| rd.flatten().map(|e| tree_size(&e.path())).sum())
            .unwrap_or(0)
    } else if m.is_file() {
        m.len()
    } else {
        0
    }
}

struct Progress<'a> {
    done: u64,
    total: u64,
    files: u64,
    /// The file being copied.
    file: PathBuf,
    last: Instant,
    report: Report<'a>,
    cancel: &'a AtomicBool,
    /// Links (and sockets, fifos) the target cannot hold, left out.
    skipped: Vec<PathBuf>,
}

impl Progress<'_> {
    fn add(&mut self, n: u64) {
        self.done += n;
        if self.last.elapsed() > Duration::from_millis(250) {
            self.last = Instant::now();
            (self.report)(self.done, self.total, &self.file);
        }
    }

    fn cancelled(&self) -> bool {
        self.cancel.load(Ordering::Relaxed)
    }
}

fn cancelled() -> io::Error {
    io::Error::new(io::ErrorKind::Interrupted, "cancelled")
}

/// Closes a file and says how that went: a network or phone mount sends
/// what was written only now, and an error then is the copy's error.
fn close_checked(f: fs::File) -> io::Result<()> {
    use std::os::fd::IntoRawFd;
    let fd = f.into_raw_fd();
    if unsafe { libc::close(fd) } == 0 {
        return Ok(());
    }
    let e = io::Error::last_os_error();
    // Interrupted: closed all the same.
    if e.kind() == io::ErrorKind::Interrupted { Ok(()) } else { Err(e) }
}

/// The target cannot hold this (a link on a phone, a USB stick, MTP).
fn unsupported(e: &io::Error) -> bool {
    matches!(e.raw_os_error(), Some(libc::EPERM) | Some(libc::ENOSYS) | Some(libc::EOPNOTSUPP) | Some(libc::EINVAL))
}

fn copy_file(src: &Path, dst: &Path, meta: &fs::Metadata, pr: &mut Progress) -> io::Result<()> {
    pr.file = src.to_path_buf();
    let mut input = fs::File::open(src)?;
    let mut output = fs::OpenOptions::new().write(true).create_new(true).open(dst)?;
    // copy_file_range first: the kernel copies (and btrfs/xfs share the
    // blocks); plain reads and writes where it cannot.
    use std::os::fd::AsRawFd;
    let mut kernel = true;
    loop {
        if pr.cancelled() {
            return Err(cancelled());
        }
        if kernel {
            let n = unsafe {
                libc::copy_file_range(input.as_raw_fd(), std::ptr::null_mut(), output.as_raw_fd(), std::ptr::null_mut(), 16 << 20, 0)
            };
            if n > 0 {
                pr.add(n as u64);
                continue;
            }
            if n == 0 {
                break;
            }
            let e = io::Error::last_os_error();
            match e.raw_os_error() {
                Some(libc::EXDEV) | Some(libc::EINVAL) | Some(libc::ENOSYS) | Some(libc::EOPNOTSUPP) | Some(libc::EPERM) => {
                    kernel = false;
                    continue;
                }
                _ => return Err(e),
            }
        }
        let mut buf = vec![0u8; 4 << 20];
        let n = input.read(&mut buf)?;
        if n == 0 {
            break;
        }
        output.write_all(&buf[..n])?;
        pr.add(n as u64);
    }
    // Kept where the target can keep them: a phone, MTP or a FAT stick
    // has no Unix permissions, and the file is copied all the same.
    let _ = output.set_permissions(fs::Permissions::from_mode(meta.permissions().mode()));
    if let Ok(m) = meta.modified() {
        let _ = output.set_modified(m);
    }
    close_checked(output)?;
    pr.files += 1;
    Ok(())
}

fn copy_tree(src: &Path, dst: &Path, pr: &mut Progress) -> io::Result<()> {
    let meta = fs::symlink_metadata(src)?;
    let ft = meta.file_type();
    if ft.is_symlink() {
        match std::os::unix::fs::symlink(fs::read_link(src)?, dst) {
            Ok(()) => {}
            Err(e) if unsupported(&e) => pr.skipped.push(src.to_path_buf()),
            Err(e) => return Err(e),
        }
    } else if ft.is_dir() {
        fs::create_dir(dst)?;
        for e in fs::read_dir(src)? {
            let e = e?;
            if pr.cancelled() {
                return Err(cancelled());
            }
            copy_tree(&e.path(), &dst.join(e.file_name()), pr)?;
        }
        let _ = fs::set_permissions(dst, fs::Permissions::from_mode(meta.permissions().mode()));
        if let (Ok(m), Ok(f)) = (meta.modified(), fs::File::open(dst)) {
            let _ = f.set_modified(m);
        }
    } else if ft.is_file() {
        copy_file(src, dst, &meta, pr)?;
    } else {
        // Sockets, fifos and devices: nothing to copy.
        pr.skipped.push(src.to_path_buf());
    }
    Ok(())
}

fn remove_tree(p: &Path) -> io::Result<()> {
    let m = fs::symlink_metadata(p)?;
    if m.is_dir() { fs::remove_dir_all(p) } else { fs::remove_file(p) }
}

// ------------------------------------------------------------- to and from phones

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum What {
    Dir,
    File,
    /// A link, a socket, a fifo: a phone's storage holds none of them.
    Other,
}

/// One thing in a tree being copied, its path below the tree's top ("" is
/// the top itself).
#[derive(Clone, Debug)]
struct Item {
    rel: PathBuf,
    what: What,
    size: u64,
    mode: u32,
    mtime: i64,
}

fn below(root: &Path, rel: &Path) -> PathBuf {
    if rel.as_os_str().is_empty() { root.to_path_buf() } else { root.join(rel) }
}

/// Everything in `root` here, folders before what is in them.
fn walk_here(root: &Path) -> io::Result<Vec<Item>> {
    use std::os::unix::fs::MetadataExt;
    fn go(p: &Path, rel: PathBuf, out: &mut Vec<Item>) -> io::Result<()> {
        let m = fs::symlink_metadata(p)?;
        let ft = m.file_type();
        let what = if ft.is_dir() {
            What::Dir
        } else if ft.is_file() {
            What::File
        } else {
            What::Other
        };
        out.push(Item { rel: rel.clone(), what, size: if what == What::File { m.len() } else { 0 }, mode: m.mode(), mtime: m.mtime() });
        if what == What::Dir {
            for e in fs::read_dir(p)? {
                let e = e?;
                go(&e.path(), rel.join(e.file_name()), out)?;
            }
        }
        Ok(())
    }
    let mut out = Vec::new();
    go(root, PathBuf::new(), &mut out)?;
    Ok(out)
}

/// The same on a phone, asked over adb.
fn walk_phone(sync: &mut adb::Sync, root: &Path) -> io::Result<Vec<Item>> {
    fn kind(st: &adb::Stat) -> What {
        if st.is_dir() {
            What::Dir
        } else if st.is_file() {
            What::File
        } else {
            What::Other
        }
    }
    fn go(sync: &mut adb::Sync, at: &Path, rel: PathBuf, out: &mut Vec<Item>) -> io::Result<()> {
        for (name, st) in sync.list(at)? {
            let name = PathBuf::from(std::ffi::OsStr::from_bytes(&name));
            let what = kind(&st);
            let r = rel.join(&name);
            out.push(Item { rel: r.clone(), what, size: if what == What::File { st.size } else { 0 }, mode: st.mode, mtime: st.mtime });
            if what == What::Dir {
                go(sync, &at.join(&name), r, out)?;
            }
        }
        Ok(())
    }
    let st = sync.lstat(root)?.ok_or_else(|| io::Error::from(io::ErrorKind::NotFound))?;
    let what = kind(&st);
    let mut out = vec![Item { rel: PathBuf::new(), what, size: if what == What::File { st.size } else { 0 }, mode: st.mode, mtime: st.mtime }];
    if what == What::Dir {
        go(sync, root, PathBuf::new(), &mut out)?;
    }
    Ok(out)
}

/// A piece of a file on its way, from the thread that reads.
enum Piece {
    Data(Vec<u8>),
    End,
    Fail(String),
}

/// Reads `files` (below `src`, on `side`) one after another into `tx`.
fn read_files(side: &Side, src: &Path, files: &[Item], tx: &crossbeam_channel::Sender<Piece>) {
    match side {
        Side::Here => {
            for f in files {
                let p = below(src, &f.rel);
                let mut file = match fs::File::open(&p) {
                    Ok(file) => file,
                    Err(e) => {
                        let _ = tx.send(Piece::Fail(format!("{}: {e}", p.display())));
                        return;
                    }
                };
                loop {
                    let mut buf = vec![0u8; adb::CHUNK];
                    match file.read(&mut buf) {
                        Ok(0) => break,
                        Ok(n) => {
                            buf.truncate(n);
                            if tx.send(Piece::Data(buf)).is_err() {
                                return;
                            }
                        }
                        Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                        Err(e) => {
                            let _ = tx.send(Piece::Fail(format!("{}: {e}", p.display())));
                            return;
                        }
                    }
                }
                if tx.send(Piece::End).is_err() {
                    return;
                }
            }
        }
        Side::Phone(place) => {
            let mut sync = match adb::Sync::open(&place.serial) {
                Ok(s) => s,
                Err(e) => {
                    let _ = tx.send(Piece::Fail(format!("adb: {e}")));
                    return;
                }
            };
            for f in files {
                let p = place.of(&below(src, &f.rel));
                let r = sync.recv(&p, |d| tx.send(Piece::Data(d)).map_err(|_| io::Error::other("stopped")));
                match r {
                    Ok(()) => {
                        if tx.send(Piece::End).is_err() {
                            return;
                        }
                    }
                    Err(e) => {
                        let _ = tx.send(Piece::Fail(format!("{}: {e}", p.display())));
                        return;
                    }
                }
            }
            sync.quit();
        }
    }
}

/// Copies the tree `items` from `src` to `dst` (one of them, or both, on
/// a phone): the folders first, then the files, each read on a thread of
/// its own while the last piece is written. `made`: the top of the copy
/// is there now (and is to go when the copy fails).
fn transfer(items: &[Item], src: &Path, from: &Side, dst: &Path, to: &Side, pr: &mut Progress, made: &mut bool) -> io::Result<()> {
    let dirs: Vec<&Item> = items.iter().filter(|i| i.what == What::Dir).collect();
    match to {
        Side::Here => {
            for d in &dirs {
                fs::create_dir(below(dst, &d.rel))?;
                *made = true;
            }
        }
        Side::Phone(place) if !dirs.is_empty() => {
            // The top with a plain mkdir: it fails when something is there.
            let top = place.of(dst);
            adb::shell(&place.serial, &format!("mkdir {}", adb::quoted(&top).map_err(io::Error::other)?), None).map_err(io::Error::other)?;
            *made = true;
            let rest: Vec<PathBuf> = dirs.iter().filter(|d| !d.rel.as_os_str().is_empty()).map(|d| place.of(&below(dst, &d.rel))).collect();
            if !rest.is_empty() {
                adb::make_dirs(&place.serial, &rest).map_err(io::Error::other)?;
            }
        }
        Side::Phone(_) => {}
    }
    for i in items.iter().filter(|i| i.what == What::Other) {
        pr.skipped.push(below(src, &i.rel));
    }
    let files: Vec<Item> = items.iter().filter(|i| i.what == What::File).cloned().collect();
    if files.is_empty() {
        return Ok(());
    }
    let (tx, rx) = crossbeam_channel::bounded::<Piece>(32);
    let reader = {
        let (side, src, files) = (from.clone(), src.to_path_buf(), files.clone());
        std::thread::Builder::new().name("read".into()).spawn(move || read_files(&side, &src, &files, &tx))?
    };
    let result = write_files(&files, &rx, src, dst, to, pr, made);
    // Dropped first: a reader still sending stops at once.
    drop(rx);
    let _ = reader.join();
    result
}

fn write_files(files: &[Item], rx: &crossbeam_channel::Receiver<Piece>, src: &Path, dst: &Path, to: &Side, pr: &mut Progress, made: &mut bool) -> io::Result<()> {
    let mut sync = match to {
        Side::Phone(p) => Some(adb::Sync::open(&p.serial)?),
        Side::Here => None,
    };
    for f in files {
        pr.file = below(src, &f.rel);
        let target = below(dst, &f.rel);
        let mut file = match (to, sync.as_mut()) {
            (Side::Phone(place), Some(s)) => {
                s.send_start(&place.of(&target), 0o100000 | (f.mode & 0o777))?;
                None
            }
            _ => Some(fs::OpenOptions::new().write(true).create_new(true).open(&target)?),
        };
        *made = true;
        loop {
            let piece = match rx.recv_timeout(Duration::from_millis(200)) {
                Ok(p) => p,
                Err(crossbeam_channel::RecvTimeoutError::Timeout) => {
                    if pr.cancelled() {
                        return Err(cancelled());
                    }
                    continue;
                }
                Err(_) => return Err(io::Error::other("reading stopped")),
            };
            if pr.cancelled() {
                return Err(cancelled());
            }
            match piece {
                Piece::Data(d) => {
                    match (&mut file, sync.as_mut()) {
                        (Some(fh), _) => fh.write_all(&d)?,
                        (None, Some(s)) => s.send_data(&d)?,
                        (None, None) => unreachable!(),
                    }
                    pr.add(d.len() as u64);
                }
                Piece::End => break,
                Piece::Fail(e) => return Err(io::Error::other(e)),
            }
        }
        match (file, sync.as_mut()) {
            (Some(fh), _) => {
                if let Some(t) = std::time::UNIX_EPOCH.checked_add(Duration::from_secs(f.mtime.max(0) as u64)) {
                    let _ = fh.set_modified(t);
                }
                close_checked(fh)?;
            }
            // The answer is read later, with the next ones: the files go
            // one after another without waiting.
            (None, Some(s)) => s.send_done_later(f.mtime)?,
            (None, None) => unreachable!(),
        }
        pr.files += 1;
    }
    if let Some(mut s) = sync {
        s.settle()?;
        s.quit();
    }
    Ok(())
}

/// How one thing is copied, and how big it is.
enum Plan {
    /// Here to here: the kernel copies.
    Here(u64),
    /// From one place on a phone to another on the same phone: the phone
    /// copies, nothing goes through the cable.
    OnPhone(u64),
    /// Between here and a phone, or two phones.
    Items(Vec<Item>),
}

impl Plan {
    fn size(&self) -> u64 {
        match self {
            Plan::Here(n) | Plan::OnPhone(n) => *n,
            Plan::Items(items) => items.iter().map(|i| i.size).sum(),
        }
    }
}

/// Removes what a failed copy left at `target`.
fn take_back(to: &Side, target: &Path) {
    match to {
        Side::Here => {
            let _ = remove_tree(target);
        }
        Side::Phone(place) => {
            let _ = adb::remove(&place.serial, &place.of(target));
        }
    }
}

/// Copies or moves `sources` into `dest`, telling `report` how far it is,
/// until `cancel` is set. To or from a phone on adb, adb's own transfer
/// carries the files (adbfs is only for looking).
pub fn run_op(kind: OpKind, sources: &[PathBuf], dest: &Path, cancel: &AtomicBool, report: Report) -> Outcome {
    let mut out = Outcome::default();
    let to = Side::of(dest);
    // Names on a phone are looked up there: adbfs answers from a cache.
    let mut to_sync = match &to {
        Side::Phone(p) => adb::Sync::open(&p.serial).ok(),
        Side::Here => None,
    };
    let mut free = |name: &str| -> io::Result<PathBuf> {
        match (&to, to_sync.as_mut()) {
            (Side::Phone(place), Some(s)) => free_name_with(dest, name, |p| s.lstat(&place.of(p)).map(|st| st.is_some())),
            (Side::Phone(_), None) => Err(io::Error::other("the phone does not answer over adb")),
            (Side::Here, _) => Ok(free_name(dest, name)),
        }
    };
    let mut slow: Vec<(&PathBuf, Side)> = Vec::new();
    for s in sources {
        if cancel.load(Ordering::Relaxed) {
            out.cancelled = true;
            return out;
        }
        let name = file_name(s);
        let from = Side::of(s);
        if kind == OpKind::Move {
            if s.parent() == Some(dest) {
                continue;
            }
            match (&from, &to) {
                // A move within one drive is a rename: instant, whatever
                // the size.
                (Side::Here, Side::Here) => {
                    let target = free_name(dest, &name);
                    match rename_noreplace(s, &target) {
                        Ok(()) => {
                            if target.file_name() != s.file_name() {
                                out.renamed += 1;
                            }
                            out.done.push((s.clone(), target));
                            continue;
                        }
                        Err(e) if e.raw_os_error() == Some(libc::EXDEV) => {}
                        Err(e) => {
                            out.errors.push(format!("{name}: {e}"));
                            continue;
                        }
                    }
                }
                // Within one phone: its own mv (a rename where it can be).
                (Side::Phone(a), Side::Phone(b)) if a.serial == b.serial => {
                    let r = free(&name).map_err(|e| e.to_string()).and_then(|target| {
                        let cmd = format!("mv {} {}", adb::quoted(&a.path)?, adb::quoted(&b.of(&target))?);
                        adb::shell(&a.serial, &cmd, Some(cancel)).map(|_| target)
                    });
                    match r {
                        Ok(target) => {
                            if target.file_name() != s.file_name() {
                                out.renamed += 1;
                            }
                            out.done.push((s.clone(), target));
                        }
                        Err(e) if e == "cancelled" => {
                            out.cancelled = true;
                            return out;
                        }
                        Err(e) => out.errors.push(format!("{name}: {e}")),
                    }
                    continue;
                }
                _ => {}
            }
        }
        slow.push((s, from));
    }
    if slow.is_empty() {
        return out;
    }
    // What each one holds: the progress is over all of them.
    let mut plans: Vec<(&PathBuf, Side, Plan)> = Vec::new();
    for (s, from) in slow {
        let plan = match (&from, &to) {
            (Side::Here, Side::Here) => Ok(Plan::Here(tree_size(s))),
            (Side::Here, Side::Phone(_)) => walk_here(s).map(Plan::Items),
            (Side::Phone(a), _) => adb::Sync::open(&a.serial).and_then(|mut sync| {
                let items = walk_phone(&mut sync, &a.path);
                sync.quit();
                let items = items?;
                Ok(match &to {
                    Side::Phone(b) if b.serial == a.serial => Plan::OnPhone(items.iter().map(|i| i.size).sum()),
                    _ => Plan::Items(items),
                })
            }),
        };
        match plan {
            Ok(p) => plans.push((s, from, p)),
            Err(e) => out.errors.push(format!("{}: {e}", file_name(s))),
        }
    }
    let total = plans.iter().map(|(_, _, p)| p.size()).sum();
    let mut pr = Progress {
        done: 0,
        total,
        files: 0,
        file: plans.first().map(|(s, _, _)| s.to_path_buf()).unwrap_or_default(),
        last: Instant::now() - Duration::from_secs(1),
        report,
        cancel,
        skipped: Vec::new(),
    };
    pr.add(0);
    for (s, from, plan) in plans {
        let name = file_name(s);
        let target = match free(&name) {
            Ok(t) => t,
            Err(e) => {
                out.errors.push(format!("{name}: {e}"));
                continue;
            }
        };
        pr.file = s.to_path_buf();
        let mut made = false;
        let result = match &plan {
            Plan::Here(_) => {
                let r = copy_tree(s, &target, &mut pr);
                // Something was there after all: it is not this copy's.
                made = !matches!(&r, Err(e) if e.kind() == io::ErrorKind::AlreadyExists);
                r
            }
            Plan::OnPhone(size) => {
                let (Side::Phone(a), Side::Phone(b)) = (&from, &to) else { unreachable!() };
                made = true;
                let r = adb::quoted(&a.path)
                    .and_then(|f| Ok(format!("cp -r {f} {}", adb::quoted(&b.of(&target))?)))
                    .and_then(|cmd| adb::shell(&a.serial, &cmd, Some(cancel)));
                match r {
                    Ok(_) => {
                        pr.add(*size);
                        Ok(())
                    }
                    Err(e) if e == "cancelled" => Err(cancelled()),
                    Err(e) => Err(io::Error::other(e)),
                }
            }
            Plan::Items(items) => transfer(items, s, &from, &target, &to, &mut pr, &mut made),
        };
        match result {
            Ok(()) => {
                if kind == OpKind::Move {
                    let gone = match &from {
                        Side::Here => remove_tree(s).map_err(|e| e.to_string()),
                        Side::Phone(a) => adb::remove(&a.serial, &a.path),
                    };
                    if let Err(e) = gone {
                        out.errors.push(format!("{name}: copied, but the original stays: {e}"));
                    }
                }
                if target.file_name() != s.file_name() {
                    out.renamed += 1;
                }
                out.done.push((s.clone(), target));
            }
            Err(e) => {
                // Half a copy is worse than none.
                if made {
                    take_back(&to, &target);
                }
                if e.kind() == io::ErrorKind::Interrupted {
                    out.cancelled = true;
                    break;
                }
                out.errors.push(format!("{name}: {e}"));
            }
        }
    }
    if let Some(s) = to_sync {
        s.quit();
    }
    out.files = pr.files;
    out.bytes = pr.done;
    out.skipped = pr.skipped.iter().map(|p| crate::util::tilde(p)).collect();
    out
}

// ------------------------------------------------------------- trash

/// Moves `paths` to the trash: the configured command (fct-rm), or gio.
/// Setting `cancel` stops it (fct-rm logs that it was stopped).
pub fn trash(paths: &[PathBuf], command: &[String], cancel: &AtomicBool) -> Result<(), String> {
    let mut cmd = if let Some((prog, args)) = command.split_first()
        && Path::new(prog).exists()
    {
        let mut c = Command::new(prog);
        c.args(args);
        c
    } else if have("gio") {
        let mut c = Command::new("gio");
        c.args(["trash", "--"]);
        c
    } else {
        return Err("no trash tool (gio) here".into());
    };
    // Its messages go to a file, not a pipe: waiting on the process while
    // it fills a pipe nobody reads would hang both.
    let err_path = std::env::temp_dir().join(format!("matrix-path-picker-trash-{}.err", std::process::id()));
    let err = fs::File::create(&err_path).map_err(|e| e.to_string())?;
    cmd.args(paths).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::from(err));
    crate::util::die_with_parent(&mut cmd);
    let mut child = cmd.spawn().map_err(|e| e.to_string())?;
    let mut stopped = false;
    let status = loop {
        match child.try_wait() {
            Ok(Some(s)) => break Some(s),
            Ok(None) => {
                if cancel.load(Ordering::Relaxed) && !stopped {
                    stopped = true;
                    unsafe { libc::kill(child.id() as libc::pid_t, libc::SIGTERM) };
                }
                std::thread::sleep(Duration::from_millis(50));
            }
            Err(_) => break None,
        }
    };
    let stderr = fs::read_to_string(&err_path).unwrap_or_default();
    let _ = fs::remove_file(&err_path);
    let still: Vec<&PathBuf> = paths.iter().filter(|p| fs::symlink_metadata(p).is_ok()).collect();
    if status.is_some_and(|s| s.success()) && still.is_empty() {
        return Ok(());
    }
    if stopped {
        return Err("cancelled".into());
    }
    let msg = stderr.lines().last().unwrap_or("").trim().to_string();
    Err(if msg.is_empty() { format!("{} item(s) could not go to the trash", still.len().max(1)) } else { msg })
}

/// Deletes `paths` for good, one after another until `cancel` is set.
pub fn delete_for_good(paths: &[PathBuf], cancel: &AtomicBool) -> Result<(), String> {
    let mut errors: Vec<String> = Vec::new();
    for p in paths {
        if cancel.load(Ordering::Relaxed) {
            errors.push("cancelled".into());
            break;
        }
        // On a phone its own rm: adbfs would ask the phone once for
        // every file.
        let r = match adb::locate(p) {
            Some(place) => adb::remove(&place.serial, &place.path),
            None => remove_tree(p).map_err(|e| e.to_string()),
        };
        if let Err(e) = r {
            errors.push(format!("{}: {e}", file_name(p)));
        }
    }
    if errors.is_empty() { Ok(()) } else { Err(errors.join("; ")) }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmpdir(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("mpp-ops-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn free_names() {
        let d = tmpdir("free");
        fs::write(d.join("a.txt"), "x").unwrap();
        fs::write(d.join("a (2).txt"), "x").unwrap();
        assert_eq!(free_name(&d, "a.txt"), d.join("a (3).txt"));
        assert_eq!(free_name(&d, "b"), d.join("b"));
        fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn no_replace() {
        let d = tmpdir("norep");
        fs::write(d.join("a"), "1").unwrap();
        fs::write(d.join("b"), "2").unwrap();
        assert!(rename_noreplace(&d.join("a"), &d.join("b")).is_err());
        assert_eq!(fs::read_to_string(d.join("b")).unwrap(), "2");
        rename_noreplace(&d.join("a"), &d.join("c")).unwrap();
        fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn patterns() {
        let files = vec![PathBuf::from("/x/IMG_1.jpg"), PathBuf::from("/x/scan.png"), PathBuf::from("/x/README")];
        assert_eq!(batch_names(&files, "trip-{nn}{ext}"), vec!["trip-01.jpg", "trip-02.png", "trip-03"]);
        assert_eq!(batch_names(&files, "{name}{ext}"), vec!["IMG_1.jpg", "scan.png", "README"]);
        assert_eq!(batch_names(&files, "{name}-old{ext}"), vec!["IMG_1-old.jpg", "scan-old.png", "README-old"]);
        assert_eq!(batch_names(&files, "a{x}b{"), vec!["a{x}b{", "a{x}b{", "a{x}b{"]);
    }

    #[test]
    fn batch_swap_and_collisions() {
        let d = tmpdir("batch");
        fs::write(d.join("a.txt"), "A").unwrap();
        fs::write(d.join("b.txt"), "B").unwrap();
        let files = vec![d.join("a.txt"), d.join("b.txt")];
        // Same name twice: refused.
        assert!(batch_problem(&files, &["c.txt".into(), "c.txt".into()]).is_some());
        // A swap works.
        batch_rename(&files, &["b.txt".into(), "a.txt".into()]).unwrap();
        assert_eq!(fs::read_to_string(d.join("a.txt")).unwrap(), "B");
        assert_eq!(fs::read_to_string(d.join("b.txt")).unwrap(), "A");
        fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn copy_and_move() {
        let d = tmpdir("copy");
        let src = d.join("src");
        fs::create_dir_all(src.join("sub")).unwrap();
        fs::write(src.join("sub/f.txt"), "hello").unwrap();
        std::os::unix::fs::symlink("sub/f.txt", src.join("link")).unwrap();
        let dest = d.join("dest");
        fs::create_dir(&dest).unwrap();
        let cancel = AtomicBool::new(false);
        let mut seen = 0;
        let mut report = |done: u64, total: u64, _: &Path| {
            assert!(done <= total);
            seen += 1;
        };
        let out = run_op(OpKind::Copy, &[src.clone()], &dest, &cancel, &mut report);
        assert!(out.errors.is_empty(), "{:?}", out.errors);
        assert_eq!((out.files, out.bytes), (1, 5));
        assert!(seen > 0);
        assert_eq!(fs::read_to_string(dest.join("src/sub/f.txt")).unwrap(), "hello");
        assert!(fs::symlink_metadata(dest.join("src/link")).unwrap().file_type().is_symlink());
        // Copying again: the name is taken, so it becomes "src (2)".
        let out = run_op(OpKind::Copy, &[src.clone()], &dest, &cancel, &mut |_, _, _| {});
        assert_eq!(out.renamed, 1);
        assert!(dest.join("src (2)/sub/f.txt").exists());
        // Move (same drive: a rename).
        let out = run_op(OpKind::Move, &[src.clone()], &dest, &cancel, &mut |_, _, _| {});
        assert_eq!(out.done.len(), 1);
        assert!(!src.exists());
        assert!(dest.join("src (3)").exists());
        // Cancelled before it starts: nothing half-copied is left.
        cancel.store(true, Ordering::Relaxed);
        let out = run_op(OpKind::Copy, &[dest.join("src (3)")], &d, &cancel, &mut |_, _, _| {});
        assert!(out.cancelled);
        assert!(!d.join("src (3)").exists());
        fs::remove_dir_all(&d).unwrap();
    }
}
