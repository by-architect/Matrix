// devices — alt+p: what is plugged into every machine, in one list: USB
// drives, phones with USB debugging (adb), phones in file transfer mode
// (MTP), a phone's own storage (its SD card, a stick in its port), and this
// machine's other mounts (its disks, the cloud drives).
//
// How it works:
//   1. One small shell script asks a machine what it has: lsblk for drives,
//      the USB devices from /sys (which tells a phone in MTP mode apart),
//      `adb devices` with each phone's name, and on a phone its volumes (the
//      login may not list /storage, so they come from the links Termux made
//      to each: ~/storage/external-N). It runs here as it is and on the
//      other machines over SSH, all at once; each machine's rows come in as
//      it answers.
//   2. Each device is listed once, the fastest way it is connected: a phone
//      on the cable is not listed again for its adb over the network, nor
//      for MTP when adb can open it. A phone that is one of your machines
//      (Seraph names it after its host) opens as that machine, through the
//      cable.
//   3. Enter opens a device, mounting it first on the machine it is plugged
//      into: a drive with udisks (agent-host's polkit rule allows that over
//      SSH), a phone with adbfs or jmtpfs into
//      $XDG_RUNTIME_DIR/matrix-path-picker/devices/. A drive the machine's
//      fstab names (a backup drive drive-automount looks after) opens at its
//      own folder, which mounts it the usual way: never a second mount. A
//      device on another machine opens through that machine's mount. alt+d
//      unmounts.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use crate::machines::{Machine, Route};
use crate::util::sh_quote;

// ------------------------------------------------------------- what a machine says

const SCRIPT: &str = r#"export LC_ALL=C
if [ -d /storage/emulated ] && [ -d /system/bin ]; then
  echo @android
  for v in /storage/* "$HOME"/storage/external-*; do
    case $v in "$HOME"/*) v=$(readlink "$v") || continue ;; esac
    n=${v#/storage/}
    n=${n%%/*}
    case $n in emulated|self|'*'|'') continue ;; esac
    src=$(grep " /mnt/media_rw/$n " /proc/mounts 2>/dev/null | head -n 1 | cut -d' ' -f1)
    printf 'vol\t%s\t%s\n' "$n" "$src"
  done
  echo @end
  exit 0
fi
echo @lsblk
if command -v lsblk >/dev/null 2>&1; then
  lsblk -J -b --tree -o NAME,PATH,LABEL,UUID,PARTUUID,SIZE,FSTYPE,MOUNTPOINTS,RM,HOTPLUG,TRAN,TYPE,MODEL,VENDOR,SERIAL 2>/dev/null
fi
if command -v findmnt >/dev/null 2>&1; then
  echo @fstab
  findmnt --fstab -rn -o SOURCE,TARGET 2>/dev/null
  echo @autofs
  findmnt -rn -t autofs -o TARGET 2>/dev/null
fi
echo @usb
for d in /sys/bus/usb/devices/*; do
  [ -f "$d/idVendor" ] || continue
  b=${d##*/}
  printf 'dev\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$b" "$(cat "$d/busnum" 2>/dev/null)" "$(cat "$d/devnum" 2>/dev/null)" \
    "$(cat "$d/serial" 2>/dev/null)" "$(cat "$d/manufacturer" 2>/dev/null)" "$(cat "$d/product" 2>/dev/null)" \
    "$(cat "$d/bDeviceClass" 2>/dev/null)"
  for i in "$d/$b":*; do
    [ -f "$i/bInterfaceClass" ] || continue
    printf 'if\t%s\t%s\t%s\t%s\t%s\n' "$b" "$(cat "$i/bInterfaceClass")" "$(cat "$i/bInterfaceSubClass")" \
      "$(cat "$i/bInterfaceProtocol")" "$(cat "$i/interface" 2>/dev/null)"
  done
done
if command -v adb >/dev/null 2>&1; then
  echo @adb
  adb devices -l 2>/dev/null
  echo @adbnames
  adb devices 2>/dev/null | while IFS='	' read -r s state; do
    [ "$state" = device ] || continue
    name=$(adb -s "$s" shell settings get global device_name </dev/null 2>/dev/null | tr -d '\r')
    real=$(adb -s "$s" shell getprop ro.serialno </dev/null 2>/dev/null | tr -d '\r')
    printf 'name\t%s\t%s\t%s\n' "$s" "$name" "$real"
  done
