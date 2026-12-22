// scheme — the Sync tab's picture of where everything goes.
//
// Every disk is a box: each machine's home, a phone's storage and its SD
// card, each drive (/mnt/local-storage) and cloud drive (/mnt/cloud-mega)
// on the machine it hangs from. In a box, the folders at its top: the ones
// pairs, backups and Syncthing use, and (where the machine said) the rest,
// dimmer. Folders deeper down show as their top folder ("Pictures" for
// ~/Storage/Pictures/Camera), under their group ("Storage/") when a group
// holds several.
//
// Between the folders, an arrow for each:
//   green   a sync pair (rsync), from its source to its target
//   blue    a Syncthing folder two machines share, both ways
//   orange  a borg backup, from its folder to its repository
// Each arrow runs in a lane of its own, the lanes a few cells apart, when
// the width holds them; when it does not, the arrows of one kind between the
// same two boxes run together, one lane, with a branch to each folder (a
// comb, as a brace on paper). An arrow moves while it runs; its head is red
// when its last run failed.
//
// The machines are a row, the drives a row under them, each under its
// machine. Arrows go through the gaps between the boxes, along the top of
// the picture when they have to pass a box, and through the space between
// the rows to a drive. A gap's lanes are in the order that crosses least,
// and the arrows over the top nest. Width left over widens the boxes whose
// names were cut.

use std::collections::{HashMap, HashSet};

use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use serde_json::Value;

use crate::state::{Role, State};
use crate::ui::theme::{self, t};
use crate::util::{self, field};

#[derive(Clone, Copy, PartialEq, Eq, Debug, Hash, PartialOrd, Ord)]
pub enum Kind {
    Rsync,
    Syncthing,
    Backup,
}

impl Kind {
    pub fn color(self) -> Color {
        match self {
            Kind::Rsync => t().ok,
            Kind::Syncthing => t().accent,
            Kind::Backup => t().warn,
        }
    }

    pub fn word(self) -> &'static str {
        match self {
            Kind::Rsync => "sync pair",
            Kind::Syncthing => "Syncthing",
            Kind::Backup => "backup",
        }
    }
}

/// A folder row in a box.
#[derive(Clone, Debug)]
pub struct Row {
    /// Its path under the box's base: "Downloads", "Storage/Pictures".
    pub key: String,
    pub label: String,
    /// A group's own row ("Storage/"), with its folders under it.
    pub header: bool,
    pub indent: bool,
    pub linked: bool,
}

/// A disk.
#[derive(Clone, Debug)]
pub struct DiskBox {
    pub host: usize,
    pub title: String,
    /// What it is and how full: "home 87%", "SD card 67%", "not mounted".
    pub note: String,
    pub base: String,
    /// 0: a machine's own disks, 1: drives hanging from one.
    pub row: usize,
    pub rows: Vec<Row>,
    pub online: bool,
}

/// One pair, backup or shared Syncthing folder.
#[derive(Clone, Debug)]
pub struct Link {
    pub kind: Kind,
    pub name: String,
    /// (box, row key) at each end.
    pub from: (usize, String),
    pub to: (usize, String),
    /// Both ways (Syncthing).
    pub both: bool,
    pub running: bool,
    pub failed: bool,
    pub last: Option<f64>,
    /// The machine that runs it (a pair's, a backup's).
    pub runner: Option<usize>,
    /// Where each end is, in full: "logos:/storage/ABCD-1234/Download".
    pub from_place: String,
    pub to_place: String,
}

pub struct Scheme {
    pub boxes: Vec<DiskBox>,
    pub links: Vec<Link>,
}

// --- what goes where ------------------------------------------------------------------

/// "/storage/ABCD-1234/Download" on a phone -> its SD card's box; a home's
/// path -> the home; "/mnt/local-storage/Logs" -> that drive.
#[derive(Clone, PartialEq, Eq, Hash, Debug)]
struct BoxKey {
    host: usize,
    base: String,
}

fn place_of(st: &State, host: usize, path: &str) -> (BoxKey, &'static str, String) {
    let h = &st.hosts[host];
    let name = h.dev.name.clone();
    if h.android() {
        let p = path.replacen("/sdcard", "/storage/emulated/0", 1);
        if p.starts_with("/storage/emulated") {
            return (BoxKey { host, base: "/storage/emulated/0".into() }, "phone", name);
        }
        if let Some(rest) = p.strip_prefix("/storage/") {
            let id = rest.split('/').next().unwrap_or("");
            return (BoxKey { host, base: format!("/storage/{id}") }, "sd", format!("{name} · SD"));
        }
        return (BoxKey { host, base: "/storage/emulated/0".into() }, "phone", name);
    }
    if let Some(rest) = path.strip_prefix("/mnt/") {
        let d = rest.split('/').next().unwrap_or("");
        if !d.is_empty() && !d.starts_with("ssh-") {
            let cloud = d.starts_with("cloud-");
            return (BoxKey { host, base: format!("/mnt/{d}") }, if cloud { "cloud" } else { "drive" }, d.strip_prefix("cloud-").unwrap_or(d).to_string());
        }
    }
    let media = format!("/run/media/{}/", h.dev.user);
    if let Some(rest) = path.strip_prefix(&media) {
        let d = rest.split('/').next().unwrap_or("");
        return (BoxKey { host, base: format!("{media}{d}") }, "drive", d.to_string());
    }
    (BoxKey { host, base: h.home() }, "home", name)
}

/// A pair's end: {"host": "logos", "path": …} (no host: the machine that
/// runs it); a backup's: a path there, or "user@host:path".
fn end_of(st: &State, v: &Value, runner: usize) -> Option<(usize, String)> {
    if v.is_object() {
        let h = field(v, "host");
        let host = if h.is_empty() { runner } else { st.fleet.by_name(&h)? };
        return Some((host, field(v, "path")));
    }
    let s = v.as_str()?;
    if s.is_empty() {
        return None;
    }
    let s = s.trim_start_matches("ssh://");
    if !s.starts_with('/') && !s.starts_with('~') {
        if let Some((left, rest)) = s.split_once([':', '/']) {
            let host = left.rsplit('@').next().unwrap_or(left);
            if let Some(i) = st.fleet.by_ip(host).or_else(|| st.fleet.by_name(host.split('.').next().unwrap_or(host))) {
                let path = rest.trim_start_matches(|c: char| c.is_ascii_digit());
                return Some((i, if path.starts_with('/') { path.to_string() } else { format!("/{path}") }));
            }
        }
    }
    Some((runner, s.to_string()))
}

/// A path under a box's base, as the box's row key: its first folder, or
/// a group's folder under it, or for a hidden folder (.local/share/matrix)
/// the whole of it.
fn row_key(rel: &str, groups: &HashSet<String>) -> String {
    // Outside the box's base: the whole path.
    if rel.starts_with('/') {
        return rel.to_string();
    }
    let comps: Vec<&str> = rel.split('/').filter(|c| !c.is_empty()).collect();
    match comps.as_slice() {
        [] => String::new(),
        [first, ..] if first.starts_with('.') => comps.join("/"),
        [first, second, ..] if groups.contains(*first) => format!("{first}/{second}"),
        [first, ..] => first.to_string(),
    }
}

fn rel_of(path: &str, base: &str) -> String {
    match path.strip_prefix(base) {
        Some(r) if r.is_empty() || r.starts_with('/') => r.trim_start_matches('/').trim_end_matches('/').to_string(),
        // Outside its base (a home box keeps a machine's other paths too).
        _ => path.trim_end_matches('/').to_string(),
    }
}

