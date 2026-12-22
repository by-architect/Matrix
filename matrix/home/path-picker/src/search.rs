// search — what the list shows, worked out on its own thread so typing never
// waits: one folder's entries, a path being typed, or a fuzzy search of every
// path below a folder.
//
// A fuzzy search matches the whole path below the search root, so "docmy"
// finds Documents/myfile/…. The paths come from walking the disk with the
// `ignore` crate (ripgrep's parallel walker): no index and no service, the
// walk starts when the dialog opens and its results stream in, so the first
// matches show at once and the rest fill in. Walks are kept for the last few
// roots, so going back to a folder searches it again instantly.
//
// On another machine (machines.rs) the walk runs there: `find` over SSH,
// its paths streamed back, so a search does not crawl its disk through the
// mount one folder at a time.
//
// Each of the two lists (pane.rs) has its own search; both share the walks.
//
// Ranking: nucleo's score (the matcher helix uses), minus a little for each
// folder level, so of two equally good matches the nearer one comes first.

use std::collections::HashMap;
use std::io::BufRead;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering as AtOrd};
use std::time::{Duration, Instant};

use crossbeam_channel::{Receiver, Sender, select};
use ignore::{WalkBuilder, WalkState};
use nucleo_matcher::pattern::{CaseMatching, Normalization, Pattern};
use nucleo_matcher::{Config as MConfig, Matcher, Utf32Str};
use rayon::prelude::*;

use crate::config::Config;
use crate::listing::{self, Entry};
use crate::state::SortKey;

#[derive(Clone, Debug, PartialEq)]
pub enum Query {
    /// Nothing typed: the folder itself, sorted.
    List { dir: PathBuf },
    /// "~/Doc" or "/etc/ni": the entries of `dir` whose name matches `name`,
    /// with the typed path itself on top when it exists.
    Complete { dir: PathBuf, name: String, exact: PathBuf },
    /// Anything else: every path below `root` that matches `pattern`.
    Fuzzy { root: PathBuf, pattern: String },
}

/// A search on another machine: the command that runs a command there
/// (ssh, or adb shell for a phone on adb), and where its "/" is here.
#[derive(Clone, Debug, PartialEq)]
pub struct Remote {
    pub run: Vec<String>,
    pub root: PathBuf,
}

#[derive(Clone, Debug)]
pub struct Request {
    /// Which list asked (pane.rs).
    pub pane: usize,
    pub seq: u64,
    pub query: Query,
    pub hidden: bool,
    pub sort: SortKey,
    pub reverse: bool,
    /// Searching for a folder (to move into, say): files are left out.
    pub dirs_only: bool,
    /// The machine the query's folder is on, when it is not this one.
    pub remote: Option<Remote>,
}

pub enum Cmd {
    Search(Request),
    /// Start walking `root` now, so a search there is ready when typed.
    Prewalk { root: PathBuf, hidden: bool, remote: Option<Remote> },
    /// Files changed under these paths: walks that cover them are stale.
    Forget(Vec<PathBuf>),
}

#[derive(Clone, Debug, Default)]
pub struct Results {
    pub pane: usize,
    pub seq: u64,
    pub entries: Vec<Entry>,
    /// How many matched in all (the list keeps the best `maxResults`).
    pub matched: usize,
    /// How many paths were searched (so far, while walking).
    pub total: usize,
    pub walking: bool,
    pub fuzzy: bool,
    pub dirs_only: bool,
    /// Found on another machine: sizes and dates are not looked up for
    /// every path shown (each would be a trip over the network).
    pub remote: bool,
    pub error: Option<String>,
}

pub fn matcher_config() -> MConfig {
    MConfig::DEFAULT.match_paths()
}

pub fn parse_pattern(text: &str) -> Pattern {
    Pattern::parse(text, CaseMatching::Smart, Normalization::Smart)
}

// ------------------------------------------------------------------ walks

/// One path of a walk. Its text lives in the corpus's one big string (no
/// allocation per path: a walk of millions of paths stays small).
#[derive(Clone, Copy)]
struct Item {
    start: u32,
    len: u16,
    /// 0 for the root's own entries.
    depth: u16,
    is_dir: bool,
}

struct Corpus {
    id: u64,
    root: PathBuf,
    hidden: bool,
    /// Every path below the root ('/'-separated, no leading slash), end to
    /// end. Names that are not UTF-8 are kept lossily here and exactly in
    /// `odd`.
    text: String,
    items: Vec<Item>,
    odd: HashMap<u32, PathBuf>,
    done: bool,
    cancel: Arc<AtomicBool>,
    used: Instant,
    /// The drive the root is on: the walk did not leave it.
    dev: u64,
    /// The excluded folders this walk skipped.
    skipped: Vec<PathBuf>,
    /// Walked on another machine (its own drives are not told apart here,
    /// so only a search in this very folder uses it).
    remote: bool,
    /// Why the walk on another machine failed.
    failed: Option<String>,
}

