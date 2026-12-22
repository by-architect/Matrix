// places — where this machine keeps folders, and what arrives in its
// download folders.
//
//   places      its home, each drive or cloud drive mounted under /mnt (as
//               the drive-automount and cloud modules make them) and each
//               removable one under /run/media: how big, how full, and the
//               folders at the top of each. The Sync tab draws them as boxes
//               with the pairs, backups and Syncthing folders between them.
//   downloads   the newest files of ~/Downloads, sizes and times, so the
//               Files tab sees a download arrive and grow.
//
// A drive that is not mounted is not woken up to be read: an automount
// that sleeps (autofs only) stays asleep, and a cloud drive (rclone, FUSE)
// is asked on a thread of its own, given up on after two seconds — a
// mount whose network is gone must never hang the agent.

use std::collections::{HashMap, HashSet};
use std::ffi::CString;
use std::sync::mpsc::channel;
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

use crate::agent::Ctx;
use crate::proto::{DlDir, DlFile, Downloads, Place, Places};

/// Mount point -> file system type, the last mount on each winning (a
/// drive mounted over its automount says its own type).
fn mounts() -> HashMap<String, String> {
    let mut out = HashMap::new();
    for line in std::fs::read_to_string("/proc/self/mounts").unwrap_or_default().lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.len() >= 3 {
            out.insert(f[1].replace("\\040", " "), f[2].to_string());
        }
    }
    out
}

fn statvfs(path: &str) -> Option<(u64, u64)> {
    let c = CString::new(path).ok()?;
    let mut st: libc::statvfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statvfs(c.as_ptr(), &mut st) } != 0 {
        return None;
    }
    let frsize = st.f_frsize as u64;
    let total = st.f_blocks as u64 * frsize;
    let free = st.f_bfree as u64 * frsize;
    Some((total, total.saturating_sub(free)))
}

/// The folders at the top of `path`, hidden ones left out, sorted as a
/// person reads them.
pub fn top_folders(path: &str) -> Vec<String> {
    let mut out: Vec<String> = std::fs::read_dir(path)
        .map(|d| {
            d.flatten()
                .filter(|e| e.file_type().map(|t| t.is_dir()).unwrap_or(false))
                .map(|e| e.file_name().to_string_lossy().into_owned())
                .filter(|n| !n.starts_with('.') && n != "lost+found" && n != "LOST.DIR")
                .collect()
        })
        .unwrap_or_default();
    out.sort_by_key(|n| n.to_lowercase());
    out.truncate(80);
    out
}

/// Size and folders of a mount that may hang (FUSE), on a thread of its
/// own. One such thread per mount at most: a stuck one is waited out, not
/// joined by another.
fn read_slow(path: &str) -> Option<((u64, u64), Vec<String>)> {
    static PENDING: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();
    let pending = PENDING.get_or_init(|| Mutex::new(HashSet::new()));
    if !pending.lock().ok()?.insert(path.to_string()) {
        return None;
    }
    let (tx, rx) = channel();
    let p = path.to_string();
    std::thread::spawn(move || {
        let size = statvfs(&p).unwrap_or((0, 0));
        let folders = top_folders(&p);
        let _ = tx.send((size, folders));
        if let Ok(mut set) = PENDING.get().unwrap().lock() {
            set.remove(&p);
        }
    });
    rx.recv_timeout(Duration::from_secs(2)).ok()
}