/// Every disk, every folder, every arrow, as the machines report them now.
pub fn build(st: &State) -> Scheme {
    let mut boxes: Vec<DiskBox> = Vec::new();
    let mut index: HashMap<BoxKey, usize> = HashMap::new();
    let mut get = |boxes: &mut Vec<DiskBox>, key: BoxKey, kind: &'static str, title: String| -> usize {
        *index.entry(key.clone()).or_insert_with(|| {
            let h = &st.hosts[key.host];
            boxes.push(DiskBox {
                host: key.host,
                title,
                note: kind.to_string(),
                base: key.base.clone(),
                row: if matches!(kind, "drive" | "cloud") { 1 } else { 0 },
                rows: Vec::new(),
                online: h.online(),
            });
            boxes.len() - 1
        })
    };

    // Each machine's own disk first, so every machine has its box.
    for (i, h) in st.hosts.iter().enumerate() {
        if h.android() {
            get(&mut boxes, BoxKey { host: i, base: "/storage/emulated/0".into() }, "phone", h.dev.name.clone());
        } else {
            get(&mut boxes, BoxKey { host: i, base: h.home() }, "home", h.dev.name.clone());
        }
    }
    // The disks each machine said it has.
    for (i, h) in st.hosts.iter().enumerate() {
        for p in h.places.iter().flat_map(|p| p.items.iter()) {
            let (key, kind, title) = place_of(st, i, &p.path);
            let k = get(&mut boxes, key, kind, title);
            let used = if p.total > 0 { format!(" {:.0}%", p.used as f64 / p.total as f64 * 100.0) } else { String::new() };
            boxes[k].note = if p.mounted { format!("{}{used}", p.label) } else { format!("{} · not mounted", p.label) };
        }
    }

    // The arrows, with each end as (host, path).
    struct Raw {
        kind: Kind,
        name: String,
        from: (usize, String),
        to: (usize, String),
        both: bool,
        running: bool,
        failed: bool,
        last: Option<f64>,
        runner: Option<usize>,
    }
    let mut raws: Vec<Raw> = Vec::new();
    // Each pair's and backup's newest outcome.
    let mut outcome: HashMap<&str, (f64, Role)> = HashMap::new();
    for e in st.events.iter().rev() {
        if e.kind == "sync-backup" && e.status != "started" && !e.name.is_empty() {
            outcome.entry(e.name.as_str()).or_insert((e.epoch, e.role()));
        }
    }
    if let Some(cfg) = st.sync_config().and_then(|c| c.as_object()) {
        for (host, v) in cfg {
            let Some(runner) = st.fleet.by_name(host) else { continue };
            for (list, kind) in [("pairs", Kind::Rsync), ("backups", Kind::Backup)] {
                for p in v.get(list).and_then(|a| a.as_array()).cloned().unwrap_or_default() {
                    let name = field(&p, "name");
                    let (src, dst) = match kind {
                        Kind::Backup => (p.get("source").cloned().unwrap_or(Value::Null), p.get("repository").cloned().unwrap_or(Value::Null)),
                        _ => (p.get("source").cloned().unwrap_or(Value::Null), p.get("target").cloned().unwrap_or(Value::Null)),
                    };
                    let (Some(from), Some(to)) = (end_of(st, &src, runner), end_of(st, &dst, runner)) else { continue };
                    let unit = format!("matrix-sync-backup-manager-{}-{name}.service", if kind == Kind::Backup { "backup" } else { "sync" });
                    let running = st.hosts[runner].units.units.iter().any(|u| u.unit == unit && u.active == "activating");
                    let (last, failed) = match outcome.get(name.as_str()) {
                        Some((t, r)) => (Some(*t), *r == Role::Fail),
                        None => (None, false),
                    };
                    raws.push(Raw { kind, name, from, to, both: false, running, failed, last, runner: Some(runner) });
                }
            }
        }
    }
    // Syncthing: a folder shared by two machines, once, both ways.
    let mut shared: HashSet<(usize, usize, String)> = HashSet::new();
    for (i, h) in st.hosts.iter().enumerate() {
        let Some(sy) = h.st.as_ref().filter(|s| s.ok) else { continue };
        for f in &sy.folders {
            for dev in &f.devices {
                let Some(j) = st.fleet.by_name(dev) else { continue };
                if j == i || !shared.insert((i.min(j), i.max(j), f.id.clone())) {
                    continue;
                }
                let other = st.hosts[j].st.as_ref().and_then(|s| s.folders.iter().find(|x| x.id == f.id));
                // The other end's path when that machine said it; else the
                // folder's name on that machine's own disk.
                let there = other.map(|x| x.path.clone()).filter(|p| !p.is_empty()).unwrap_or_else(|| {
                    let base = if st.hosts[j].android() { "/storage/emulated/0".to_string() } else { st.hosts[j].home() };
                    format!("{base}/{}", f.label)
                });
                let busy = |s: &str| matches!(s, "syncing" | "sync-preparing");
                let running = busy(&f.state) || other.is_some_and(|x| busy(&x.state));
                let failed = f.errors > 0 || f.state == "error" || other.is_some_and(|x| x.errors > 0 || x.state == "error");
                raws.push(Raw { kind: Kind::Syncthing, name: f.label.clone(), from: (i, f.path.clone()), to: (j, there), both: true, running, failed, last: None, runner: None });
            }
        }
    }

    // Ends to boxes; boxes' groups from every path they hold.
    let mut ends: Vec<((usize, String), (usize, String))> = Vec::new();
    let mut rels: HashMap<usize, Vec<String>> = HashMap::new();
    for r in &raws {
        let mut pair = Vec::new();
        for (host, path) in [&r.from, &r.to] {
            let (key, kind, title) = place_of(st, *host, path);
            let base = key.base.clone();
            let b = get(&mut boxes, key, kind, title);
            let rel = rel_of(path, &base);
            rels.entry(b).or_default().push(rel.clone());
            pair.push((b, rel));
        }
        ends.push((pair[0].clone(), pair[1].clone()));
    }
    let mut groups: HashMap<usize, HashSet<String>> = HashMap::new();
    for (b, list) in &rels {
        let mut seconds: HashMap<&str, HashSet<&str>> = HashMap::new();
        for rel in list {
            let mut c = rel.split('/').filter(|c| !c.is_empty());
            if let (Some(a), Some(b2)) = (c.next(), c.next()) {
                if !a.starts_with('.') {
                    seconds.entry(a).or_default().insert(b2);
                }
            }
        }
        groups.insert(*b, seconds.into_iter().filter(|(_, s)| s.len() >= 2).map(|(a, _)| a.to_string()).collect());
    }

    let mut links: Vec<Link> = Vec::new();
    for (r, ((fb, frel), (tb, trel))) in raws.into_iter().zip(ends) {
        let none = HashSet::new();
        let fk = row_key(&frel, groups.get(&fb).unwrap_or(&none));
        let tk = row_key(&trel, groups.get(&tb).unwrap_or(&none));
        let place = |(h, p): &(usize, String)| format!("{}:{}", st.name(*h), p);
        links.push(Link {
            kind: r.kind,
            name: r.name,
            from_place: place(&r.from),
            to_place: place(&r.to),
            from: (fb, fk),
            to: (tb, tk),
            both: r.both,
            running: r.running,
            failed: r.failed,
            last: r.last,
            runner: r.runner,
        });
    }

    // Each box's rows: the linked folders, then the ones the machine listed.
    for (b, bx) in boxes.iter_mut().enumerate() {
        let none = HashSet::new();
        let gs = groups.get(&b).unwrap_or(&none);
        let mut keys: Vec<String> = links.iter().flat_map(|l| [&l.from, &l.to]).filter(|(x, _)| *x == b).map(|(_, k)| k.clone()).collect();
        keys.sort();
        keys.dedup();
        let linked: HashSet<String> = keys.iter().cloned().collect();
        let mut tops: Vec<String> = Vec::new();
        for k in &keys {
            let top = k.split('/').next().unwrap_or("").to_string();
            let top = if k.starts_with('.') || k.starts_with('/') { k.clone() } else { top };
            if !tops.contains(&top) {
                tops.push(top);
            }
        }
        let listed: Vec<String> = st.hosts[bx.host].places.iter().flat_map(|p| p.items.iter()).filter(|p| place_of(st, bx.host, &p.path).0.base == bx.base).flat_map(|p| p.folders.clone()).collect();
        for f in listed {
            if !tops.contains(&f) {
                tops.push(f);
            }
        }
        // Folders by name; hidden ones and ones outside the box (shown by
        // their last part) last.
        tops.sort_by_key(|t| (t.starts_with('.') || t.starts_with('/'), t.to_lowercase()));
        let mut rows = Vec::new();
        for top in tops {
            if top.is_empty() {
                rows.push(Row { key: String::new(), label: "(all of it)".into(), header: false, indent: false, linked: true });
            } else if gs.contains(&top) {
                rows.push(Row { key: top.clone(), label: format!("{top}/"), header: true, indent: false, linked: linked.contains(&top) });
                let mut kids: Vec<&String> = keys.iter().filter(|k| k.starts_with(&format!("{top}/"))).collect();
                kids.sort_by_key(|k| k.to_lowercase());
                for k in kids {
                    rows.push(Row { key: k.clone(), label: k[top.len() + 1..].to_string(), header: false, indent: true, linked: true });
                }
            } else {
                let label = if top.starts_with('.') || top.starts_with('/') { util::base(&top).to_string() } else { top.clone() };
                rows.push(Row { linked: linked.contains(&top), key: top, label, header: false, indent: false });
            }
        }
        bx.rows = rows;
    }
    Scheme { boxes, links }
}