impl Corpus {
    fn rel(&self, it: &Item) -> &str {
        &self.text[it.start as usize..it.start as usize + it.len as usize]
    }
}

/// A walk's paths in one string, as the walker threads send them.
#[derive(Default)]
struct Batch {
    text: String,
    items: Vec<Item>,
    odd: Vec<(usize, PathBuf)>,
}

enum WalkMsg {
    Batch(u64, Batch),
    Done(u64),
    Failed(u64, String),
}

/// Collects one walker thread's entries and sends them in batches; whatever
/// is left goes when the thread ends.
struct Sink {
    id: u64,
    tx: Sender<WalkMsg>,
    batch: Batch,
}

impl Sink {
    fn flush(&mut self) {
        if !self.batch.items.is_empty() {
            let _ = self.tx.send(WalkMsg::Batch(self.id, std::mem::take(&mut self.batch)));
        }
    }
}

impl Drop for Sink {
    fn drop(&mut self) {
        self.flush();
    }
}

fn exclude_names(cfg: &Config) -> globset::GlobSet {
    let mut names = globset::GlobSetBuilder::new();
    for d in &cfg.exclude_dirs {
        if let Ok(g) = globset::Glob::new(d) {
            names.add(g);
        }
    }
    names.build().unwrap_or_else(|_| globset::GlobSet::empty())
}

/// The system's own trees: never what a file dialog looks for, and the
/// store alone holds millions of files.
const SYSTEM_TREES: &[&str] = &["/proc", "/sys", "/dev", "/run", "/nix/store", "/nix/var"];

/// Excluded folders count only below the root: a search started inside one
/// does look there.
fn skipped_below(cfg: &Config, root: &Path) -> Vec<PathBuf> {
    cfg.exclude_paths
        .iter()
        .map(String::as_str)
        .chain(SYSTEM_TREES.iter().copied())
        .map(PathBuf::from)
        .filter(|p| p != root && p.starts_with(root))
        .collect()
}

fn device(p: &Path) -> u64 {
    use std::os::unix::fs::MetadataExt;
    std::fs::metadata(p).map(|m| m.dev()).unwrap_or(0)
}

fn walk(id: u64, root: PathBuf, hidden: bool, cfg: Arc<Config>, cancel: Arc<AtomicBool>, tx: Sender<WalkMsg>) {
    let names = exclude_names(&cfg);
    let excluded = skipped_below(&cfg, &root);
    let threads = std::thread::available_parallelism()
        .map(|n| n.get().clamp(2, 8))
        .unwrap_or(4);
    let mut wb = WalkBuilder::new(&root);
    wb.standard_filters(false)
        .hidden(!hidden)
        .follow_links(false)
        // A network mount below the root (rclone, sshfs) would make every
        // search slow and hammer the network; it can be searched from inside.
        .same_file_system(true)
        .threads(threads);
    if let Some(d) = cfg.max_depth {
        wb.max_depth(Some(d));
    }
    wb.filter_entry(move |e| {
        if e.depth() == 0 {
            return true;
        }
        if names.is_match(e.file_name()) {
            return false;
        }
        if !excluded.is_empty()
            && e.file_type().is_some_and(|t| t.is_dir())
            && excluded.iter().any(|p| p.as_path() == e.path())
        {
            return false;
        }
        true
    });

    let root_len = {
        let n = root.as_os_str().len();
        if root == Path::new("/") { 1 } else { n + 1 }
    };
    wb.build_parallel().run(|| {
        let mut sink = Sink { id, tx: tx.clone(), batch: Batch::default() };
        let cancel = cancel.clone();
        Box::new(move |res| {
            if cancel.load(AtOrd::Relaxed) {
                return WalkState::Quit;
            }
            let Ok(e) = res else { return WalkState::Continue };
            if e.depth() == 0 {
                return WalkState::Continue;
            }
            let bytes = e.path().as_os_str().as_bytes();
            if bytes.len() <= root_len || bytes.len() - root_len > u16::MAX as usize {
                return WalkState::Continue;
            }
            let rel = &bytes[root_len..];
            let b = &mut sink.batch;
            let start = b.text.len() as u32;
            match std::str::from_utf8(rel) {
                Ok(s) => b.text.push_str(s),
                Err(_) => {
                    b.odd.push((b.items.len(), e.path().to_path_buf()));
                    b.text.push_str(&String::from_utf8_lossy(rel));
                }
            }
            let len = (b.text.len() as u32 - start).min(u16::MAX as u32) as u16;
            b.items.push(Item {
                start,
                len,
                depth: (e.depth() - 1).min(u16::MAX as usize) as u16,
                is_dir: e.file_type().is_some_and(|t| t.is_dir()),
            });
            if b.items.len() >= 2048 {
                sink.flush();
            }
            WalkState::Continue
        })
    });
    let _ = tx.send(WalkMsg::Done(id));
}