fi
echo @fuse
grep -E ' fuse\.(adbfs|jmtpfs) ' /proc/self/mounts 2>/dev/null
echo @end
"#;

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Drive {
    /// The block device: what udisks mounts.
    pub dev: String,
    pub label: Option<String>,
    pub uuid: Option<String>,
    pub partuuid: Option<String>,
    pub size: u64,
    pub fstype: String,
    pub mount: Option<PathBuf>,
    /// The disk it is on: "SanDisk Ultra".
    pub model: String,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct UsbDev {
    /// Its name in /sys/bus/usb/devices ("1-2").
    pub id: String,
    pub bus: u32,
    pub dev: u32,
    pub serial: String,
    pub maker: String,
    pub product: String,
    pub class: u8,
    /// (class, subclass, protocol, name) of each interface.
    pub ifaces: Vec<(u8, u8, u8, String)>,
}

impl UsbDev {
    /// Shares its files over MTP (or PTP, as cameras do).
    pub fn mtp(&self) -> bool {
        self.ifaces.iter().any(|(c, s, p, n)| n.contains("MTP") || (*c == 6 && *s == 1 && *p == 1))
    }

    /// Has USB debugging on.
    pub fn adb(&self) -> bool {
        self.ifaces.iter().any(|(c, s, p, _)| *c == 0xff && *s == 0x42 && *p == 1)
    }
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct AdbDev {
    pub serial: String,
    /// Allowed (`device`), not waiting for "Allow USB debugging?".
    pub ready: bool,
    pub state: String,
    /// On a cable (not `adb connect <address>`).
    pub usb: bool,
    pub model: String,
}

#[derive(Clone, Debug, Default)]
pub struct Listing {
    pub android: bool,
    pub drives: Vec<Drive>,
    pub usb: Vec<UsbDev>,
    pub adb: Vec<AdbDev>,
    /// adb serial → (Android's device name, the phone's own serial).
    pub names: HashMap<String, (String, String)>,
    /// The picker's phone mounts there: (type, mount point, what).
    pub fuse: Vec<(String, PathBuf)>,
    /// A phone's volumes: (name in /storage, the device under it).
    pub volumes: Vec<(String, String)>,
    /// The machine's fstab: (what, where).
    pub fstab: Vec<(String, PathBuf)>,
    /// Where it mounts things on first use (systemd automounts).
    pub autofs: Vec<PathBuf>,
}

impl Drive {
    /// Its folder in the machine's fstab, by any of the names fstab uses.
    pub fn in_fstab<'a>(&self, fstab: &'a [(String, PathBuf)]) -> Option<&'a PathBuf> {
        let mut names = vec![self.dev.clone()];
        if let Some(u) = &self.uuid {
            names.push(format!("UUID={u}"));
            names.push(format!("/dev/disk/by-uuid/{u}"));
        }
        if let Some(u) = &self.partuuid {
            names.push(format!("PARTUUID={u}"));
            names.push(format!("/dev/disk/by-partuuid/{u}"));
        }
        if let Some(l) = &self.label {
            names.push(format!("LABEL={l}"));
            names.push(format!("/dev/disk/by-label/{}", l.replace(' ', "\\x20")));
        }
        fstab.iter().find(|(what, _)| names.contains(what)).map(|(_, at)| at)
    }
}

/// `adb devices -l`, line by line.
pub fn parse_adb(text: &str) -> Vec<AdbDev> {
    text.lines()
        .filter(|l| !l.starts_with("List of devices") && !l.starts_with('*') && !l.trim().is_empty())
        .filter_map(|l| {
            let mut it = l.split_whitespace();
            let serial = it.next()?.to_string();
            let state = it.next()?.to_string();
            let rest: Vec<&str> = it.collect();
            Some(AdbDev {
                ready: state == "device",
                usb: rest.iter().any(|t| t.starts_with("usb:")),
                model: rest
                    .iter()
                    .find_map(|t| t.strip_prefix("model:"))
                    .map(|m| m.replace('_', " "))
                    .unwrap_or_default(),
                serial,
                state,
            })
        })
        .collect()
}