// --- where it goes on the screen ---------------------------------------------------

#[derive(Clone, Copy, Default, Debug)]
struct Rect {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
}

/// A gap between two machines' columns, by number: 0 is left of the first.
type Gutter = usize;

#[derive(Debug)]
enum Route {
    /// Both ends beside the same gap: one lane in it.
    Lane { gutter: Gutter },
    /// Over the boxes between: a lane in the gap at each end, and a row of
    /// the channel above the boxes between them.
    Channel { a: Gutter, b: Gutter },
}

/// The arrows of one kind between two boxes: one lane, with a branch to
/// each folder.
struct Bundle {
    /// The columns of its two ends (the same one for a bracket).
    from: usize,
    to: usize,
    /// Its two boxes.
    boxes: (usize, usize),
    kind: Kind,
    links: Vec<usize>,
    route: Route,
    /// Which side of its column each end's branches leave: true for the right.
    from_right: bool,
    to_right: bool,
}

/// The picture: every cell of it, as lines to draw.
pub struct Drawn {
    pub lines: Vec<Line<'static>>,
    /// The rows of the selected arrow's two ends, to scroll it into view.
    pub focus_rows: (usize, usize),
    /// Machines left out for want of room.
    pub left_out: Vec<String>,
}

const MAX_W: i32 = 26;
const MIN_W: i32 = 9;
/// How wide a box may grow when the screen has room left over: enough for a
/// long folder name or a drive's note ("local-storage-guest 100%") uncut.
const WIDE_W: i32 = 40;

/// How far apart the arrows run: `lane` cells from one lane to the next in a
/// gap, `margin` cells from a box's edge (where its arrow heads are) to the
/// nearest lane. Lanes side by side (`││││`) cannot be told apart, nor which
/// folder a branch goes to, so the screen's spare width goes here first.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Spacing {
    lane: i32,
    margin: i32,
}

/// Every lane next to the other: when nothing roomier fits.
const TIGHT: Spacing = Spacing { lane: 1, margin: 1 };
/// The roomiest first; the first the width holds is used.
const ROOMY: [Spacing; 4] = [
    Spacing { lane: 3, margin: 3 },
    Spacing { lane: 3, margin: 2 },
    Spacing { lane: 2, margin: 2 },
    Spacing { lane: 2, margin: 1 },
];

/// A gap's width with `n` lanes: the arrow-head cell by each box it
/// touches, `margin - 1` cells of shaft, and the lanes `lane` apart. The
/// outer gaps (left of the first column, right of the last) touch one box
/// and keep a cell free on their far side.
fn gap_width(g: Gutter, ncols: usize, n: usize, sp: Spacing) -> i32 {
    let n = n as i32;
    let lanes = if n > 0 { 1 + (n - 1) * sp.lane } else { 0 };
    if g == 0 || g == ncols {
        if n > 0 { 1 + lanes + sp.margin } else { 1 }
    } else if n > 0 {
        2 * sp.margin + lanes
    } else {
        (2 * sp.margin).max(4)
    }
}

/// x of the lane `r` places from the left in the gap that starts at `gx`.
fn lane_x(g: Gutter, gx: i32, r: usize, sp: Spacing) -> i32 {
    let r = r as i32;
    if g == 0 { gx + 1 + r * sp.lane } else { gx + sp.margin + r * sp.lane }
}

/// A lane as the ordering of a gap's lanes sees it: the rows it spans, and
/// each branch's row and side (true: to a box on the gap's left).
#[derive(Clone, PartialEq, Eq, Hash)]
struct LaneUse {
    top: i32,
    bottom: i32,
    branches: Vec<(i32, bool)>,
    /// A lane up to the channel: whether the channel goes on to the right
    /// from here, and how far out it must be among the others that do the
    /// same — the further its other end, the further out, so the channel's
    /// rows nest instead of crossing.
    nest: Option<(bool, i64)>,
}

/// What the branches of a gap's lanes cost in that order (`pos[i]`: lane i's
/// place from the left): one for each lane a branch crosses on its way to
/// its box; more where it runs into a lane's end (it reads as joining it),
/// and most where two branches of one row run over each other.
fn crossings(lanes: &[LaneUse], pos: &[usize]) -> u32 {
    let mut cost = 0;
    for (a, la) in lanes.iter().enumerate() {
        for &(y, left) in &la.branches {
            for (b, lb) in lanes.iter().enumerate() {
                let between = if left { pos[b] < pos[a] } else { pos[b] > pos[a] };
                if a == b || !between || y < lb.top || y > lb.bottom {
                    continue;
                }
                cost += if y == lb.top || y == lb.bottom { 3 } else { 1 };
                if lb.branches.iter().any(|&(yb, l)| yb == y && l != left) {
                    cost += 6;
                }
            }
        }
        // Two lanes up to the channel the same way, the one that must be
        // further out inside: their channel rows cross.
        for (b, lb) in lanes.iter().enumerate() {
            if let (Some((ra, ka)), Some((rb, kb))) = (la.nest, lb.nest)
                && a != b
                && ra == rb
                && ka > kb
                && (if ra { pos[a] > pos[b] } else { pos[a] < pos[b] })
            {
                cost += 2;
            }
        }
    }
    cost
}

thread_local! {
    /// Orders already worked out: the screen redraws ten times a second,
    /// the scheme mostly the same.
    static LANE_ORDERS: std::cell::RefCell<HashMap<Vec<LaneUse>, Vec<usize>>> = std::cell::RefCell::new(HashMap::new());
}