/// The same walk on another machine: `find` there, over SSH or adb, leaving out
/// what the walk here leaves out. Each line it prints is "d" (a folder) or
/// "f" (anything else), then the path below the root ("./a/b"). Only POSIX
/// find and printf are used: the phone's toybox has them too.
fn walk_remote(id: u64, root: PathBuf, remote: Remote, hidden: bool, cfg: Arc<Config>, cancel: Arc<AtomicBool>, tx: Sender<WalkMsg>) {
    use crate::util::sh_quote;
    let there = match root.strip_prefix(&remote.root) {
        Ok(rel) => Path::new("/").join(rel),
        Err(_) => {
            let _ = tx.send(WalkMsg::Failed(id, "not on that machine".into()));
            return;
        }
    };
    let mut prune: Vec<String> = cfg.exclude_dirs.iter().map(|n| format!("-name {}", sh_quote(n))).collect();
    if !hidden {
        prune.push("! -path . -name '.*'".into());
    }
    if cfg.max_depth.is_none() {
        for t in SYSTEM_TREES.iter().map(Path::new).filter(|t| *t != there && t.starts_with(&there)) {
            let rel = t.strip_prefix(&there).unwrap_or(t);
            prune.push(format!("-path {}", sh_quote(&format!("./{}", rel.display()))));
        }
    }
    let prune = if prune.is_empty() { String::new() } else { format!("\\( {} \\) -prune -o ", prune.join(" -o ")) };
    let script = format!(
        "cd {} && exec find . -xdev {prune}-type d -exec printf 'd%s\\n' {{}} + -o -exec printf 'f%s\\n' {{}} +",
        sh_quote(&there.display().to_string())
    );
    let errs = crate::machines::mount_dir().join(format!(".walk-{}-{id}.err", std::process::id()));
    let _ = std::fs::create_dir_all(crate::machines::mount_dir());
    let Ok(err_file) = std::fs::File::create(&errs) else {
        let _ = tx.send(WalkMsg::Failed(id, "cannot make a file for its errors".into()));
        return;
    };
    let Some((prog, args)) = remote.run.split_first() else {
        let _ = tx.send(WalkMsg::Failed(id, "no way to reach that machine".into()));
        return;
    };
    let mut cmd = Command::new(prog);
    cmd.args(args)
        .arg(script)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        // A file, not a pipe: the shared connection ssh may leave behind
        // would hold a pipe open.
        .stderr(Stdio::from(err_file));
    crate::util::die_with_parent(&mut cmd);
    let Ok(mut child) = cmd.spawn() else {
        let _ = std::fs::remove_file(&errs);
        let _ = tx.send(WalkMsg::Failed(id, format!("{prog} would not start")));
        return;
    };
    let names = exclude_names(&cfg);
    let mut sink = Sink { id, tx: tx.clone(), batch: Batch::default() };
    let mut seen = 0usize;
    if let Some(out) = child.stdout.take() {
        let mut reader = std::io::BufReader::with_capacity(1 << 16, out);
        let mut line = Vec::new();
        loop {
            line.clear();
            match reader.read_until(b'\n', &mut line) {
                Ok(0) | Err(_) => break,
                Ok(_) => {}
            }
            if cancel.load(AtOrd::Relaxed) {
                let _ = child.kill();
                break;
            }
            if line.last() == Some(&b'\n') {
                line.pop();
            }
            let (kind, path) = match line.split_first() {
                Some((k, rest)) => (*k, rest),
                None => continue,
            };
            let Some(rel) = path.strip_prefix(b"./") else { continue };
            if rel.is_empty() || rel.len() > u16::MAX as usize {
                continue;
            }
            // find printed the excluded names themselves (pruned below
            // them); the walk here never lists those.
            let name = rel.rsplit(|b| *b == b'/').next().unwrap_or(rel);
            if names.is_match(std::ffi::OsStr::from_bytes(name)) || (!hidden && name.first() == Some(&b'.')) {
                continue;
            }
            seen += 1;
            let b = &mut sink.batch;
            let start = b.text.len() as u32;
            match std::str::from_utf8(rel) {
                Ok(s) => b.text.push_str(s),
                Err(_) => {
                    b.odd.push((b.items.len(), root.join(std::ffi::OsStr::from_bytes(rel))));
                    b.text.push_str(&String::from_utf8_lossy(rel));
                }
            }
            let len = (b.text.len() as u32 - start).min(u16::MAX as u32) as u16;
            b.items.push(Item {
                start,
                len,
                depth: rel.iter().filter(|c| **c == b'/').count().min(u16::MAX as usize) as u16,
                is_dir: kind == b'd',
            });
            if b.items.len() >= 2048 {
                sink.flush();
            }
        }
    }
    sink.flush();
    let ok = child.wait().is_ok_and(|s| s.success());
    let text = std::fs::read_to_string(&errs).unwrap_or_default();
    let _ = std::fs::remove_file(&errs);
    // find also fails for one folder it may not read; only a walk that
    // brought nothing back has failed.
    if !ok && seen == 0 && !cancel.load(AtOrd::Relaxed) {
        let why = text.lines().map(str::trim).rfind(|l| !l.is_empty()).unwrap_or("ssh failed").to_string();
        let _ = tx.send(WalkMsg::Failed(id, why));
    }
    let _ = tx.send(WalkMsg::Done(id));
}