fn drives_of(json: &str) -> Vec<Drive> {
    let Ok(v) = serde_json::from_str::<serde_json::Value>(json) else { return Vec::new() };
    fn truthy(v: Option<&serde_json::Value>) -> bool {
        match v {
            Some(serde_json::Value::Bool(b)) => *b,
            Some(serde_json::Value::String(s)) => s == "1",
            Some(serde_json::Value::Number(n)) => n.as_u64() == Some(1),
            _ => false,
        }
    }
    let text = |v: &serde_json::Value, k: &str| v.get(k).and_then(|x| x.as_str()).map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
    let size = |v: &serde_json::Value| v.get("size").and_then(|s| s.as_u64().or_else(|| s.as_str()?.parse().ok())).unwrap_or(0);
    let mut out = Vec::new();
    // Nested (each disk's partitions in "children"), as --tree prints it;
    // an older lsblk prints them flat, each partition after its disk.
    let mut flat_disk: Option<(bool, String)> = None;
    for disk in v.get("blockdevices").and_then(|d| d.as_array()).into_iter().flatten() {
        let removable = truthy(disk.get("rm")) || truthy(disk.get("hotplug")) || text(disk, "tran").as_deref() == Some("usb");
        let model = [text(disk, "vendor"), text(disk, "model")].into_iter().flatten().collect::<Vec<_>>().join(" ");
        let (parts, model): (Vec<&serde_json::Value>, String) = match text(disk, "type").as_deref() {
            Some("disk") => {
                let kids = disk.get("children").and_then(|c| c.as_array()).filter(|k| !k.is_empty());
                flat_disk = Some((removable, model.clone()));
                if !removable {
                    continue;
                }
                match kids {
                    Some(kids) => (kids.iter().collect(), model),
                    None => (vec![disk], model),
                }
            }
            Some("part") => match &flat_disk {
                Some((true, m)) => (vec![disk], m.clone()),
                _ if removable => (vec![disk], model),
                _ => continue,
            },
            _ => continue,
        };
        for p in parts {
            let Some(fstype) = text(p, "fstype") else { continue };
            if matches!(fstype.as_str(), "crypto_LUKS" | "swap" | "LVM2_member") {
                continue;
            }
            let mount = p
                .get("mountpoints")
                .and_then(|m| m.as_array())
                .and_then(|a| a.iter().find_map(|x| x.as_str()))
                .map(PathBuf::from);
            // The small EFI partition a Mac puts on a drive is nothing to open.
            if fstype == "vfat" && text(p, "label").as_deref() == Some("EFI") && size(p) < 1 << 30 {
                continue;
            }
            out.push(Drive {
                dev: text(p, "path").unwrap_or_default(),
                label: text(p, "label"),
                uuid: text(p, "uuid"),
                partuuid: text(p, "partuuid"),
                size: size(p),
                fstype,
                mount,
                model: model.clone(),
            });
        }
    }
    out
}

fn unescape_mount(s: &str) -> PathBuf {
    PathBuf::from(crate::mounts::unescape(s))
}

/// What the script printed.
pub fn parse(text: &str) -> Listing {
    let mut l = Listing::default();
    let mut section = "";
    let mut lsblk = String::new();
    let mut adb = String::new();
    for line in text.lines() {
        if let Some(s) = line.strip_prefix('@') {
            section = match s {
                "android" | "lsblk" | "fstab" | "autofs" | "usb" | "adb" | "adbnames" | "fuse" | "end" => s,
                _ => section,
            };
            if section == "android" {
                l.android = true;
            }
            continue;
        }
        let f: Vec<&str> = line.split('\t').collect();
        match section {
            "lsblk" => {
                lsblk.push_str(line);
                lsblk.push('\n');
            }
            "adb" => {
                adb.push_str(line);
                adb.push('\n');
            }
            "usb" if f.first() == Some(&"dev") && f.len() >= 8 => l.usb.push(UsbDev {
                id: f[1].to_string(),
                bus: f[2].trim().parse().unwrap_or(0),
                dev: f[3].trim().parse().unwrap_or(0),
                serial: f[4].trim().to_string(),
                maker: f[5].trim().to_string(),
                product: f[6].trim().to_string(),
                class: u8::from_str_radix(f[7].trim(), 16).unwrap_or(0),
                ifaces: Vec::new(),
            }),
            "usb" if f.first() == Some(&"if") && f.len() >= 5 => {
                let hex = |s: &str| u8::from_str_radix(s.trim(), 16).unwrap_or(0);
                if let Some(d) = l.usb.iter_mut().find(|d| d.id == f[1]) {
                    d.ifaces.push((hex(f[2]), hex(f[3]), hex(f[4]), f.get(5).map(|s| s.trim().to_string()).unwrap_or_default()));
                }
            }
            "adbnames" if f.first() == Some(&"name") && f.len() >= 4 => {
                let clean = |s: &str| {
                    let s = s.trim();
                    if s == "null" { String::new() } else { s.to_string() }
                };
                l.names.insert(f[1].to_string(), (clean(f[2]), clean(f[3])));
            }
            "fstab" => {
                if let Some((what, at)) = line.split_once(' ') {
                    l.fstab.push((crate::mounts::unescape(what), PathBuf::from(crate::mounts::unescape(at))));
                }
            }
            "autofs" if !line.trim().is_empty() => l.autofs.push(PathBuf::from(crate::mounts::unescape(line.trim()))),
            "fuse" => {
                let w: Vec<&str> = line.split(' ').collect();
                if w.len() > 2 {
                    l.fuse.push((w[2].to_string(), unescape_mount(w[1])));
                }
            }
            // The same volume may come from /storage and from a link.
            "android" if f.first() == Some(&"vol") && f.len() >= 2 && !l.volumes.iter().any(|(n, _)| n == f[1]) => {
                l.volumes.push((f[1].to_string(), f.get(2).map(|s| s.trim().to_string()).unwrap_or_default()));
            }
            _ => {}
        }
    }
    l.drives = drives_of(&lsblk);
    l.adb = parse_adb(&adb);
    l
}