/// A gap's lanes from left to right, crossing as little as they can: every
/// order for a few lanes; for more, from a first guess, each lane moved to
/// where it costs least until nothing improves.
fn order_lanes(lanes: &[LaneUse]) -> Vec<usize> {
    let n = lanes.len();
    if n < 2 {
        return (0..n).collect();
    }
    if let Some(o) = LANE_ORDERS.with(|c| c.borrow().get(lanes).cloned()) {
        return o;
    }
    let cost_of = |order: &[usize]| {
        let mut pos = vec![0; n];
        for (p, &i) in order.iter().enumerate() {
            pos[i] = p;
        }
        crossings(lanes, &pos)
    };
    // The first guess: lanes with branches only to the left box nearest it,
    // only to the right one nearest that, the rest between, by their rows.
    let side = |l: &LaneUse| match (l.branches.iter().any(|b| b.1), l.branches.iter().any(|b| !b.1)) {
        (true, false) => 0,
        (false, true) => 2,
        _ => 1,
    };
    let mut order: Vec<usize> = (0..n).collect();
    order.sort_by_key(|&i| (side(&lanes[i]), lanes[i].top, lanes[i].bottom));
    let mut best = cost_of(&order);
    if best > 0 && n <= 5 {
        let mut perm = order.clone();
        permute(&mut perm, 0, &mut |p| {
            let c = cost_of(p);
            if c < best {
                best = c;
                order = p.to_vec();
            }
        });
    } else {
        for _ in 0..6 {
            let mut better = false;
            for i in 0..n {
                for j in 0..n {
                    if i == j || best == 0 {
                        continue;
                    }
                    let mut o = order.clone();
                    let x = o.remove(i);
                    o.insert(j, x);
                    let c = cost_of(&o);
                    if c < best {
                        best = c;
                        order = o;
                        better = true;
                    }
                }
            }
            if !better {
                break;
            }
        }
    }
    LANE_ORDERS.with(|c| {
        let mut c = c.borrow_mut();
        if c.len() > 256 {
            c.clear();
        }
        c.insert(lanes.to_vec(), order.clone());
    });
    order
}

/// Lay the scheme out in `width` columns and draw it. `sel` is the
/// selected arrow (bold, its folders lit); `frame` moves the running ones.
pub fn draw(sc: &Scheme, width: u16, frame: u64, sel: Option<usize>, compact_rows: Option<usize>) -> Drawn {
    let th = t();
    let width = width as i32;
    let mut left_out = Vec::new();
    // Rows: in a short panel, a box of more than `compact_rows` keeps its
    // linked folders, as many others as still fit, and counts the rest.
    let mut boxes: Vec<DiskBox> = sc.boxes.clone();
    if let Some(max) = compact_rows {
        for b in boxes.iter_mut() {
            if b.rows.len() > max {
                let kept = b.rows.iter().filter(|r| r.linked || r.header).count();
                let room = max.saturating_sub(kept + 1);
                let mut others = 0;
                let total = b.rows.len() - kept;
                b.rows.retain(|r| {
                    if r.linked || r.header {
                        return true;
                    }
                    others += 1;
                    others <= room
                });
                let hidden = total - room.min(total);
                if hidden > 0 {
                    b.rows.push(Row { key: "\u{0}more".into(), label: format!("+{hidden} more"), header: false, indent: false, linked: false });
                }
            }
        }
    }
    let mut keep: Vec<bool> = vec![true; boxes.len()];
    loop {
        let out = lay_out(sc, &boxes, &keep, width);
        match out {
            Some(l) => return render(sc, &boxes, &keep, l, frame, sel, left_out, th.fg),
            None => {
                // Too wide: leave out a machine nothing goes to, else give up
                // and draw it cut.
                let linked: HashSet<usize> = sc.links.iter().flat_map(|l| [l.from.0, l.to.0]).collect();
                let host_linked: HashSet<usize> = linked.iter().map(|b| boxes[*b].host).collect();
                match (0..boxes.len()).rev().find(|b| keep[*b] && !host_linked.contains(&boxes[*b].host)) {
                    Some(b) => {
                        let host = boxes[b].host;
                        for (k, bx) in boxes.iter().enumerate() {
                            if bx.host == host && keep[k] {
                                keep[k] = false;
                                if bx.row == 0 && !bx.title.contains("· SD") && !left_out.contains(&bx.title) {
                                    left_out.push(bx.title.clone());
                                }
                            }
                        }
                    }
                    None => {
                        let l = lay_out(sc, &boxes, &keep, i32::MAX / 4).expect("an unbounded width fits");
                        return render(sc, &boxes, &keep, l, frame, sel, left_out, th.fg);
                    }
                }
            }
        }
    }
}

struct Laid {
    rects: Vec<Rect>,
    /// Each box's column.
    col_of: HashMap<usize, usize>,
    bundles: Vec<Bundle>,
    /// x of each lane, by gap and lane number.
    lanes: HashMap<Gutter, Vec<i32>>,
    /// Which lane each bundle has in each gap it uses.
    lane_of: HashMap<(usize, Gutter), usize>,
    /// y of the channel row each bundle that passes over boxes has.
    channel_y: HashMap<usize, i32>,
    width: i32,
    height: i32,
}

/// Where everything goes, or None when it does not fit in `width`.
///
/// Each machine is a column: its home (or a phone's storage) on top, its SD
/// cards and drives under it. Arrows between neighbouring columns run in the
/// gap between them; arrows within a column, in the gap at its side (a
/// bracket); arrows that would pass a column, over the top.
fn lay_out(sc: &Scheme, boxes: &[DiskBox], keep: &[bool], width: i32) -> Option<Laid> {
    let n_hosts = boxes.iter().map(|b| b.host).max().map(|m| m + 1).unwrap_or(0);
    let hosts: Vec<usize> = (0..n_hosts).filter(|h| boxes.iter().enumerate().any(|(k, b)| b.host == *h && keep[k])).collect();
    // The machines' order: the fewest arrows passing a column — every order
    // is tried (a handful of machines).
    let weight = |a: usize, b: usize| {
        sc.links
            .iter()
            .filter(|l| keep[l.from.0] && keep[l.to.0])
            .filter(|l| {
                let (x, y) = (boxes[l.from.0].host, boxes[l.to.0].host);
                (x == a && y == b) || (x == b && y == a)
            })
            .count() as i32
    };
    let order = best_order(&hosts, &weight);
    let cols: Vec<Vec<usize>> = order
        .iter()
        .map(|h| {
            let mut mine: Vec<usize> = (0..boxes.len()).filter(|k| keep[*k] && boxes[*k].host == *h).collect();
            mine.sort_by_key(|k| (boxes[*k].row, boxes[*k].title.contains("· SD"), boxes[*k].title.clone()));
            mine
        })
        .collect();
    let col_of: HashMap<usize, usize> = cols.iter().enumerate().flat_map(|(c, list)| list.iter().map(move |b| (*b, c))).collect();

    // Each arrow in a lane of its own when the width holds them apart: which
    // folder goes to which is plain then. Else the arrows of one kind between
    // the same two boxes share one, with a branch to each folder (a comb).
    if width < i32::MAX / 8 {
        if let Some(l) = place(sc, boxes, &cols, col_of.clone(), width, true) {
            return Some(l);
        }
    }
    place(sc, boxes, &cols, col_of, width, false)
}