pub fn places(ctx: &Ctx) -> Places {
    let m = mounts();
    let mut items = Vec::new();
    let (total, used) = statvfs(&ctx.home).unwrap_or((0, 0));
    items.push(Place { path: ctx.home.clone(), kind: "home".into(), label: "home".into(), mounted: true, total, used, folders: top_folders(&ctx.home) });

    // Drives: what is (or may be auto-)mounted under /mnt, not the other
    // machines' disks seen over SSH (ssh-*), nor folders left behind.
    let mut dirs: Vec<(String, String)> = Vec::new();
    if let Ok(d) = std::fs::read_dir("/mnt") {
        for e in d.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            if name.starts_with("ssh-") || name.starts_with('.') {
                continue;
            }
            dirs.push((format!("/mnt/{name}"), name));
        }
    }
    let media = format!("/run/media/{}", ctx.user);
    if let Ok(d) = std::fs::read_dir(&media) {
        for e in d.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            dirs.push((format!("{media}/{name}"), name));
        }
    }
    dirs.sort();
    for (path, name) in dirs {
        let Some(fs) = m.get(&path) else { continue };
        let cloud = name.starts_with("cloud-") || fs.contains("rclone");
        let mounted = fs != "autofs";
        let mut p = Place {
            label: name.strip_prefix("cloud-").unwrap_or(&name).to_string(),
            kind: if cloud { "cloud" } else { "drive" }.into(),
            path: path.clone(),
            mounted,
            ..Default::default()
        };
        if mounted {
            if fs.starts_with("fuse") {
                if let Some(((t, u), folders)) = read_slow(&path) {
                    (p.total, p.used, p.folders) = (t, u, folders);
                }
            } else {
                (p.total, p.used) = statvfs(&path).unwrap_or((0, 0));
                p.folders = top_folders(&path);
            }
        }
        items.push(p);
    }
    Places { items }
}

/// The download folder: XDG's when user-dirs.dirs names one, else
/// ~/Downloads.
fn download_dirs(ctx: &Ctx) -> Vec<String> {
    let mut out = vec![format!("{}/Downloads", ctx.home)];
    let conf = std::env::var("XDG_CONFIG_HOME").unwrap_or_else(|_| format!("{}/.config", ctx.home));
    for line in std::fs::read_to_string(format!("{conf}/user-dirs.dirs")).unwrap_or_default().lines() {
        if let Some(v) = line.strip_prefix("XDG_DOWNLOAD_DIR=") {
            let v = v.trim_matches('"').replace("$HOME", &ctx.home);
            if !out.contains(&v) {
                out.push(v);
            }
        }
    }
    out.retain(|d| std::path::Path::new(d).is_dir());
    out
}

pub fn downloads(ctx: &Ctx) -> Downloads {
    let dirs = download_dirs(ctx)
        .into_iter()
        .map(|path| DlDir { files: newest(&path, 40), path })
        .collect();
    Downloads { dirs }
}

/// The newest `n` entries of a folder, newest first.
pub fn newest(path: &str, n: usize) -> Vec<DlFile> {
    let mut files: Vec<DlFile> = std::fs::read_dir(path)
        .map(|d| {
            d.flatten()
                .filter_map(|e| {
                    let name = e.file_name().to_string_lossy().into_owned();
                    if name.starts_with('.') {
                        return None;
                    }
                    let meta = e.metadata().ok()?;
                    let mtime = meta.modified().ok()?.duration_since(std::time::UNIX_EPOCH).ok()?.as_secs_f64();
                    Some(DlFile { name, size: meta.len(), mtime, dir: meta.is_dir() })
                })
                .collect()
        })
        .unwrap_or_default();
    files.sort_by(|a, b| b.mtime.partial_cmp(&a.mtime).unwrap_or(std::cmp::Ordering::Equal));
    files.truncate(n);
    files
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn folders_leave_out_hidden_ones() {
        let dir = std::env::temp_dir().join(format!("mm-places-{}", std::process::id()));
        for d in ["Pictures", ".config", "Downloads", "lost+found"] {
            std::fs::create_dir_all(dir.join(d)).unwrap();
        }
        std::fs::write(dir.join("notes.txt"), "x").unwrap();
        assert_eq!(top_folders(dir.to_str().unwrap()), vec!["Downloads".to_string(), "Pictures".to_string()]);
        let newest = newest(dir.to_str().unwrap(), 10);
        assert!(newest.iter().any(|f| f.name == "notes.txt" && !f.dir && f.size == 1));
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