// ------------------------------------------------------------- the rows

#[derive(Clone, Debug, PartialEq)]
pub enum DevKind {
    /// A USB drive (one of its partitions).
    Drive { dev: String },
    /// A phone with USB debugging, opened with adbfs; or, when it is one of
    /// the machines, as that machine through the cable.
    Adb { serial: String, machine: Option<usize> },
    /// A phone or camera in file transfer mode, opened with jmtpfs.
    Mtp { bus: u32, dev: u32 },
    /// One of a phone's volumes, in its /storage.
    Volume,
    /// A mount of this machine that is no USB device.
    Mount,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Device {
    pub machine: usize,
    pub kind: DevKind,
    pub name: String,
    pub detail: String,
    /// Where it is mounted, on its machine.
    pub path: Option<PathBuf>,
    pub size: Option<u64>,
    /// How much is free, once it is known (asked for this machine's mounts).
    pub free: Option<u64>,
    /// Why it cannot be opened yet.
    pub problem: Option<String>,
}

/// The folder a phone on adb is mounted in, below devices/.
pub fn adb_mount_name(serial: &str) -> String {
    mount_name(&DevKind::Adb { serial: serial.to_string(), machine: None }).unwrap_or_default()
}

/// Where the picker mounts a phone on a machine ("adb-<serial>"), below
/// that machine's runtime folder.
fn mount_name(kind: &DevKind) -> Option<String> {
    let clean = |s: &str| s.chars().map(|c| if c.is_ascii_alphanumeric() || c == '-' { c } else { '_' }).collect::<String>();
    match kind {
        DevKind::Adb { serial, .. } => Some(format!("adb-{}", clean(serial))),
        DevKind::Mtp { bus, dev } => Some(format!("mtp-{bus}-{dev}")),
        _ => None,
    }
}

/// The rows for one machine's listing. `machines` names the phones that are
/// machines themselves.
pub fn rows(machine: usize, l: &Listing, machines: &[Machine]) -> Vec<Device> {
    let mut out = Vec::new();
    if l.android {
        for (name, src) in &l.volumes {
            // vold names a volume's device by its major number: 179 is the
            // SD card slot, 8 a USB drive.
            let what = if src.contains("public:179") {
                "SD card"
            } else if src.contains("public:8,") {
                "USB drive"
            } else {
                "SD card or USB stick"
            };
            out.push(Device {
                machine,
                kind: DevKind::Volume,
                name: name.clone(),
                detail: what.to_string(),
                path: Some(Path::new("/storage").join(name)),
                size: None,
                free: None,
                problem: None,
            });
        }
        return out;
    }
    for d in &l.drives {
        let name = d.label.clone().unwrap_or_else(|| if d.model.is_empty() { d.dev.clone() } else { d.model.clone() });
        // Named in fstab: its own folder mounts it (on first use, when it
        // is an automount); udisks would mount it a second time elsewhere.
        let fstab = if d.mount.is_none() { d.in_fstab(&l.fstab) } else { None };
        let how = match fstab {
            Some(at) if l.autofs.contains(at) => " · mounts when opened",
            Some(_) => " · in fstab",
            None => "",
        };
        out.push(Device {
            machine,
            kind: DevKind::Drive { dev: d.dev.clone() },
            name,
            detail: format!("USB drive · {}{how}", d.fstype),
            path: d.mount.clone().or_else(|| fstab.cloned()),
            size: Some(d.size),
            free: None,
            problem: None,
        });
    }
    // Phones on adb: each once, the cable before the network.
    let real = |a: &AdbDev| l.names.get(&a.serial).map(|(_, r)| r.clone()).filter(|r| !r.is_empty()).unwrap_or_else(|| a.serial.clone());
    let mut kept: Vec<&AdbDev> = Vec::new();
    for a in &l.adb {
        match kept.iter().position(|k| real(k) == real(a)) {
            Some(i) if a.usb && !kept[i].usb => kept[i] = a,
            Some(_) => {}
            None => kept.push(a),
        }
    }
    let mut adb_usb_serials: Vec<String> = Vec::new();
    for a in kept {
        let name = l.names.get(&a.serial).map(|(n, _)| n.clone()).filter(|n| !n.is_empty());
        let as_machine = name
            .as_deref()
            .and_then(|n| machines.iter().position(|m| m.android && !m.local && m.name.eq_ignore_ascii_case(n)));
        // One of your phones over the network is reached as its machine
        // (adb over the network, else SSH): no row for that.
        if as_machine.is_some() && !a.usb {
            continue;
        }
        if a.ready && a.usb {
            adb_usb_serials.push(real(a));
            adb_usb_serials.push(a.serial.clone());
        }
        let shown = name.clone().or_else(|| (!a.model.is_empty()).then(|| a.model.clone())).unwrap_or_else(|| a.serial.clone());
        let how = if a.usb { "USB" } else { "network" };
        let problem = match a.state.as_str() {
            "device" => None,
            "unauthorized" => Some("allow USB debugging on the phone".to_string()),
            "offline" => Some("offline: unplug it and plug it in again".to_string()),
            s => Some(format!("adb says {s}")),
        };
        let kind = DevKind::Adb { serial: a.serial.clone(), machine: as_machine };
        let mounted = mount_name(&kind);
        out.push(Device {
            machine,
            path: l
                .fuse
                .iter()
                .find(|(t, p)| t.ends_with("adbfs") && p.file_name().map(|f| f.to_string_lossy().into_owned()) == mounted)
                .map(|(_, p)| p.clone()),
            kind,
            detail: match as_machine {
                Some(i) => format!("phone · adb over {how} · opens as {}", machines[i].name),
                None => format!("phone · adb over {how}"),
            },
            name: shown,
            size: None,
            free: None,
            problem,
        });
    }
    // File transfer (MTP), unless adb opens the same phone already.
    for u in l.usb.iter().filter(|u| u.mtp()) {
        if u.adb() && !u.serial.is_empty() && adb_usb_serials.contains(&u.serial) {
            continue;
        }
        let name = [u.maker.as_str(), u.product.as_str()].iter().filter(|s| !s.is_empty()).copied().collect::<Vec<_>>().join(" ");
        let kind = DevKind::Mtp { bus: u.bus, dev: u.dev };
        let mounted = mount_name(&kind);
        out.push(Device {
            machine,
            path: l
                .fuse
                .iter()
                .find(|(t, p)| t.ends_with("jmtpfs") && p.file_name().map(|f| f.to_string_lossy().into_owned()) == mounted)
                .map(|(_, p)| p.clone()),
            kind,
            name: if name.is_empty() { format!("USB device {}", u.id) } else { name },
            detail: "phone · file transfer (MTP)".into(),
            size: None,
            free: None,
            problem: None,
        });
    }
    out
}

/// This machine's other mounts (alt+p's last group): its disks, cloud and
/// network drives; not the USB drives listed already, not the picker's own.
pub fn local_mounts(machine: usize, drives: &[Device]) -> Vec<Device> {
    let own = crate::machines::mount_dir();
    let usb: Vec<PathBuf> = drives.iter().filter_map(|d| d.path.clone()).collect();
    crate::mounts::list()
        .into_iter()
        .filter(|m| m.point.as_ref().is_some_and(|p| !p.starts_with(&own) && !usb.contains(p)))
        .map(|m| Device {
            machine,
            kind: DevKind::Mount,
            name: m.label.clone().unwrap_or_else(|| m.source.rsplit('/').next().unwrap_or(&m.source).to_string()),
            detail: m.fstype.clone(),
            path: m.point.clone(),
            size: None,
            free: None,
            problem: None,
        })
        .collect()
}

// ------------------------------------------------------------- running there

/// Runs a shell script here or on `m` (over SSH), giving up after `limit`.
/// Its output goes through files, not pipes: a mount it starts keeps
/// whatever it was given open.
pub fn run_on(m: &Machine, route: &Route, script: &str, limit: Duration) -> Result<String, String> {
    let dir = crate::machines::mount_dir();
    let _ = std::fs::create_dir_all(&dir);
    let tag = format!("{}-{}-{}", std::process::id(), crate::util::now_secs(), NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed));
    let (out_path, err_path) = (dir.join(format!(".run-{tag}.out")), dir.join(format!(".run-{tag}.err")));
    let (out, err) = (std::fs::File::create(&out_path).map_err(|e| e.to_string())?, std::fs::File::create(&err_path).map_err(|e| e.to_string())?);
    let mut cmd = if m.local {
        let mut c = Command::new("sh");
        c.arg("-c").arg(script);
        c
    } else {
        // ssh, or adb shell for a phone reached through adb.
        let run = route.runner(m);
        let mut c = Command::new(&run[0]);
        c.args(&run[1..]).arg(format!("sh -c {}", sh_quote(script)));
        c
    };
    cmd.stdin(Stdio::null()).stdout(Stdio::from(out)).stderr(Stdio::from(err));
    let result = (|| {
        let mut child = cmd.spawn().map_err(|e| e.to_string())?;
        let start = Instant::now();
        loop {
            match child.try_wait() {
                Ok(Some(s)) => return Ok(s.success()),
                Ok(None) if start.elapsed() < limit => std::thread::sleep(Duration::from_millis(40)),
                _ => {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err(format!("{} took too long to answer", m.name));
                }
            }
        }
    })();
    let stdout = std::fs::read_to_string(&out_path).unwrap_or_default();
    let stderr = std::fs::read_to_string(&err_path).unwrap_or_default();
    let _ = std::fs::remove_file(&out_path);
    let _ = std::fs::remove_file(&err_path);
    match result? {
        true => Ok(stdout),
        false => Err(stderr
            .lines()
            .map(str::trim)
            .rfind(|l| !l.is_empty())
            .map(String::from)
            .unwrap_or_else(|| format!("it failed on {}", m.name))),
    }
}