/// lay_out with the columns made: the lanes, the widths, every place.
/// `per_link`: a lane for each arrow, or None when they do not fit apart.
fn place(sc: &Scheme, boxes: &[DiskBox], cols: &[Vec<usize>], col_of: HashMap<usize, usize>, width: i32, per_link: bool) -> Option<Laid> {
    let ncols = cols.len();
    // Bundles: each arrow, or the arrows of one kind between the same two
    // boxes (not two columns: a home's copies to its drive and to its cloud
    // disk are two lanes, or neither could be told from the other). Both
    // ways: the box further left first.
    // An arrow's two rows, in the order of `ends` below: two arrows of one
    // kind between the same two folders (Documents, and obsidian inside it)
    // are one line on the screen, so they share a lane in any case.
    let rows_of = |k: usize| -> (&str, &str) {
        let l = &sc.links[k];
        let (ca, cb) = (col_of.get(&l.from.0), col_of.get(&l.to.0));
        if l.both && (cb, l.to.0) < (ca, l.from.0) { (&l.to.1, &l.from.1) } else { (&l.from.1, &l.to.1) }
    };
    let mut bundles: Vec<Bundle> = Vec::new();
    for (k, l) in sc.links.iter().enumerate() {
        let (Some(&ca), Some(&cb)) = (col_of.get(&l.from.0), col_of.get(&l.to.0)) else { continue };
        let swap = l.both && (cb, l.to.0) < (ca, l.from.0);
        let (a, b, ends) = if swap { (cb, ca, (l.to.0, l.from.0)) } else { (ca, cb, (l.from.0, l.to.0)) };
        match bundles.iter_mut().find(|x| x.boxes == ends && x.kind == l.kind && (!per_link || rows_of(x.links[0]) == rows_of(k))) {
            Some(x) => x.links.push(k),
            None => bundles.push(Bundle { from: a, to: b, boxes: ends, kind: l.kind, links: vec![k], route: Route::Lane { gutter: 0 }, from_right: true, to_right: false }),
        }
    }
    // The gaps each bundle has a lane in. Within a column: the outer side for
    // the first and last columns, else the side with fewer lanes so far.
    let mut members: HashMap<Gutter, Vec<usize>> = HashMap::new();
    let mut channels: Vec<usize> = Vec::new();
    for (bi, bu) in bundles.iter_mut().enumerate() {
        let (ca, cb) = (bu.from, bu.to);
        let count = |g: Gutter| members.get(&g).map_or(0, |m| m.len());
        if ca == cb {
            let right = if ca == 0 && ncols > 1 { false } else if ca + 1 == ncols && ncols > 1 { true } else { count(ca + 1) < count(ca) };
            let g = if right { ca + 1 } else { ca };
            bu.from_right = right;
            bu.to_right = right;
            members.entry(g).or_default().push(bi);
            bu.route = Route::Lane { gutter: g };
        } else if ca.abs_diff(cb) == 1 {
            let g = ca.max(cb);
            bu.from_right = ca < cb;
            bu.to_right = cb < ca;
            members.entry(g).or_default().push(bi);
            bu.route = Route::Lane { gutter: g };
        } else {
            bu.from_right = ca < cb;
            bu.to_right = cb < ca;
            let ga = if bu.from_right { ca + 1 } else { ca };
            let gb = if bu.to_right { cb + 1 } else { cb };
            members.entry(ga).or_default().push(bi);
            members.entry(gb).or_default().push(bi);
            channels.push(bi);
            bu.route = Route::Channel { a: ga, b: gb };
        }
    }
    let lane_count = |g: Gutter| members.get(&g).map_or(0, |m| m.len());

    // Widths: a column as wide as its longest folder (or title), up to `cap`;
    // a gap as wide as its lanes, `sp` apart.
    let want = |b: &DiskBox, cap: i32| -> i32 {
        let rows = b.rows.iter().map(|r| util::width(&r.label) as i32 + if r.indent { 4 } else { 2 }).max().unwrap_or(0);
        // The title sits two cells in, with a space each side.
        let title = util::width(&b.title) as i32 + 6;
        let note = util::width(&b.note) as i32 + 4;
        (rows + 2).max(title).max(note.min(cap)).clamp(MIN_W, cap)
    };
    let col_want = |cap: i32| -> Vec<i32> { cols.iter().map(|list| list.iter().map(|b| want(&boxes[*b], cap)).max().unwrap_or(MIN_W)).collect() };
    let mut cw = col_want(MAX_W);
    let total = |cw: &[i32], sp: Spacing| -> i32 { cw.iter().sum::<i32>() + (0..=ncols).map(|g| gap_width(g, ncols, lane_count(g), sp)).sum::<i32>() };
    // The roomiest spacing the width holds; with none, a lane for each arrow
    // is given up, and shared lanes go side by side, the widest columns
    // narrowed until it fits.
    let unbounded = width >= i32::MAX / 8;
    let sp = match ROOMY.into_iter().find(|sp| !unbounded && total(&cw, *sp) <= width) {
        Some(sp) => sp,
        None if per_link => return None,
        None => TIGHT,
    };
    while total(&cw, sp) > width {
        let Some(c) = (0..ncols).max_by_key(|c| cw[*c]) else { break };
        if cw[c] <= MIN_W {
            return None;
        }
        cw[c] -= 1;
    }
    // Width still left over: the boxes whose names were cut grow, the most
    // cut first.
    if !unbounded {
        let wide = col_want(WIDE_W);
        while total(&cw, sp) < width {
            let Some(c) = (0..ncols).filter(|c| cw[*c] < wide[*c]).max_by_key(|c| wide[*c] - cw[*c]) else { break };
            cw[c] += 1;
        }
    }

    // Places: the channel over everything, then each column's boxes.
    let top = 1 + channels.len() as i32;
    let h_of = |b: usize| boxes[b].rows.len().max(1) as i32 + 2;
    let mut rects = vec![Rect::default(); boxes.len()];
    let mut gap_x: Vec<i32> = Vec::new();
    let full = total(&cw, sp);
    let mut x = if unbounded { 0 } else { ((width - full) / 2).max(0) };
    let mut height = top;
    for c in 0..=ncols {
        gap_x.push(x);
        x += gap_width(c, ncols, lane_count(c), sp);
        if c == ncols {
            break;
        }
        let mut y = top;
        for b in &cols[c] {
            rects[*b] = Rect { x, y, w: cw[c], h: h_of(*b) };
            y += h_of(*b) + 1;
        }
        height = height.max(y);
        x += cw[c];
    }

    // Each gap's lanes, in the order that crosses least: what each lane
    // spans there, and the rows and sides of its branches. A lane to the
    // channel reaches up over every box (row 0).
    let row_y = |b: usize, key: &str| -> i32 { rects[b].y + 1 + boxes[b].rows.iter().position(|x| x.key == key).unwrap_or(0) as i32 };
    let mut lanes: HashMap<Gutter, Vec<i32>> = HashMap::new();
    let mut lane_of: HashMap<(usize, Gutter), usize> = HashMap::new();
    for g in 0..=ncols {
        let list = members.get(&g).cloned().unwrap_or_default();
        let uses: Vec<LaneUse> = list
            .iter()
            .map(|&bi| {
                let bu = &bundles[bi];
                let mut branches = Vec::new();
                for &k in &bu.links {
                    let link = &sc.links[k];
                    for end in [&link.from, &link.to] {
                        let c = col_of[&end.0];
                        // An end is in this gap when its column touches it and the
                        // route takes that end here (a channel's other end is in
                        // the gap at the far side).
                        let here = match bu.route {
                            Route::Lane { .. } => true,
                            Route::Channel { a, b } => (c == bu.from && a == g) || (c == bu.to && b == g),
                        };
                        if here {
                            branches.push((row_y(end.0, &end.1), c < g));
                        }
                    }
                }
                branches.sort();
                branches.dedup();
                let ys = branches.iter().map(|b| b.0);
                let bottom = ys.clone().max().unwrap_or(top);
                let top_y = if matches!(bu.route, Route::Channel { .. }) { 0 } else { ys.min().unwrap_or(top) };
                // Going right, the further its other gap, the further out
                // (left); coming from the left, the further left its other
                // lane (placed already), the further out (right).
                let nest = match bu.route {
                    Route::Channel { a, b } if a.min(b) == g => Some((true, a.max(b) as i64)),
                    Route::Channel { a, b } => {
                        let other = a.min(b);
                        Some((false, -(lanes[&other][lane_of[&(bi, other)]] as i64)))
                    }
                    Route::Lane { .. } => None,
                };
                LaneUse { top: top_y, bottom, branches, nest }
            })
            .collect();
        let order = order_lanes(&uses);
        let xs: Vec<i32> = (0..list.len()).map(|r| lane_x(g, gap_x[g], r, sp)).collect();
        for (r, &i) in order.iter().enumerate() {
            lane_of.insert((list[i], g), r);
        }
        lanes.insert(g, xs);
    }

    // The channel's rows: the arrow that spans the most on top, so the ones
    // inside it pass under none of its lanes.
    let span = |bi: usize| -> (i32, i32) {
        let Route::Channel { a, b } = bundles[bi].route else { return (0, 0) };
        let (xa, xb) = (lanes[&a][lane_of[&(bi, a)]], lanes[&b][lane_of[&(bi, b)]]);
        (xa.min(xb), xa.max(xb))
    };
    channels.sort_by_key(|bi| {
        let (l, r) = span(*bi);
        (-(r - l), l)
    });
    let channel_y = channels.iter().enumerate().map(|(k, bi)| (*bi, 1 + k as i32)).collect();
    Some(Laid { rects, col_of, bundles, lanes, lane_of, channel_y, width: x, height })
}

