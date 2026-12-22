// mounts — this machine's mounted drives, where exactly each is mounted: the
// system disk, USB sticks under /run/media, the rclone and sshfs mounts in
// /mnt, … read from /proc/self/mountinfo. alt+p (devices.rs) lists the ones
// that are no USB device after the devices of every machine. How full each
// is comes in a moment later, from its own thread, so a network mount that
// does not answer never holds the list up.

use std::collections::HashMap;
use std::ffi::CString;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};

use crossbeam_channel::Sender;

use crate::app::AppEvent;

#[derive(Clone, Debug)]
pub struct Mount {
    pub point: Option<PathBuf>,
    pub source: String,
    pub fstype: String,
    pub label: Option<String>,
}

pub fn unescape(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'\\' && i + 3 < b.len() && b[i + 1..i + 4].iter().all(|c| (b'0'..=b'7').contains(c)) {
            let v = (b[i + 1] - b'0') * 64 + (b[i + 2] - b'0') * 8 + (b[i + 3] - b'0');
            out.push(v);
            i += 4;
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

const REAL: &[&str] = &[
    "ext2", "ext3", "ext4", "btrfs", "xfs", "f2fs", "bcachefs", "zfs", "jfs", "reiserfs", "vfat", "exfat", "msdos",
    "ntfs", "ntfs3", "fuseblk", "hfs", "hfsplus", "apfs", "iso9660", "udf", "nfs", "nfs4", "cifs", "smb3", "smbfs",
    "9p", "virtiofs", "sshfs", "davfs", "ceph", "glusterfs",
];

fn wanted(point: &str, fstype: &str, root: &str) -> bool {
    let fuse = fstype.starts_with("fuse.") && !matches!(fstype, "fuse.portal" | "fuse.gvfsd-fuse" | "fuse.xdg-document-portal");
    if !(REAL.contains(&fstype) || fuse) {
        return false;
    }
    // A bind mount of a folder (the store, a sandbox) is not a drive; a
    // btrfs subvolume is.
    if root != "/" && fstype != "btrfs" && !fuse {
        return false;
    }
    if point.starts_with("/run/media/") {
        return true;
    }
    !["/proc", "/sys", "/dev", "/run", "/var/lib/docker", "/var/lib/containers", "/snap", "/nix/store"]
        .iter()
        .any(|p| point == *p || point.starts_with(&format!("{p}/")))
}

fn labels() -> HashMap<PathBuf, String> {
    let mut m = HashMap::new();
    if let Ok(rd) = std::fs::read_dir("/dev/disk/by-label") {
        for e in rd.flatten() {
            if let Ok(target) = std::fs::canonicalize(e.path()) {
                let raw = e.file_name().to_string_lossy().into_owned();
                m.insert(target, raw.replace("\\x20", " "));
            }
        }
    }
    m
}

pub fn list() -> Vec<Mount> {
    let labels = labels();
    let mut out: Vec<Mount> = Vec::new();
    let text = std::fs::read_to_string("/proc/self/mountinfo").unwrap_or_default();
    for line in text.lines() {
        let f: Vec<&str> = line.split(' ').collect();
        let Some(dash) = f.iter().position(|x| *x == "-") else { continue };
        if f.len() < dash + 3 || dash < 6 {
            continue;
        }
        let root = unescape(f[3]);
        let point = unescape(f[4]);
        let fstype = f[dash + 1].to_string();
        let source = unescape(f[dash + 2]);
        if !wanted(&point, &fstype, &root) {
            continue;
        }
        let label = std::fs::canonicalize(&source).ok().and_then(|d| labels.get(&d).cloned());
        out.retain(|m| m.point.as_deref() != Some(Path::new(&point)));
        out.push(Mount {
            point: Some(PathBuf::from(point)),
            source,
            fstype,
            label,
        });
    }
    out.sort_by(|a, b| a.point.cmp(&b.point));
    out
}

fn statvfs(p: &Path) -> Option<(u64, u64)> {
    let c = CString::new(p.as_os_str().as_bytes()).ok()?;
    let mut s: libc::statvfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statvfs(c.as_ptr(), &mut s) } != 0 {
        return None;
    }
    let f = s.f_frsize as u64;
    Some((s.f_blocks as u64 * f, s.f_bavail as u64 * f))
}

/// Asks each mount point how full it is, each on its own thread.
pub fn measure(points: Vec<PathBuf>, seq: u64, tx: &Sender<AppEvent>) {
    for point in points {
        let tx = tx.clone();
        std::thread::Builder::new()
            .name("statvfs".into())
            .spawn(move || {
                let space = statvfs(&point);
                let _ = tx.send(AppEvent::MountSpace { seq, point, space });
            })
            .ok();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escapes() {
        assert_eq!(unescape("/run/media/sam/My\\040Disk"), "/run/media/sam/My Disk");
        assert_eq!(unescape("/plain"), "/plain");
    }

    #[test]
    fn which_mounts() {
        assert!(wanted("/", "ext4", "/"));
        assert!(wanted("/boot", "vfat", "/"));
        assert!(wanted("/mnt/ssh-logos", "fuse.sshfs", "/"));
        assert!(wanted("/run/media/sam/USB", "exfat", "/"));
        assert!(wanted("/home", "btrfs", "/@home"));
        assert!(!wanted("/nix/store", "ext4", "/nix/store"));
        assert!(!wanted("/run/user/1000", "tmpfs", "/"));
        assert!(!wanted("/run/user/1000/doc", "fuse.portal", "/"));
        assert!(!wanted("/proc", "proc", "/"));
    }
}