// ------------------------------------------------------------------ engine

/// Where a search looks: a corpus, and the part of it below `prefix` (a
/// search in a subfolder reuses the walk of a folder above it).
#[derive(Clone, Debug, PartialEq)]
struct View {
    corpus: u64,
    /// "sub/dir/", or "" for the corpus's own root.
    prefix: String,
    depth: u16,
    dirs_only: bool,
}

/// The search in progress: its matches so far, kept up to date as the walk
/// adds paths.
struct Active {
    pane: usize,
    seq: u64,
    view: View,
    text: String,
    pattern: Pattern,
    /// (score, item index): every match, best not yet picked out.
    matched: Vec<(i64, u32)>,
    scanned: usize,
    dirty: bool,
    last_emit: Instant,
}

pub struct Engine {
    cfg: Arc<Config>,
    corpora: Vec<Corpus>,
    next_id: u64,
    walk_tx: Sender<WalkMsg>,
    walk_rx: Receiver<WalkMsg>,
    out: Sender<crate::app::AppEvent>,
    /// Each list's search in progress.
    active: [Option<Active>; 2],
    names: globset::GlobSet,
}

const KEEP_CORPORA: usize = 3;

fn adjusted(score: u32, depth: u16) -> i64 {
    score as i64 * 4 - (depth.min(16) as i64) * 6
}

impl Engine {
    pub fn new(cfg: Arc<Config>, out: Sender<crate::app::AppEvent>) -> Self {
        let (walk_tx, walk_rx) = crossbeam_channel::unbounded();
        let names = exclude_names(&cfg);
        Self { cfg, corpora: Vec::new(), next_id: 1, walk_tx, walk_rx, out, active: [None, None], names }
    }

    pub fn run(mut self, cmds: Receiver<Cmd>) {
        loop {
            let wait = if self.active.iter().flatten().any(|a| a.dirty) { Duration::from_millis(30) } else { Duration::from_millis(500) };
            select! {
                recv(cmds) -> m => {
                    let Ok(first) = m else { return };
                    // Only each list's newest search matters; prewalks and
                    // forgets all count.
                    let mut pending = vec![first];
                    pending.extend(cmds.try_iter());
                    let last = |pane: usize| pending.iter().rposition(|c| matches!(c, Cmd::Search(r) if r.pane == pane));
                    let last = [last(0), last(1)];
                    for (i, c) in pending.into_iter().enumerate() {
                        match c {
                            Cmd::Search(r) if last.get(r.pane).copied().flatten() == Some(i) => self.search(r),
                            Cmd::Search(_) => {}
                            Cmd::Prewalk { root, hidden, remote } => {
                                self.view_for(&root, hidden, remote.as_ref());
                            }
                            Cmd::Forget(paths) => self.forget(&paths),
                        }
                    }
                }
                recv(self.walk_rx) -> m => {
                    if let Ok(m) = m {
                        self.on_walk(m);
                    }
                    // Take what else is waiting, but not forever: a command
                    // must still get through.
                    for _ in 0..64 {
                        match self.walk_rx.try_recv() {
                            Ok(m) => self.on_walk(m),
                            Err(_) => break,
                        }
                    }
                }
                default(wait) => {}
            }
            self.emit_if_due();
        }
    }