/// The order of the machines with the fewest arrows passing a box: each
/// arrow costs how many boxes it jumps.
fn best_order(hosts: &[usize], weight: &dyn Fn(usize, usize) -> i32) -> Vec<usize> {
    if hosts.len() > 7 {
        return hosts.to_vec();
    }
    let mut best = hosts.to_vec();
    let cost = |o: &[usize]| -> i32 {
        let mut c = 0;
        for (i, a) in o.iter().enumerate() {
            for (j, b) in o.iter().enumerate().skip(i + 1) {
                c += weight(*a, *b) * ((j - i) as i32 - 1) * 4;
            }
            // A machine nothing goes to stands at the end.
            if (0..o.len()).all(|j| weight(*a, o[j]) == 0) {
                c += (o.len() - i) as i32;
            }
        }
        c
    };
    let mut best_cost = cost(&best);
    let mut perm = hosts.to_vec();
    permute(&mut perm, 0, &mut |p| {
        let c = cost(p);
        if c < best_cost {
            best_cost = c;
            best = p.to_vec();
        }
    });
    best
}

fn permute(v: &mut Vec<usize>, k: usize, f: &mut dyn FnMut(&[usize])) {
    if k == v.len() {
        f(v);
        return;
    }
    for i in k..v.len() {
        v.swap(k, i);
        permute(v, k + 1, f);
        v.swap(k, i);
    }
}

// --- drawing ---------------------------------------------------------------------------

const N: u8 = 1;
const E: u8 = 2;
const S: u8 = 4;
const W: u8 = 8;

#[derive(Clone)]
struct Cell {
    ch: char,
    fg: Color,
    bg: Option<Color>,
    bold: bool,
    /// The bundle drawn here, and the ways its line goes from this cell.
    owner: Option<usize>,
    mask: u8,
    prio: u8,
}

struct Grid {
    w: i32,
    h: i32,
    cells: Vec<Cell>,
}

impl Grid {
    fn new(w: i32, h: i32, fg: Color) -> Grid {
        Grid { w, h, cells: vec![Cell { ch: ' ', fg, bg: None, bold: false, owner: None, mask: 0, prio: 0 }; (w.max(0) * h.max(0)) as usize] }
    }

    fn at(&mut self, x: i32, y: i32) -> Option<&mut Cell> {
        if x < 0 || y < 0 || x >= self.w || y >= self.h {
            return None;
        }
        Some(&mut self.cells[(y * self.w + x) as usize])
    }

    fn text(&mut self, x: i32, y: i32, s: &str, fg: Color, bold: bool, max: i32) {
        let mut cx = x;
        for c in s.chars() {
            let cw = unicode_width::UnicodeWidthChar::width(c).unwrap_or(1) as i32;
            if cx + cw > x + max {
                break;
            }
            if let Some(cell) = self.at(cx, y) {
                cell.ch = c;
                cell.fg = fg;
                cell.bold = bold;
                cell.owner = None;
                cell.mask = 0;
            }
            cx += cw;
        }
    }

    /// One step of a line from (x, y) to its neighbour: each cell learns it
    /// goes that way. Another bundle's line is crossed, not joined.
    fn link(&mut self, a: (i32, i32), b: (i32, i32), owner: usize, prio: u8, fg: Color) {
        let (da, db) = if b.0 > a.0 { (E, W) } else if b.0 < a.0 { (W, E) } else if b.1 > a.1 { (S, N) } else { (N, S) };
        for (p, d) in [(a, da), (b, db)] {
            let Some(c) = self.at(p.0, p.1) else { continue };
            match c.owner {
                Some(o) if o == owner => c.mask |= d,
                Some(_) if c.prio > prio => {}
                _ => {
                    // A crossing: the line on top runs straight through.
                    let straight = if d == E || d == W { E | W } else { N | S };
                    c.mask = if c.owner.is_some() { straight } else { d };
                    c.owner = Some(owner);
                    c.prio = prio;
                }
            }
            c.fg = if c.owner == Some(owner) { fg } else { c.fg };
        }
    }

    fn path(&mut self, pts: &[(i32, i32)], owner: usize, prio: u8, fg: Color) {
        for seg in pts.windows(2) {
            let (mut x, mut y) = seg[0];
            let (tx, ty) = seg[1];
            while (x, y) != (tx, ty) {
                let nx = x + (tx - x).signum();
                let ny = if nx == x { y + (ty - y).signum() } else { y };
                self.link((x, y), (nx, ny), owner, prio, fg);
                (x, y) = (nx, ny);
            }
        }
    }
}

fn line_char(mask: u8) -> char {
    match mask {
        m if m == E | W || m == E || m == W => '─',
        m if m == N | S || m == N || m == S => '│',
        m if m == E | S => '╭',
        m if m == W | S => '╮',
        m if m == N | E => '╰',
        m if m == N | W => '╯',
        m if m == N | S | E => '├',
        m if m == N | S | W => '┤',
        m if m == E | W | S => '┬',
        m if m == E | W | N => '┴',
        _ => '┼',
    }
}

/// Every cell a path goes through, in order.
fn cells_of(pts: &[(i32, i32)]) -> Vec<(i32, i32)> {
    let mut out = vec![];
    for seg in pts.windows(2) {
        let (mut x, mut y) = seg[0];
        let (tx, ty) = seg[1];
        if out.is_empty() {
            out.push((x, y));
        }
        while (x, y) != (tx, ty) {
            if x != tx {
                x += (tx - x).signum();
            } else {
                y += (ty - y).signum();
            }
            out.push((x, y));
        }
    }
    out
}