static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);

/// What is plugged into `m`.
pub fn list(m: &Machine, route: &Route) -> Result<Listing, String> {
    run_on(m, route, SCRIPT, Duration::from_secs(20)).map(|t| parse(&t))
}

/// The folder a phone's mount is in, on its machine.
fn device_dir(name: &str) -> String {
    format!("\"${{XDG_RUNTIME_DIR:-/tmp}}/matrix-path-picker/devices/{name}\"")
}

/// Mounts `d` where it is plugged in; where it went, on that machine.
pub fn mount(m: &Machine, route: &Route, d: &Device) -> Result<PathBuf, String> {
    let script = match &d.kind {
        DevKind::Drive { dev } => format!("udisksctl mount --no-user-interaction -b {}", sh_quote(dev)),
        k @ (DevKind::Adb { .. } | DevKind::Mtp { .. }) => {
            let name = mount_name(k).unwrap_or_default();
            let (tool, run) = match k {
                // Named "adb:<serial>": a copy there finds the phone by it
                // and goes with adb's own transfer (adb.rs).
                DevKind::Adb { serial, .. } => (
                    "adbfs",
                    format!("ANDROID_SERIAL={} adbfs -o {} \"$d\"", sh_quote(serial), sh_quote(&format!("fsname=adb:{serial},subtype=adbfs"))),
                ),
                DevKind::Mtp { bus, dev } => ("jmtpfs", format!("jmtpfs -device={bus},{dev} \"$d\"")),
                _ => unreachable!(),
            };
            // Mounted already (by an earlier picker), or now; then where to
            // open it: a phone's shared storage when it shows.
            format!(
                "d={dir}\n\
                 if ! grep -q \" $d \" /proc/self/mounts; then\n\
                   command -v {tool} >/dev/null 2>&1 || {{ echo '{tool} is not installed on {host}' >&2; exit 3; }}\n\
                   mkdir -p \"$d\" && {run} || exit 1\n\
                 fi\n\
                 if [ -d \"$d/storage/emulated/0\" ]; then printf '%s\\n' \"$d/storage/emulated/0\"; else printf '%s\\n' \"$d\"; fi",
                dir = device_dir(&name),
                host = m.name,
            )
        }
        _ => return d.path.clone().ok_or_else(|| "not mounted".to_string()),
    };
    let out = run_on(m, route, &script, Duration::from_secs(45))?;
    match &d.kind {
        // "Mounted /dev/sdb1 at /run/media/sam/STICK" (older: a full stop after it).
        DevKind::Drive { .. } => out
            .split_once(" at ")
            .map(|(_, p)| PathBuf::from(p.trim().trim_end_matches('.')))
            .ok_or_else(|| if out.trim().is_empty() { "udisks could not mount it".into() } else { out.trim().to_string() }),
        _ => out.lines().rfind(|l| l.starts_with('/')).map(|l| PathBuf::from(l.trim())).ok_or_else(|| "it would not mount".to_string()),
    }
}