    /// Can the walk of `c` answer a search in `root` (below its own root)?
    /// Not when the walk left that folder out: excluded, hidden, another
    /// drive, or deeper than maxDepth.
    fn covers(&self, c: &Corpus, root: &Path, hidden: bool) -> Option<View> {
        if c.hidden != hidden || self.cfg.max_depth.is_some() || c.remote {
            return None;
        }
        let rel = root.strip_prefix(&c.root).ok()?;
        let mut prefix = String::new();
        let mut depth = 0u16;
        for part in rel.components() {
            let name = part.as_os_str();
            let s = name.to_str()?;
            if (!hidden && s.starts_with('.')) || self.names.is_match(name) {
                return None;
            }
            prefix.push_str(s);
            prefix.push('/');
            depth += 1;
        }
        if depth == 0 || c.skipped.iter().any(|p| root.starts_with(p)) || device(root) != c.dev {
            return None;
        }
        Some(View { corpus: c.id, prefix, depth, dirs_only: false })
    }

    /// The walk a search in `root` uses: its own, one from a folder above
    /// it, or a new one.
    fn view_for(&mut self, root: &Path, hidden: bool, remote: Option<&Remote>) -> View {
        if let Some(c) = self.corpora.iter_mut().find(|c| c.root == root && c.hidden == hidden && c.failed.is_none()) {
            c.used = Instant::now();
            return View { corpus: c.id, prefix: String::new(), depth: 0, dirs_only: false };
        }
        // A walk that failed (the machine was away) is tried again.
        self.corpora.retain(|c| !(c.root == root && c.hidden == hidden));
        let nearest = self
            .corpora
            .iter()
            .filter_map(|c| self.covers(c, root, hidden).map(|v| (c.root.as_os_str().len(), v)))
            .max_by_key(|(n, _)| *n)
            .map(|(_, v)| v);
        if let Some(v) = nearest {
            if let Some(c) = self.corpora.iter_mut().find(|c| c.id == v.corpus) {
                c.used = Instant::now();
            }
            return v;
        }
        let id = self.next_id;
        self.next_id += 1;
        let cancel = Arc::new(AtomicBool::new(false));
        {
            let (root, cfg, cancel, tx) = (root.to_path_buf(), self.cfg.clone(), cancel.clone(), self.walk_tx.clone());
            let remote = remote.cloned();
            std::thread::Builder::new()
                .name("walk".into())
                .spawn(move || match remote {
                    Some(r) => walk_remote(id, root, r, hidden, cfg, cancel, tx),
                    None => walk(id, root, hidden, cfg, cancel, tx),
                })
                .ok();
        }
        self.corpora.push(Corpus {
            id,
            root: root.to_path_buf(),
            hidden,
            text: String::new(),
            items: Vec::new(),
            odd: HashMap::new(),
            done: false,
            cancel,
            used: Instant::now(),
            // Asking a mount whose machine is away could wait; a walk
            // there never uses it.
            dev: if remote.is_some() { 0 } else { device(root) },
            skipped: skipped_below(&self.cfg, root),
            remote: remote.is_some(),
            failed: None,
        });
        // Keep the newest few; the corpora of the searches in progress
        // always stay.
        let active: Vec<u64> = self.active.iter().flatten().map(|a| a.view.corpus).collect();
        while self.corpora.len() > KEEP_CORPORA + 1 {
            let victim = self
                .corpora
                .iter()
                .enumerate()
                .filter(|(_, c)| !active.contains(&c.id) && c.id != id)
                .min_by_key(|(_, c)| c.used)
                .map(|(i, _)| i);
            match victim {
                Some(i) => {
                    let c = self.corpora.remove(i);
                    c.cancel.store(true, AtOrd::Relaxed);
                }
                None => break,
            }
        }
        View { corpus: id, prefix: String::new(), depth: 0, dirs_only: false }
    }

    fn forget(&mut self, paths: &[PathBuf]) {
        let mut dropped: Vec<u64> = Vec::new();
        self.corpora.retain(|c| {
            let stale = paths.iter().any(|p| p.starts_with(&c.root) || c.root.starts_with(p));
            if stale {
                c.cancel.store(true, AtOrd::Relaxed);
                dropped.push(c.id);
            }
            !stale
        });
        for a in self.active.iter_mut() {
            if a.as_ref().is_some_and(|a| dropped.contains(&a.view.corpus)) {
                *a = None;
            }
        }
    }