#[allow(clippy::too_many_arguments)]
fn render(sc: &Scheme, boxes: &[DiskBox], keep: &[bool], l: Laid, frame: u64, sel: Option<usize>, left_out: Vec<String>, fg: Color) -> Drawn {
    let th = t();
    let mut g = Grid::new(l.width, l.height.max(1), fg);
    let row_y = |b: usize, key: &str| -> i32 {
        let r = &l.rects[b];
        let k = boxes[b].rows.iter().position(|x| x.key == key).unwrap_or(0) as i32;
        r.y + 1 + k
    };
    let anchor = |b: usize, right: bool| -> i32 { if right { l.rects[b].x + l.rects[b].w } else { l.rects[b].x - 1 } };

    // Each arrow's way, cell by cell: (bundle, link, points).
    type Way = (usize, usize, Vec<(i32, i32)>);
    let mut paths: Vec<Way> = Vec::new();
    for (bi, bu) in l.bundles.iter().enumerate() {
        for &k in &bu.links {
            let link = &sc.links[k];
            // Which end is at the bundle's first column.
            let first_is_from = l.col_of.get(&link.from.0) == Some(&bu.from);
            let (fe, te) = if first_is_from { (&link.from, &link.to) } else { (&link.to, &link.from) };
            let ya = row_y(fe.0, &fe.1);
            let yb = row_y(te.0, &te.1);
            let ax = anchor(fe.0, bu.from_right);
            let bx = anchor(te.0, bu.to_right);
            let pts = match &bu.route {
                Route::Lane { gutter } => {
                    let lx = l.lanes[gutter][l.lane_of[&(bi, *gutter)]];
                    vec![(ax, ya), (lx, ya), (lx, yb), (bx, yb)]
                }
                Route::Channel { a, b } => {
                    let xa = l.lanes[a][l.lane_of[&(bi, *a)]];
                    let xb = l.lanes[b][l.lane_of[&(bi, *b)]];
                    let yt = l.channel_y[&bi];
                    vec![(ax, ya), (xa, ya), (xa, yt), (xb, yt), (xb, yb), (bx, yb)]
                }
            };
            // An arrow points from its source: reverse one drawn from its target.
            let pts = if first_is_from || link.both { pts } else { pts.into_iter().rev().collect() };
            paths.push((bi, k, pts));
        }
    }
    // Quiet ones first, then failed, running and the selected one on top.
    let prio = |k: usize| -> u8 {
        let x = &sc.links[k];
        if Some(k) == sel { 4 } else if x.running { 3 } else if x.failed { 2 } else { 1 }
    };
    paths.sort_by_key(|(_, k, _)| prio(*k));
    for (bi, k, pts) in &paths {
        let x = &sc.links[*k];
        let c = if x.running || Some(*k) == sel { x.kind.color() } else { theme::mix(th.surface, x.kind.color(), 0.62) };
        g.path(pts, *bi, prio(*k), c);
    }
    for c in g.cells.iter_mut() {
        if c.owner.is_some() {
            c.ch = line_char(c.mask);
        }
    }
    for (_, k, pts) in &paths {
        let x = &sc.links[*k];
        let bright = Some(*k) == sel;
        if bright || x.running {
            for p in pts.windows(2).flat_map(|s| [s[0], s[1]]) {
                if let Some(c) = g.at(p.0, p.1) {
                    if c.owner.is_some() {
                        c.bold = true;
                    }
                }
            }
        }
        // Its head at the target, and at the source too when both ways.
        let head = |g: &mut Grid, p: (i32, i32), q: (i32, i32)| {
            let ch = if q.0 < p.0 { '▶' } else if q.0 > p.0 { '◀' } else if q.1 < p.1 { '▼' } else { '▲' };
            if let Some(c) = g.at(p.0, p.1) {
                c.ch = ch;
                c.fg = if x.failed { th.fail } else { x.kind.color() };
                c.bold = true;
            }
        };
        let n = pts.len();
        if n >= 2 {
            head(&mut g, pts[n - 1], pts[n - 2]);
            if x.both {
                head(&mut g, pts[0], pts[1]);
            }
        }
        // Running: dots move along it, from its source.
        if x.running {
            let cells = cells_of(pts);
            let len = cells.len().max(1);
            let gap = 7usize.max(len / 3);
            let off = (frame as usize) % gap;
            for (i, p) in cells.iter().enumerate().skip(1).take(len.saturating_sub(2)) {
                let d = (i + gap - off) % gap;
                let (ch, f) = match d {
                    0 => ('●', theme::mix(x.kind.color(), th.fg, 0.35)),
                    1 => ('•', x.kind.color()),
                    _ => continue,
                };
                if let Some(c) = g.at(p.0, p.1) {
                    c.ch = ch;
                    c.fg = f;
                    c.bold = true;
                }
            }
        }
    }

    // The boxes over the lines' ends.
    let selected_rows: HashSet<(usize, String)> = sel.and_then(|k| sc.links.get(k)).map(|x| [x.from.clone(), x.to.clone()].into_iter().collect()).unwrap_or_default();
    let busy_rows: HashMap<(usize, String), Kind> = sc.links.iter().filter(|x| x.running).flat_map(|x| [(x.from.clone(), x.kind), (x.to.clone(), x.kind)]).collect();
    for (b, bx) in boxes.iter().enumerate() {
        if !keep[b] {
            continue;
        }
        let r = l.rects[b];
        let hc = if bx.online { theme::host(bx.host) } else { th.muted };
        let border = if bx.online { theme::mix(th.surface, hc, 0.7) } else { th.border };
        for x in r.x..r.x + r.w {
            for (y, ch) in [(r.y, '─'), (r.y + r.h - 1, '─')] {
                if let Some(c) = g.at(x, y) {
                    *c = Cell { ch, fg: border, bg: None, bold: false, owner: None, mask: 0, prio: 0 };
                }
            }
        }
        for y in r.y..r.y + r.h {
            for x in [r.x, r.x + r.w - 1] {
                if let Some(c) = g.at(x, y) {
                    *c = Cell { ch: '│', fg: border, bg: None, bold: false, owner: None, mask: 0, prio: 0 };
                }
            }
        }
        for (x, y, ch) in [(r.x, r.y, '╭'), (r.x + r.w - 1, r.y, '╮'), (r.x, r.y + r.h - 1, '╰'), (r.x + r.w - 1, r.y + r.h - 1, '╯')] {
            if let Some(c) = g.at(x, y) {
                c.ch = ch;
            }
        }
        for y in r.y + 1..r.y + r.h - 1 {
            for x in r.x + 1..r.x + r.w - 1 {
                if let Some(c) = g.at(x, y) {
                    *c = Cell { ch: ' ', fg: th.fg, bg: None, bold: false, owner: None, mask: 0, prio: 0 };
                }
            }
        }
        g.text(r.x + 2, r.y, &format!(" {} ", bx.title), hc, true, r.w - 4);
        let note = util::trunc(&bx.note, (r.w - 4).max(0) as usize);
        let nw = util::width(&note) as i32;
        g.text(r.x + r.w - 2 - nw, r.y + r.h - 1, &note, th.muted, false, nw);
        for (k, row) in bx.rows.iter().enumerate() {
            let y = r.y + 1 + k as i32;
            let x = r.x + if row.indent { 3 } else { 1 };
            let room = r.x + r.w - 1 - x;
            let key = (b, row.key.clone());
            let (color, bold) = if let Some(kind) = busy_rows.get(&key) {
                (theme::mix(th.fg, kind.color(), 0.5 + 0.5 * ((frame as f64 / 4.0).sin() * 0.5 + 0.5)), true)
            } else if row.header {
                (th.dim, true)
            } else if row.linked {
                (th.fg, false)
            } else {
                (th.muted, false)
            };
            let label = util::trunc(&row.label, room.max(0) as usize);
            g.text(x, y, &format!(" {label}"), color, bold, room);
            if selected_rows.contains(&key) {
                for cx in r.x + 1..r.x + r.w - 1 {
                    if let Some(c) = g.at(cx, y) {
                        c.bg = Some(th.sel);
                    }
                }
            }
        }
    }

    // The selected arrow's ends, to keep it in view.
    let focus_rows = sel
        .and_then(|k| sc.links.get(k))
        .filter(|x| keep[x.from.0] && keep[x.to.0])
        .map(|x| (row_y(x.from.0, &x.from.1) as usize, row_y(x.to.0, &x.to.1) as usize))
        .unwrap_or((0, 0));

    // Cells to lines, a span per run of one style.
    let mut lines = Vec::new();
    for y in 0..g.h {
        let mut spans: Vec<Span<'static>> = Vec::new();
        let mut run = String::new();
        let mut style: Option<Style> = None;
        for x in 0..g.w {
            let c = &g.cells[(y * g.w + x) as usize];
            let mut st = Style::new().fg(c.fg);
            if let Some(bg) = c.bg {
                st = st.bg(bg);
            }
            if c.bold {
                st = st.add_modifier(Modifier::BOLD);
            }
            if style != Some(st) {
                if let Some(s0) = style {
                    spans.push(Span::styled(std::mem::take(&mut run), s0));
                }
                style = Some(st);
            }
            run.push(c.ch);
        }
        if let Some(s0) = style {
            spans.push(Span::styled(run, s0));
        }
        lines.push(Line::from(spans));
    }
    Drawn { lines, focus_rows, left_out }
}