/// Unmounts `d` where it is plugged in.
pub fn unmount(m: &Machine, route: &Route, d: &Device) -> Result<(), String> {
    let script = match (&d.kind, &d.path) {
        (DevKind::Drive { dev }, _) => format!("udisksctl unmount --no-user-interaction -b {}", sh_quote(dev)),
        (DevKind::Adb { .. } | DevKind::Mtp { .. }, Some(p)) => {
            let p = sh_quote(&p.display().to_string());
            format!("fusermount -u -z {p} 2>/dev/null || fusermount3 -u -z {p}")
        }
        _ => return Err("nothing to unmount".into()),
    };
    run_on(m, route, &script, Duration::from_secs(30)).map(|_| ())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::{Config, MachineConfig};

    const OUT: &str = "@lsblk
{\"blockdevices\": [
  {\"path\":\"/dev/nvme0n1\",\"label\":null,\"size\":512110190592,\"fstype\":null,\"mountpoints\":[null],\"rm\":false,\"hotplug\":false,\"tran\":\"nvme\",\"type\":\"disk\",\"model\":\"Samsung SSD\",\"vendor\":null,\"serial\":\"X\",
   \"children\":[{\"path\":\"/dev/nvme0n1p2\",\"label\":null,\"size\":500000000000,\"fstype\":\"ext4\",\"mountpoints\":[\"/\"],\"rm\":false,\"hotplug\":false,\"tran\":null,\"type\":\"part\",\"model\":null,\"vendor\":null,\"serial\":null}]},
  {\"path\":\"/dev/sda\",\"label\":null,\"size\":32000000000,\"fstype\":null,\"mountpoints\":[null],\"rm\":true,\"hotplug\":true,\"tran\":\"usb\",\"type\":\"disk\",\"model\":\"Ultra\",\"vendor\":\"SanDisk \",\"serial\":\"S1\",
   \"children\":[{\"path\":\"/dev/sda1\",\"label\":\"STICK\",\"size\":31999000000,\"fstype\":\"exfat\",\"mountpoints\":[\"/run/media/sam/STICK\"],\"rm\":true,\"hotplug\":true,\"tran\":null,\"type\":\"part\",\"model\":null,\"vendor\":null,\"serial\":null},
                {\"path\":\"/dev/sda2\",\"label\":null,\"size\":1000000,\"fstype\":\"swap\",\"mountpoints\":[null],\"rm\":true,\"hotplug\":true,\"tran\":null,\"type\":\"part\",\"model\":null,\"vendor\":null,\"serial\":null}]}
]}
@usb
dev\t1-2\t1\t5\tPHONE1\tXiaomi\tPOCO X3 NFC\t00
if\t1-2\tff\t42\t01\tADB Interface
if\t1-2\t06\t01\t01\tMTP
dev\t1-3\t1\t6\tCAM9\tCanon\tEOS\t00
if\t1-3\t06\t01\t01\t
dev\tusb1\t1\t1\t0000:00:14.0\tLinux\txHCI Host Controller\t09
@adb
List of devices attached
PHONE1                 device usb:1-2 product:surya model:POCO_X3_NFC device:surya transport_id:1
100.1.1.3:5555         device product:surya model:POCO_X3_NFC device:surya transport_id:2
OTHER                  unauthorized usb:1-4 transport_id:3
@adbnames
name\tPHONE1\tlogos\tPHONE1
name\t100.1.1.3:5555\tlogos\tPHONE1
@fuse
jmtpfs /run/user/1000/matrix-path-picker/devices/mtp-1-6 fuse.jmtpfs rw 0 0
@end
";

    fn machines() -> Vec<Machine> {
        let m = |name: &str, android: bool| MachineConfig { name: name.into(), user: "u".into(), address: "100.1.1.1".into(), port: 2422, home: "/home/u".into(), android, ..Default::default() };
        crate::machines::load(&Config { machines: vec![m("here", false), m("logos", true)], this_machine: "here".into(), ..Config::default() })
    }

    #[test]
    fn reads_the_script() {
        let l = parse(OUT);
        assert!(!l.android);
        assert_eq!(l.drives.len(), 1, "the system disk and swap are left out");
        assert_eq!(l.drives[0].dev, "/dev/sda1");
        assert_eq!(l.drives[0].label.as_deref(), Some("STICK"));
        assert_eq!(l.drives[0].model, "SanDisk Ultra");
        assert_eq!(l.drives[0].mount, Some(PathBuf::from("/run/media/sam/STICK")));
        assert_eq!(l.usb.len(), 3);
        assert!(l.usb[0].adb() && l.usb[0].mtp());
        assert!(l.usb[1].mtp() && !l.usb[1].adb());
        assert_eq!(l.adb.len(), 3);
        assert!(l.adb[0].usb && l.adb[0].ready);
        assert!(!l.adb[1].usb);
        assert_eq!(l.adb[0].model, "POCO X3 NFC");
        assert_eq!(l.names.get("100.1.1.3:5555").map(|n| n.1.as_str()), Some("PHONE1"));
    }

    #[test]
    fn each_device_once_the_fastest_way() {
        let list = machines();
        let rows = rows(0, &parse(OUT), &list);
        let names: Vec<(&str, &DevKind)> = rows.iter().map(|d| (d.name.as_str(), &d.kind)).collect();
        // The stick; the phone once (the cable, as the logos machine: not
        // again over the network, not as MTP); the unauthorized phone; the
        // camera over MTP. The hub is no device to open.
        assert_eq!(rows.len(), 4, "{names:?}");
        assert_eq!(rows[0].name, "STICK");
        assert_eq!(rows[1].kind, DevKind::Adb { serial: "PHONE1".into(), machine: Some(1) });
        assert!(rows[1].detail.contains("opens as logos"));
        assert_eq!(rows[2].problem.as_deref(), Some("allow USB debugging on the phone"));
        assert_eq!(rows[3].kind, DevKind::Mtp { bus: 1, dev: 6 });
        assert_eq!(rows[3].path, Some(PathBuf::from("/run/user/1000/matrix-path-picker/devices/mtp-1-6")));
    }

    #[test]
    fn flat_lsblk_too() {
        // What mjolnir's lsblk printed without --tree: each partition after
        // its disk, none nested.
        let json = r#"{"blockdevices": [
          {"path":"/dev/sdb","label":null,"size":1000204885504,"fstype":null,"mountpoints":[],"rm":false,"hotplug":true,"tran":"usb","type":"disk","model":"Expansion","vendor":"Seagate ","serial":"NAAT92Q0"},
          {"path":"/dev/sdb2","label":"Untitled 2","size":999993376768,"fstype":"exfat","mountpoints":[],"rm":false,"hotplug":true,"tran":null,"type":"part","model":null,"vendor":null,"serial":null},
          {"path":"/dev/nvme0n1","label":null,"size":512,"fstype":null,"mountpoints":[],"rm":false,"hotplug":false,"tran":"nvme","type":"disk","model":"SSD","vendor":null,"serial":null},
          {"path":"/dev/nvme0n1p1","label":null,"size":511,"fstype":"btrfs","mountpoints":["/"],"rm":false,"hotplug":false,"tran":null,"type":"part","model":null,"vendor":null,"serial":null}
        ]}"#;
        let d = drives_of(json);
        assert_eq!(d.len(), 1);
        assert_eq!(d[0].dev, "/dev/sdb2");
        assert_eq!(d[0].model, "Seagate Expansion");
        assert_eq!(d[0].mount, None);
    }

    #[test]
    fn a_drive_in_fstab_opens_at_its_folder() {
        let out = "@lsblk\n{\"blockdevices\": [{\"name\":\"sdb\",\"path\":\"/dev/sdb\",\"size\":1000,\"fstype\":null,\"mountpoints\":[null],\"rm\":false,\"hotplug\":true,\"tran\":\"usb\",\"type\":\"disk\",\"model\":\"Expansion\",\"vendor\":\"Seagate\",
          \"children\":[{\"name\":\"sdb1\",\"path\":\"/dev/sdb1\",\"label\":\"EFI\",\"uuid\":\"67E3-17ED\",\"size\":209715200,\"fstype\":\"vfat\",\"mountpoints\":[null],\"type\":\"part\"},
                       {\"name\":\"sdb2\",\"path\":\"/dev/sdb2\",\"label\":\"Untitled 2\",\"uuid\":\"691C-8A30\",\"size\":999,\"fstype\":\"exfat\",\"mountpoints\":[null],\"type\":\"part\"}]}]}
@fstab
/dev/disk/by-uuid/87B3-1EE7 /boot
/dev/disk/by-uuid/691C-8A30 /mnt/local-storage
@autofs
/mnt/local-storage
@end
";
        let rows = rows(0, &parse(out), &machines());
        assert_eq!(rows.len(), 1, "the EFI partition is left out");
        assert_eq!(rows[0].name, "Untitled 2");
        assert_eq!(rows[0].path, Some(PathBuf::from("/mnt/local-storage")));
        assert!(rows[0].detail.ends_with("mounts when opened"));
    }

    #[test]
    fn a_phone_lists_its_volumes() {
        let l = parse("@android\nvol\tABCD-1234\t/dev/block/vold/public:179,65\nvol\t1234-ABCD\t/dev/block/vold/public:8,1\nvol\tABCD-1234\t\n@end\n");
        let rows = rows(1, &l, &machines());
        assert_eq!(rows.len(), 2, "the same volume twice is listed once");
        assert_eq!(rows[0].detail, "SD card");
        assert_eq!(rows[0].path, Some(PathBuf::from("/storage/ABCD-1234")));
        assert_eq!(rows[1].detail, "USB drive");
    }

    #[test]
    fn network_adb_alone_is_listed() {
        let l = parse("@adb\nList of devices attached\n192.168.1.9:5555 device product:x model:Pixel_7 device:y\n@end\n");
        let rows = rows(0, &l, &machines());
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].name, "Pixel 7");
        assert!(rows[0].detail.contains("network"));
    }

    #[test]
    fn script_is_plain_sh() {
        // Quoted for `ssh host -- sh -c '…'`, it must come back whole.
        let q = sh_quote(SCRIPT);
        assert!(q.starts_with('\'') && q.ends_with('\''));
    }
}