    fn on_walk(&mut self, m: WalkMsg) {
        match m {
            WalkMsg::Batch(id, batch) => {
                let Some(c) = self.corpora.iter_mut().find(|c| c.id == id) else { return };
                let base = c.text.len() as u32;
                let first = c.items.len();
                c.text.push_str(&batch.text);
                c.items.extend(batch.items.iter().map(|it| Item { start: it.start + base, ..*it }));
                for (i, p) in batch.odd {
                    c.odd.insert((first + i) as u32, p);
                }
                let c = self.corpora.iter().find(|c| c.id == id).unwrap();
                for a in self.active.iter_mut().flatten().filter(|a| a.view.corpus == id) {
                    let new = score_range(&a.pattern, c, &a.view, a.scanned..c.items.len());
                    a.scanned = c.items.len();
                    a.matched.extend(new);
                    a.dirty = true;
                }
            }
            WalkMsg::Failed(id, why) => {
                if let Some(c) = self.corpora.iter_mut().find(|c| c.id == id) {
                    c.failed = Some(why);
                }
                for a in self.active.iter_mut().flatten().filter(|a| a.view.corpus == id) {
                    a.dirty = true;
                }
            }
            WalkMsg::Done(id) => {
                if let Some(c) = self.corpora.iter_mut().find(|c| c.id == id) {
                    c.done = true;
                    c.text.shrink_to_fit();
                    c.items.shrink_to_fit();
                }
                // The walker threads' batches are freed by now; hand that
                // memory back instead of keeping it for a walk to come.
                unsafe {
                    libc::malloc_trim(0);
                }
                for a in self.active.iter_mut().flatten().filter(|a| a.view.corpus == id) {
                    a.dirty = true;
                }
            }
        }
    }

    fn search(&mut self, r: Request) {
        let pane = r.pane.min(1);
        match r.query.clone() {
            Query::List { dir } => {
                self.active[pane] = None;
                let res = match listing::read_dir(&dir, r.hidden) {
                    Ok(mut v) => {
                        listing::sort(&mut v, r.sort, r.reverse);
                        Results { pane, seq: r.seq, matched: v.len(), total: v.len(), entries: v, ..Default::default() }
                    }
                    Err(e) => Results { pane, seq: r.seq, error: Some(e.to_string()), ..Default::default() },
                };
                let _ = self.out.send(crate::app::AppEvent::Results(Box::new(res)));
            }
            Query::Complete { dir, name, exact } => {
                self.active[pane] = None;
                let mut res = complete(r.seq, &dir, &name, &exact, r.hidden, r.sort, r.reverse);
                res.pane = pane;
                if r.dirs_only {
                    res.entries.retain(|e| e.is_dir);
                    res.matched = res.entries.len();
                    res.dirs_only = true;
                }
                let _ = self.out.send(crate::app::AppEvent::Results(Box::new(res)));
            }
            Query::Fuzzy { root, pattern } => {
                let view = View { dirs_only: r.dirs_only, ..self.view_for(&root, r.hidden, r.remote.as_ref()) };
                let c = self.corpora.iter().find(|c| c.id == view.corpus).unwrap();
                let parsed = parse_pattern(&pattern);
                // Typing on narrows the last search: only its matches need
                // scoring again. (A "!" atom gets wider as it grows, so it
                // starts over.)
                let narrowing = self.active[pane].as_ref().is_some_and(|a| {
                    a.view == view
                        && !a.text.is_empty()
                        && pattern.starts_with(&a.text)
                        && !a.text.contains('!')
                        && !a.text.ends_with('\\')
                });
                let matched = if narrowing {
                    let a = self.active[pane].as_ref().unwrap();
                    let idx: Vec<u32> = a.matched.iter().map(|&(_, i)| i).collect();
                    let mut m = score_indices(&parsed, c, &view, &idx);
                    m.extend(score_range(&parsed, c, &view, a.scanned..c.items.len()));
                    m
                } else {
                    score_range(&parsed, c, &view, 0..c.items.len())
                };
                self.active[pane] = Some(Active {
                    pane,
                    seq: r.seq,
                    view,
                    text: pattern,
                    pattern: parsed,
                    matched,
                    scanned: c.items.len(),
                    dirty: true,
                    last_emit: Instant::now() - Duration::from_secs(1),
                });
                self.emit_if_due();
            }
        }
    }

    fn emit_if_due(&mut self) {
        for pane in 0..self.active.len() {
            self.emit_pane(pane);
        }
    }