/// The arrows in the order ↑/↓ go through them: by where they start.
pub fn order(sc: &Scheme) -> Vec<usize> {
    let mut v: Vec<usize> = (0..sc.links.len()).collect();
    v.sort_by_key(|k| {
        let l = &sc.links[*k];
        (sc.boxes[l.from.0].row, l.from.0, l.from.1.clone(), l.kind, l.name.clone())
    });
    v
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deep_paths_show_as_their_top_folder() {
        let groups: HashSet<String> = ["Storage".to_string()].into_iter().collect();
        assert_eq!(row_key("Storage/Pictures/Camera", &groups), "Storage/Pictures");
        assert_eq!(row_key("Downloads", &groups), "Downloads");
        assert_eq!(row_key("Projects/app", &groups), "Projects");
        assert_eq!(row_key(".local/share/matrix", &groups), ".local/share/matrix");
        assert_eq!(rel_of("/home/sam/Downloads/", "/home/sam"), "Downloads");
        assert_eq!(rel_of("/var/lib/x", "/home/sam"), "/var/lib/x");
        assert_eq!(row_key("/var/lib/x", &groups), "/var/lib/x");
    }

    #[test]
    fn the_demo_fleet_draws_as_boxes_and_arrows() {
        let st = crate::app::tests::filled();
        let sc = build(&st);
        // Every machine has a box; the phone's SD card and the drive too.
        assert!(sc.boxes.iter().any(|b| b.title == "logos · SD"));
        assert!(sc.boxes.iter().any(|b| b.title == "local-storage" && b.row == 1));
        let pair = sc.links.iter().find(|l| l.name == "logos-sd-download-to-nebuchadnezzar").expect("the pair");
        assert_eq!(pair.kind, Kind::Rsync);
        assert_eq!(sc.boxes[pair.from.0].title, "logos · SD");
        assert_eq!(pair.from.1, "Download");
        assert_eq!(pair.to.1, "Downloads");
        let backup = sc.links.iter().find(|l| l.name == "mjolnir-documents").unwrap();
        assert_eq!((backup.kind, backup.to.1.as_str()), (Kind::Backup, "Backups/Documents"));
        // A wide screen draws all of it; every arrow has its head.
        let d = draw(&sc, 200, 0, Some(0), None);
        let text: String = d.lines.iter().map(|l| l.spans.iter().map(|s| s.content.to_string()).collect::<String>() + "\n").collect();
        assert!(text.contains("nebuchadnezzar") && text.contains("local-storage"), "{text}");
        assert!(text.contains('▶') || text.contains('◀'), "{text}");
        assert!(d.left_out.is_empty());
        // A narrow one still draws, cut or with a machine left out.
        let narrow = draw(&sc, 60, 3, None, Some(4));
        assert!(!narrow.lines.is_empty());
    }

    #[test]
    fn a_wide_screen_gives_each_arrow_a_lane_apart() {
        let st = crate::app::tests::filled();
        let sc = build(&st);
        let keep = vec![true; sc.boxes.len()];
        let wide = lay_out(&sc, &sc.boxes, &keep, 220).expect("it fits");
        // One lane each, but for arrows between the very same two folders.
        let ends = |k: usize| {
            let l = &sc.links[k];
            let mut e = [l.from.clone(), l.to.clone()];
            e.sort();
            (l.kind, e)
        };
        let distinct: HashSet<_> = (0..sc.links.len()).map(ends).collect();
        assert_eq!(wide.bundles.len(), distinct.len(), "one lane each");
        assert!(wide.bundles.iter().all(|b| b.links.iter().all(|k| ends(*k) == ends(b.links[0]))));
        for xs in wide.lanes.values() {
            let mut xs = xs.clone();
            xs.sort();
            assert!(xs.windows(2).all(|w| w[1] - w[0] >= 2), "lanes side by side: {xs:?}");
        }
        // Narrower: the arrows between the same two boxes share a lane.
        let narrow = (60..220)
            .rev()
            .filter_map(|w| lay_out(&sc, &sc.boxes, &keep, w))
            .find(|l| l.bundles.len() < sc.links.len())
            .expect("a width where the lanes are shared");
        assert!(narrow.bundles.iter().all(|b| b.links.iter().all(|k| (sc.links[*k].from.0, sc.links[*k].to.0) == b.boxes || (sc.links[*k].to.0, sc.links[*k].from.0) == b.boxes)));
        // The arrows over the top nest: a wider one is always above.
        for l in [&wide, &narrow] {
            let span = |bi: usize| match l.bundles[bi].route {
                Route::Channel { a, b } => {
                    let (xa, xb) = (l.lanes[&a][l.lane_of[&(bi, a)]], l.lanes[&b][l.lane_of[&(bi, b)]]);
                    (xa.min(xb), xa.max(xb))
                }
                Route::Lane { .. } => unreachable!(),
            };
            for (&p, &yp) in &l.channel_y {
                for (&q, &yq) in &l.channel_y {
                    let ((pl, pr), (ql, qr)) = (span(p), span(q));
                    assert!(!(yp < yq && ql < pl && qr > pr), "a wider arrow under a narrower one");
                    assert!(!(pl < ql && ql < pr && pr < qr), "two arrows over the top cross");
                }
            }
        }
    }

    #[test]
    fn a_gaps_lanes_take_the_order_that_crosses_least() {
        let lane = |b: &[(i32, bool)]| LaneUse {
            top: b.iter().map(|x| x.0).min().unwrap(),
            bottom: b.iter().map(|x| x.0).max().unwrap(),
            branches: b.to_vec(),
            nest: None,
        };
        let lanes = vec![
            lane(&[(1, true), (9, false)]),
            lane(&[(3, true), (4, false)]),
            lane(&[(2, false), (8, false)]),
            lane(&[(5, true)]),
            lane(&[(6, true), (7, true)]),
        ];
        let cost = |order: &[usize]| {
            let mut pos = vec![0; order.len()];
            for (p, &i) in order.iter().enumerate() {
                pos[i] = p;
            }
            crossings(&lanes, &pos)
        };
        let mut best = u32::MAX;
        let mut perm: Vec<usize> = (0..lanes.len()).collect();
        permute(&mut perm, 0, &mut |p| best = best.min(cost(p)));
        assert_eq!(cost(&order_lanes(&lanes)), best);
        // A lane with branches to the right box only goes right of one with
        // branches to the left box only: then neither crosses the other.
        let two = vec![lane(&[(2, false), (8, false)]), lane(&[(5, true)])];
        assert_eq!(order_lanes(&two), vec![1, 0]);
    }
}