    fn emit_pane(&mut self, pane: usize) {
        let Some(a) = self.active[pane].as_mut() else { return };
        if !a.dirty {
            return;
        }
        let Some(c) = self.corpora.iter().find(|c| c.id == a.view.corpus) else { return };
        // While walking, a few updates a second are plenty.
        if !c.done && a.last_emit.elapsed() < Duration::from_millis(120) {
            return;
        }
        a.dirty = false;
        a.last_emit = Instant::now();
        let keep = self.cfg.max_results.max(50);
        let skip = a.view.prefix.len();
        let cmp = |x: &(i64, u32), y: &(i64, u32)| {
            let (ix, iy) = (&c.items[x.1 as usize], &c.items[y.1 as usize]);
            y.0.cmp(&x.0)
                .then_with(|| ix.depth.cmp(&iy.depth))
                .then_with(|| ix.len.cmp(&iy.len))
                .then_with(|| x.1.cmp(&y.1))
        };
        if a.matched.len() > keep {
            a.matched.select_nth_unstable_by(keep - 1, cmp);
        }
        let n = a.matched.len().min(keep);
        let mut top: Vec<(i64, u32)> = a.matched[..n].to_vec();
        top.sort_unstable_by(cmp);
        let entries = top
            .iter()
            .map(|&(_, i)| {
                let it = &c.items[i as usize];
                let full = c.rel(it);
                let rel = &full[skip.min(full.len())..];
                let path = c.odd.get(&i).cloned().unwrap_or_else(|| c.root.join(full));
                let name = rel.rsplit('/').next().unwrap_or(rel).to_string();
                Entry { path, name, rel: Some(rel.to_string()), is_dir: it.is_dir, meta: None }
            })
            .collect();
        let total = if skip == 0 {
            c.items.len()
        } else {
            // Only what is below the subfolder counts.
            c.items.iter().filter(|it| c.rel(it).starts_with(&a.view.prefix)).count()
        };
        let res = Results {
            pane: a.pane,
            seq: a.seq,
            entries,
            matched: a.matched.len(),
            total,
            walking: !c.done,
            fuzzy: true,
            dirs_only: a.view.dirs_only,
            remote: c.remote,
            error: c.failed.clone(),
        };
        let _ = self.out.send(crate::app::AppEvent::Results(Box::new(res)));
    }
}

/// The part of an item a search in `view` matches: below the view's
/// folder (None when the item is not below it).
fn in_view<'a>(c: &'a Corpus, it: &Item, view: &View) -> Option<(&'a str, u16)> {
    if view.dirs_only && !it.is_dir {
        return None;
    }
    let rel = c.rel(it);
    if view.prefix.is_empty() {
        return Some((rel, it.depth));
    }
    let rest = rel.strip_prefix(view.prefix.as_str())?;
    if rest.is_empty() {
        return None;
    }
    Some((rest, it.depth.saturating_sub(view.depth)))
}

fn score_range(pattern: &Pattern, c: &Corpus, view: &View, range: std::ops::Range<usize>) -> Vec<(i64, u32)> {
    if range.is_empty() {
        return Vec::new();
    }
    let start = range.start;
    c.items[range]
        .par_chunks(8192)
        .enumerate()
        .flat_map_iter(|(ci, chunk)| {
            let mut m = Matcher::new(matcher_config());
            let mut buf = Vec::new();
            let base = start + ci * 8192;
            let mut out = Vec::new();
            for (j, it) in chunk.iter().enumerate() {
                let Some((text, depth)) = in_view(c, it, view) else { continue };
                if let Some(s) = pattern.score(Utf32Str::new(text, &mut buf), &mut m) {
                    out.push((adjusted(s, depth), (base + j) as u32));
                }
            }
            out
        })
        .collect()
}

fn score_indices(pattern: &Pattern, c: &Corpus, view: &View, idx: &[u32]) -> Vec<(i64, u32)> {
    idx.par_chunks(8192)
        .flat_map_iter(|chunk| {
            let mut m = Matcher::new(matcher_config());
            let mut buf = Vec::new();
            let mut out = Vec::new();
            for &i in chunk {
                let Some((text, depth)) = in_view(c, &c.items[i as usize], view) else { continue };
                if let Some(s) = pattern.score(Utf32Str::new(text, &mut buf), &mut m) {
                    out.push((adjusted(s, depth), i));
                }
            }
            out
        })
        .collect()
}

/// A typed path: `dir`'s entries matching `name`, the exact one first.
fn complete(seq: u64, dir: &Path, name: &str, exact: &Path, hidden: bool, sort: SortKey, reverse: bool) -> Results {
    let show_hidden = hidden || name.starts_with('.');
    let mut v = match listing::read_dir(dir, show_hidden) {
        Ok(v) => v,
        Err(e) => return Results { seq, error: Some(e.to_string()), ..Default::default() },
    };
    let total = v.len();
    if name.is_empty() {
        listing::sort(&mut v, sort, reverse);
        return Results { seq, matched: v.len(), total, entries: v, ..Default::default() };
    }
    let pattern = parse_pattern(name);
    let mut m = Matcher::new(matcher_config());
    let mut buf = Vec::new();
    let mut scored: Vec<(u32, Entry)> = v
        .into_iter()
        .filter_map(|e| {
            let s = pattern.score(Utf32Str::new(&e.name, &mut buf), &mut m)?;
            Some((s, e))
        })
        .collect();
    scored.sort_by(|a, b| {
        let ea = a.1.path == exact;
        let eb = b.1.path == exact;
        eb.cmp(&ea)
            .then_with(|| b.0.cmp(&a.0))
            .then_with(|| crate::util::natural_cmp(&a.1.name, &b.1.name))
    });
    let entries: Vec<Entry> = scored.into_iter().map(|(_, e)| e).collect();
    Results { seq, matched: entries.len(), total, entries, ..Default::default() }
}

/// The match positions in `text` (char indices), for highlighting.
pub fn indices(pattern: &Pattern, text: &str, m: &mut Matcher) -> Vec<u32> {
    let mut buf = Vec::new();
    let mut idx = Vec::new();
    pattern.indices(Utf32Str::new(text, &mut buf), m, &mut idx);
    idx.sort_unstable();
    idx.dedup();
    idx
}

#[cfg(test)]
mod tests {
    use super::*;

    fn corpus(paths: &[&str]) -> Corpus {
        let mut c = Corpus {
            id: 1,
            root: PathBuf::from("/r"),
            hidden: false,
            text: String::new(),
            items: Vec::new(),
            odd: HashMap::new(),
            done: true,
            cancel: Arc::new(AtomicBool::new(false)),
            used: Instant::now(),
            dev: 0,
            skipped: Vec::new(),
            remote: false,
            failed: None,
        };
        for p in paths {
            let start = c.text.len() as u32;
            c.text.push_str(p);
            c.items.push(Item { start, len: p.len() as u16, depth: p.matches('/').count() as u16, is_dir: false });
        }
        c
    }

    fn best_in(query: &str, paths: &[&str], prefix: &str) -> Vec<String> {
        let c = corpus(paths);
        let view = View { corpus: 1, prefix: prefix.into(), depth: prefix.matches('/').count() as u16, dirs_only: false };
        let p = parse_pattern(query);
        let mut m = score_range(&p, &c, &view, 0..c.items.len());
        m.sort_by(|x, y| {
            let (ix, iy) = (&c.items[x.1 as usize], &c.items[y.1 as usize]);
            y.0.cmp(&x.0).then_with(|| ix.depth.cmp(&iy.depth)).then_with(|| ix.len.cmp(&iy.len))
        });
        m.iter().map(|&(_, i)| c.rel(&c.items[i as usize]).to_string()).collect()
    }

    fn best(query: &str, paths: &[&str]) -> Vec<String> {
        best_in(query, paths, "")
    }

    #[test]
    fn docmy_finds_documents_myfile() {
        let r = best(
            "docmy",
            &["Downloads/x.pdf", "Documents/myfile/report.txt", "Documents/myfile", "Music/doc.mp3", "random"],
        );
        assert_eq!(r[0], "Documents/myfile");
        assert_eq!(r[1], "Documents/myfile/report.txt");
        assert!(!r.contains(&"random".to_string()));
    }

    #[test]
    fn nearer_first_on_equal_matches() {
        let r = best("notes", &["a/b/c/notes.txt", "notes.txt", "a/notes.txt"]);
        assert_eq!(r, vec!["notes.txt", "a/notes.txt", "a/b/c/notes.txt"]);
    }

    #[test]
    fn smart_case_and_atoms() {
        let r = best("rep .pdf$", &["Docs/report.pdf", "Docs/report.txt", "Docs/rep.pdf.bak"]);
        assert_eq!(r, vec!["Docs/report.pdf"]);
        let r = best("Rep", &["Docs/report.pdf", "Docs/Report.pdf"]);
        assert_eq!(r, vec!["Docs/Report.pdf"]);
    }

    #[test]
    fn a_subfolder_view_matches_only_below_it() {
        // "docs" is in the folder's own name: searching inside it must not
        // match on that.
        let paths = ["docs", "docs/a.txt", "docs/sub/b.txt", "other/docs.txt"];
        assert_eq!(best_in("docs", &paths, "docs/"), Vec::<String>::new());
        assert_eq!(best_in("b", &paths, "docs/"), vec!["docs/sub/b.txt"]);
    }
}
