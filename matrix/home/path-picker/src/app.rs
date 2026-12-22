// app — the picker's state, and what every key does.
//
// One thread runs this: keys, search results, previews, video frames,
// thumbnails, machines answering and devices listed all arrive as
// AppEvents, and each changes the state; the screen is drawn from the state
// (ui.rs) whenever it changed. Copies, moves and deletes run as jobs, in
// processes of their own (jobs.rs), read from their files on each tick.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crossbeam_channel::Sender;
use crossterm::event::{Event, KeyCode, KeyEventKind, MouseButton, MouseEventKind};
use ratatui::layout::Rect;

use crate::config::{Config, Goal, Theme};
use crate::devices::{self, DevKind, Device};
use crate::fct::{self, Fct, Record};
use crate::graphics::{Fit, Kitty, Picture, Protocol, Tiles};
use crate::input::LineEdit;
use crate::jobs::{self, Job, JobKind};
use crate::keys::Key;
use crate::listing::{Entry, Meta};
use crate::machines::{self, Link, Machine, Route};
use crate::ops::{self, OpKind};
use crate::pane::Pane;
use crate::player::{Frame, Player};
use crate::preview::{self, Cache, Preview};
use crate::search::{Cmd, Query, Remote, Request, Results};
use crate::state::Saved;
use crate::tasks::{Kind, Tasks, into_itself};
use crate::thumbs::Thumbs;
use crate::util::{file_name, normalize, tilde};

pub enum AppEvent {
    Input(Event),
    InputClosed,
    Results(Box<Results>),
    Preview(Box<preview::Done>),
    Frame(Box<Frame>),
    /// A tile's thumbnail is made (None: that file has none).
    Thumb { key: String, picture: Option<Box<Picture>> },
    /// A job's worker could not be started.
    JobNotStarted { id: String, error: String },
    MountSpace { seq: u64, point: PathBuf, space: Option<(u64, u64)> },
    /// A machine was asked whether it answers; `mounted` is how the mount
    /// an earlier picker left is reached; `faster`: a phone is connected a
    /// faster way than its mount goes (plugged in, or adb reaches it).
    Probed { machine: usize, link: Link, mounted: Option<Route>, faster: bool },
    /// Opening a machine ended: how it is reached, and its home when it was
    /// asked.
    Connected { machine: usize, result: Result<(Route, Option<PathBuf>), String> },
    /// What is plugged into a machine, for alt+p.
    Devices { seq: u64, machine: usize, result: Result<Vec<Device>, String> },
    /// A device was mounted: its machine, and the path there to open.
    DeviceOpen { result: Result<(usize, PathBuf), String> },
    /// A device was unmounted: its name.
    DeviceGone { result: Result<String, String> },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Level {
    Info,
    Ok,
    Warn,
    Error,
}

pub struct Message {
    pub text: String,
    pub level: Level,
    pub at: Instant,
}

/// One row of the places (alt+⇧s): an alias.
#[derive(Clone, Debug, PartialEq)]
pub struct PlaceRow {
    pub name: String,
    /// "/path" here, "machine:/path" on another machine.
    pub place: String,
    /// Set in Nix (pathPicker.aliases): not changed here.
    pub nix: bool,
}

pub enum Popup {
    /// `moved`: the user moved the cursor, so it stays on its row as other
    /// machines' rows come in.
    Devices { rows: Vec<Device>, cursor: usize, moved: bool, seq: u64, waiting: Vec<usize>, failed: Vec<(usize, String)>, busy: Option<String> },
    Places { rows: Vec<PlaceRow>, cursor: usize, filter: LineEdit },
}

/// How the last frame laid out a list's tiles.
#[derive(Clone, Copy, Default, Debug)]
pub struct Grid {
    /// Tiles in a row, and rows that fit.
    pub cols: usize,
    pub rows: usize,
    /// The first tile's corner, and one tile's size.
    pub x: u16,
    pub y: u16,
    pub w: u16,
    pub h: u16,
}

/// Where the last frame put things: for the mouse, and for pictures.
#[derive(Clone, Copy, Default, Debug)]
pub struct Areas {
    /// Each list's entries (below its search box).
    pub lists: [Rect; 2],
    /// Each list's tiles, when it shows tiles.
    pub grids: [Option<Grid>; 2],
    pub preview: Rect,
    pub tasks: Rect,
    pub tasks_first: usize,
    pub machines: Rect,
    pub machines_first: usize,
    pub places: Rect,
    pub places_first: usize,
    pub selection: Rect,
    pub selection_first: usize,
    pub popup: Option<Rect>,
    pub picture: Option<Rect>,
}

#[derive(Default)]
pub struct PreviewState {
    /// What the pane shows (it may be for the last file while the new one
    /// loads, which is better than flashing empty).
    pub shown: Option<Arc<Preview>>,
    pub wanted: Option<PathBuf>,
    pub seq: u64,
    pub due: Option<Instant>,
    pub scroll: u16,
    pub frame: Option<Picture>,
    pub frame_pos: (usize, f64),
    pub requested_fit: Option<Fit>,
}

pub struct App {
    pub cfg: Arc<Config>,
    pub theme: Theme,
    pub saved: Saved,
    pub machines: Vec<Machine>,
    /// How each machine is doing (the Machines panel).
    pub links: Vec<Link>,
    /// How ssh reaches each machine: the network, or the phone's cable.
    routes: Vec<Route>,
    pub panes: [Pane; 2],
    /// The list the keys go to (tab switches, when both show).
    pub active: usize,
    pub selection: Vec<PathBuf>,
    /// Whether each selected path is a folder: asked once, not on every
    /// frame (on another machine each ask is a trip over the network).
    pub sel_dirs: HashMap<PathBuf, bool>,
    pub sel_cursor: usize,
    pub tasks: Tasks,
    pub popup: Option<Popup>,
    pub message: Option<Message>,
    pub preview: PreviewState,
    pub player: Option<Player>,
    pub thumbs: Thumbs,
    pub proto: Protocol,
    pub cell: (u16, u16),
    pub kitty: Kitty,
    pub tiles: Tiles,
    pub areas: Areas,
    pub meta_cache: HashMap<PathBuf, Meta>,
    pub result: Option<Vec<PathBuf>>,
    pub quit: bool,
    pub frame_count: u64,
    search_tx: Sender<Cmd>,
    preview_tx: Sender<preview::Request>,
    preview_latest: Arc<AtomicU64>,
    pub preview_cache: Arc<Mutex<Cache>>,
    tx: Sender<AppEvent>,
    /// Each running job's task.
    jobs: HashMap<String, u64>,
    last_jobs: Instant,
    /// Where renames are logged for fct (jobs log themselves).
    fct: Option<Fct>,
    last_click: Option<(Instant, u16, u16)>,
    last_dir_check: Instant,
    last_probe: Instant,
    /// Where each machine was left this time: it opens there again.
    last_dirs: HashMap<usize, PathBuf>,
    /// When each phone was last opened again a faster way (switch_faster).
    switch_tried: HashMap<usize, Instant>,
    /// alt+e lately: the machine it went to, and when. Pressed again soon,
    /// it goes on from there, so a machine that does not answer is passed.
    ring: Option<(usize, Instant)>,
    title: String,
    pub mounts_seq: u64,
}

pub struct Channels {
    pub search: Sender<Cmd>,
    pub preview: Sender<preview::Request>,
    pub preview_latest: Arc<AtomicU64>,
    pub preview_cache: Arc<Mutex<Cache>>,
    pub events: Sender<AppEvent>,
}

/// Where the dialog opens (main.rs works it out).
pub struct Start {
    /// The folder it opens in, unless `last` is set; and where it goes when
    /// `last` does not open.
    pub dir: PathBuf,
    /// Where the last pick was, when the dialog opens there: a folder, or a
    /// file (its folder, with the file in focus), maybe on another machine
    /// (that machine opens first).
    pub last: Option<PathBuf>,
    /// For a save, the name the app suggested.
    pub name: String,
}

const SPINNER: [&str; 10] = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"];

pub fn spinner(n: u64) -> &'static str {
    SPINNER[(n / 2) as usize % SPINNER.len()]
}

/// Where typed paths start on a machine: its "/" and its home, as paths
/// here.
#[derive(Clone, Debug, PartialEq)]
pub struct Ctx {
    pub root: PathBuf,
    pub home: PathBuf,
}

/// A path typed on the machine `ctx` is for: "/x" from its "/", "~/x" from
/// its home, anything else from `cwd`. Never above its "/".
pub fn typed_path(t: &str, cwd: &Path, ctx: &Ctx) -> PathBuf {
    let raw = if t == "~" {
        ctx.home.clone()
    } else if let Some(r) = t.strip_prefix("~/") {
        ctx.home.join(r)
    } else if let Some(r) = t.strip_prefix('/') {
        ctx.root.join(r)
    } else {
        cwd.join(t)
    };
    let n = normalize(&raw);
    if n.starts_with(&ctx.root) { n } else { ctx.root.clone() }
}

/// What the search box means: a path, an alias and words, or words.
pub fn parse_query(q: &str, cwd: &Path, ctx: &Ctx, aliases: &BTreeMap<String, PathBuf>) -> (Query, Option<(String, PathBuf)>) {
    let t = q.trim_start();
    if t.is_empty() {
        return (Query::List { dir: cwd.to_path_buf() }, None);
    }
    if t.starts_with('/') || t == "~" || t.starts_with("~/") {
        let full = typed_path(t, cwd, ctx);
        let (dir, name) = if t.ends_with('/') || full == ctx.root {
            (full.clone(), String::new())
        } else {
            (full.parent().map(Path::to_path_buf).unwrap_or_else(|| ctx.root.clone()), file_name(&full))
        };
        return (Query::Complete { dir, name, exact: full }, None);
    }
    if let Some((first, rest)) = t.split_once(' ')
        && let Some(root) = aliases.get(first)
    {
        let alias = Some((first.to_string(), root.clone()));
        let rest = rest.trim();
        if rest.is_empty() {
            return (Query::List { dir: root.clone() }, alias);
        }
        return (Query::Fuzzy { root: root.clone(), pattern: rest.to_string() }, alias);
    }
    (Query::Fuzzy { root: cwd.to_path_buf(), pattern: t.to_string() }, None)
}

impl App {
    pub fn new(cfg: Arc<Config>, goal: Goal, start: Start, saved: Saved, proto: Protocol, ch: Channels, machines: Vec<Machine>) -> App {
        let theme = Theme::from_hex(&cfg.theme);
        let mut tasks = Tasks::default();
        match goal {
            Goal::Open { multiple } => {
                tasks.push(Kind::Open { multiple }, None, true);
            }
            Goal::Folder { multiple } => {
                tasks.push(Kind::Folder { multiple }, None, true);
            }
            Goal::Save => {
                let g = tasks.push(Kind::SaveFolder, None, true);
                let n = tasks.push(Kind::SaveName, Some(g), false);
                if let Some(t) = tasks.get_mut(n) {
                    t.field = LineEdit::with(&start.name);
                    t.field.cursor_before_extension();
                }
            }
        }
        let links = machines.iter().map(|m| if m.local { Link::Here } else { Link::Unknown }).collect();
        let routes = vec![Route::Network; machines.len()];
        let local = machines.iter().position(|m| m.local).unwrap_or(0);
        let starts_here = machines::which(&machines, &start.dir) == local;
        let thumbs = Thumbs::new(3, ch.events.clone());
        let mut app = App {
            cfg,
            theme,
            saved,
            machines,
            links,
            routes,
            panes: [Pane::new(local, start.dir.clone()), Pane::new(local, start.dir.clone())],
            active: 0,
            selection: Vec::new(),
            sel_dirs: HashMap::new(),
            sel_cursor: 0,
            tasks,
            popup: None,
            message: None,
            preview: PreviewState::default(),
            player: None,
            thumbs,
            proto,
            cell: crate::graphics::cell_size(),
            kitty: Kitty::default(),
            tiles: Tiles::default(),
            areas: Areas::default(),
            meta_cache: HashMap::new(),
            result: None,
            quit: false,
            frame_count: 0,
            search_tx: ch.search,
            preview_tx: ch.preview,
            preview_latest: ch.preview_latest,
            preview_cache: ch.preview_cache,
            tx: ch.events,
            jobs: HashMap::new(),
            last_jobs: Instant::now(),
            fct: None,
            last_click: None,
            last_dir_check: Instant::now(),
            last_probe: Instant::now(),
            last_dirs: HashMap::new(),
            switch_tried: HashMap::new(),
            ring: None,
            title: String::new(),
            mounts_seq: 0,
        };
        app.fct = Fct::new(&app.cfg);
        app.probe_all();
        for i in app.shown_panes() {
            match &start.last {
                // Where the last pick was. When it does not open (its
                // machine does not answer), the list shows start.dir
                // (on_tick).
                Some(last) => app.open_dir_in(i, last.clone()),
                None if starts_here => app.refresh_pane(i, true),
                // It starts on another machine (the app suggested a path
                // picked there before): that machine opens first.
                None => app.open_dir_in(i, start.dir.clone()),
            }
        }
        // Copies still running from an earlier picker, and how the ones
        // that ended while none was open went.
        app.poll_jobs();
        app
    }

    // ------------------------------------------------------------ helpers

    pub fn pane(&self) -> &Pane {
        &self.panes[self.active]
    }

    pub fn pane_mut(&mut self) -> &mut Pane {
        &mut self.panes[self.active]
    }

    /// The lists on screen: both when both show, else the active one.
    pub fn shown_panes(&self) -> Vec<usize> {
        if self.saved.two { vec![0, 1] } else { vec![self.active] }
    }

    fn local(&self) -> usize {
        self.machines.iter().position(|m| m.local).unwrap_or(0)
    }

    pub fn aliases(&self) -> BTreeMap<String, PathBuf> {
        let mut m = BTreeMap::new();
        for (k, v) in self.cfg.aliases.iter().chain(self.saved.aliases.iter()) {
            if let Some((_, p)) = machines::resolve(&self.machines, v) {
                m.insert(k.clone(), p);
            }
        }
        m
    }

    pub fn focused(&self) -> Option<&Entry> {
        self.pane().focused()
    }

    /// Where typed paths start on machine `m`.
    pub fn ctx(&self, m: usize) -> Ctx {
        let mach = &self.machines[m];
        Ctx { root: mach.root.clone(), home: mach.home_here() }
    }

    /// How a search on machine `m` reaches it (None: this machine).
    fn remote(&self, m: usize) -> Option<Remote> {
        let mach = &self.machines[m];
        (!mach.local).then(|| Remote { run: self.routes[m].runner(mach), root: mach.root.clone() })
    }

    pub fn say(&mut self, level: Level, text: impl Into<String>) {
        self.message = Some(Message { text: text.into(), level, at: Instant::now() });
    }

    fn save_state(&mut self) {
        if let Err(e) = self.saved.save() {
            self.say(Level::Warn, format!("could not save settings: {e}"));
        }
    }

    pub fn field_active(&self) -> bool {
        self.tasks.current().is_some_and(|t| t.kind.is_field())
    }

    /// Choosing where something goes: a search lists folders only.
    fn wants_dirs(&self) -> bool {
        self.tasks
            .current()
            .is_some_and(|t| matches!(t.kind, Kind::Folder { .. } | Kind::Move { .. } | Kind::Copy { .. }))
    }

    /// Is this selected path a folder?
    pub fn sel_is_dir(&self, p: &Path) -> bool {
        self.sel_dirs.get(p).copied().unwrap_or(false)
    }

    fn sel_add(&mut self, p: PathBuf, is_dir: bool) {
        if !self.selection.contains(&p) {
            self.sel_dirs.insert(p.clone(), is_dir);
            self.selection.push(p);
        }
    }

    /// A selected path got a new name (renamed, moved).
    fn sel_renamed(&mut self, from: &Path, to: &Path) {
        for s in self.selection.iter_mut() {
            if s == from {
                *s = to.to_path_buf();
            }
        }
        if let Some(d) = self.sel_dirs.remove(from) {
            self.sel_dirs.insert(to.to_path_buf(), d);
        }
    }

    /// Sends the search for what is typed in list `i` (or lists its folder).
    pub fn refresh_pane(&mut self, i: usize, reset: bool) {
        let aliases = self.aliases();
        let ctx = self.ctx(self.panes[i].machine);
        let dirs_only = i == self.active && self.wants_dirs();
        let (query, alias) = {
            let p = &self.panes[i];
            parse_query(p.query.text(), &p.cwd, &ctx, &aliases)
        };
        let root = match &query {
            Query::List { dir } | Query::Complete { dir, .. } => dir.clone(),
            Query::Fuzzy { root, .. } => root.clone(),
        };
        // An alias may point to another machine.
        let m = machines::which(&self.machines, &root);
        let open = self.links[m].is_open();
        let remote = self.remote(m);
        let (hidden, sort, reverse) = (self.saved.hidden, self.saved.sort, self.saved.reverse);
        let name = self.machines[m].name.clone();
        let p = &mut self.panes[i];
        p.seq += 1;
        p.alias_in_use = alias;
        if reset {
            p.moved = false;
        }
        p.dirs_only = dirs_only;
        if !open {
            // That machine opens first; the search runs once it has.
            p.awaits = Some(m);
            p.results = Results { pane: i, seq: p.seq, error: Some(format!("opening {name}…")), ..Default::default() };
            self.connect(m);
            return;
        }
        p.awaits = None;
        // Watched for changes (a download landing) here only: asking another
        // machine every second would cost a trip each time.
        p.dir_stamp = if remote.is_none() { std::fs::metadata(&p.cwd).ok().and_then(|m| m.modified().ok()) } else { None };
        let _ = self.search_tx.send(Cmd::Search(Request { pane: i, seq: p.seq, query, hidden, sort, reverse, dirs_only, remote }));
    }

    /// The active list's search.
    pub fn refresh(&mut self, reset: bool) {
        self.refresh_pane(self.active, reset);
    }

    fn files_changed(&mut self, paths: Vec<PathBuf>) {
        self.preview_cache.lock().unwrap().clear();
        self.meta_cache.clear();
        let _ = self.search_tx.send(Cmd::Forget(paths));
        for i in self.shown_panes() {
            if self.machines[self.panes[i].machine].local {
                self.panes[i].prewalk_due = Some(Instant::now() + Duration::from_millis(300));
            }
            self.refresh_pane(i, false);
        }
    }

    pub fn open_dir(&mut self, path: PathBuf) {
        self.open_dir_in(self.active, path);
    }

    /// Shows `path` in list `i`: a folder as it is, a file in its folder
    /// with the file in focus. A machine not open yet opens first.
    pub fn open_dir_in(&mut self, i: usize, path: PathBuf) {
        let m = machines::which(&self.machines, &path);
        if !self.links[m].is_open() {
            self.panes[i].pending = Some((m, path));
            self.connect(m);
            return;
        }
        let (dir, focus) = match std::fs::metadata(&path) {
            Ok(meta) if meta.is_dir() => (path, None),
            Ok(_) if path.parent().is_some_and(Path::is_dir) => (path.parent().unwrap().to_path_buf(), Some(path.clone())),
            Err(e) if e.kind() == std::io::ErrorKind::PermissionDenied => {
                self.panes[i].pending = None;
                self.say(Level::Error, format!("may not open {}", tilde(&path)));
                return;
            }
            _ => {
                self.panes[i].pending = None;
                self.say(Level::Error, format!("not found: {}", tilde(&path)));
                return;
            }
        };
        self.last_dirs.insert(m, dir.clone());
        let local = self.machines[m].local;
        let p = &mut self.panes[i];
        p.pending = None;
        p.machine = m;
        p.cwd = dir;
        p.query.clear();
        p.cursor = 0;
        p.first = 0;
        p.focus_after = focus;
        // A search here is ready before it is typed; on another machine the
        // walk waits until a search wants it (it goes over the network).
        p.prewalk_due = local.then(|| Instant::now() + Duration::from_millis(400));
        self.refresh_pane(i, true);
    }

    fn up(&mut self) {
        let (m, cwd) = (self.pane().machine, self.pane().cwd.clone());
        if cwd == self.machines[m].root {
            let name = self.machines[m].name.clone();
            self.say(Level::Info, format!("this is the top of {name}"));
            return;
        }
        if let Some(parent) = cwd.parent().map(Path::to_path_buf) {
            self.open_dir(parent);
            self.pane_mut().focus_after = Some(cwd);
        }
    }

    fn set_cursor(&mut self, c: usize) {
        let p = self.pane_mut();
        if c != p.cursor {
            p.cursor = c;
            p.moved = true;
            self.focus_changed();
        }
    }

    fn move_cursor(&mut self, delta: isize) {
        let n = self.pane().results.entries.len();
        if n == 0 {
            return;
        }
        let c = (self.pane().cursor as isize + delta).clamp(0, n as isize - 1) as usize;
        self.set_cursor(c);
    }

    /// The active list's tiles, when it shows tiles.
    pub fn grid(&self) -> Option<Grid> {
        if self.saved.tiles { self.areas.grids[self.active] } else { None }
    }

    /// Up or down a row: of tiles, or one entry in the list.
    fn move_row(&mut self, rows: isize) {
        let cols = self.grid().map(|g| g.cols.max(1)).unwrap_or(1) as isize;
        self.move_cursor(rows * cols);
    }

    fn page(&self) -> isize {
        match self.grid() {
            Some(g) => g.rows.max(1) as isize,
            None => (self.areas.lists[self.active].height.max(2) as isize) - 1,
        }
    }

    pub fn focus_changed(&mut self) {
        let want = self.focused().map(|e| e.path.clone());
        if want != self.preview.wanted {
            self.preview.wanted = want;
            self.preview.scroll = 0;
            self.preview.due = Some(Instant::now() + Duration::from_millis(70));
            if self.player.as_ref().is_some_and(|p| Some(&p.media.path) != self.preview.wanted.as_ref()) {
                self.player = None;
                self.preview.frame = None;
            }
        }
    }

    /// The pane's inside and the cell size: what pictures are made for.
    pub fn preview_fit(&self) -> Fit {
        let a = self.areas.preview;
        Fit {
            cols: a.width.max(4),
            rows: a.height.max(4),
            cell_w: self.cell.0,
            cell_h: self.cell.1,
            proto_kitty: self.proto == Protocol::Kitty,
        }
    }

    fn request_preview(&mut self) {
        self.preview.due = None;
        let Some(path) = self.preview.wanted.clone() else {
            self.preview.shown = None;
            return;
        };
        if !self.saved.preview || self.saved.two || self.areas.preview.width < 8 {
            return;
        }
        self.preview.seq += 1;
        self.preview_latest.store(self.preview.seq, Ordering::Relaxed);
        let fit = self.preview_fit();
        self.preview.requested_fit = Some(fit);
        let _ = self.preview_tx.send(preview::Request {
            seq: self.preview.seq,
            path,
            fit,
            hidden: self.saved.hidden,
            theme: self.theme,
        });
    }

    fn start_player(&mut self) {
        self.player = None;
        self.preview.frame = None;
        let Some(p) = self.preview.shown.clone() else { return };
        let Some(media) = p.media.clone() else { return };
        if Some(&media.path) != self.preview.wanted.as_ref() || !self.saved.preview || self.saved.two {
            return;
        }
        let fit = self.preview_fit();
        self.player = Some(Player::start(media, self.preview.seq, fit, self.saved.sound, self.tx.clone()));
    }

    fn title_now(&self) -> String {
        let t = self.tasks.current().map(|t| t.label()).unwrap_or_else(|| "Finishing".into());
        format!("{t} — file picker")
    }

    pub fn take_title(&mut self) -> Option<String> {
        let t = self.title_now();
        if t != self.title {
            self.title = t.clone();
            Some(t)
        } else {
            None
        }
    }

    /// Closes when nothing waits for an answer. A copy, move or delete
    /// under way goes on without the window: the next picker shows it.
    fn check_done(&mut self) {
        if !self.tasks.has_waiting() {
            self.quit = true;
        }
    }

    // ------------------------------------------------------------ machines

    /// Asks every other machine whether it answers, and finds the mounts an
    /// earlier picker left (each on its own thread).
    fn probe_all(&mut self) {
        self.last_probe = Instant::now();
        for (i, m) in self.machines.iter().enumerate().filter(|(_, m)| !m.local) {
            let (m, tx) = (m.clone(), self.tx.clone());
            std::thread::Builder::new()
                .name("probe".into())
                .spawn(move || {
                    let mounted = machines::current(&m);
                    // A phone: on the cable, or adb has it over the network.
                    let best = machines::best_rank(&m);
                    let link = match &mounted {
                        // Through the cable or adb: the network says
                        // nothing about it.
                        Some(r @ (Route::Usb { .. } | Route::Adb { .. })) => {
                            if machines::still_there(&m, r, Duration::from_secs(4)) { Link::Up } else { Link::Down }
                        }
                        None if best > 1 => Link::Up,
                        _ => machines::probe(&m),
                    };
                    let faster = mounted.as_ref().is_some_and(|r| best > r.rank());
                    let _ = tx.send(AppEvent::Probed { machine: i, link, mounted, faster });
                })
                .ok();
        }
    }

    fn on_probed(&mut self, i: usize, link: Link, mounted: Option<Route>, faster: bool) {
        if matches!(self.links[i], Link::Connecting) {
            return;
        }
        match (link, mounted) {
            // Its home is still to be asked: it is opened (the mount reused,
            // or a faster way taken) when it is first wanted.
            (Link::Up, Some(_)) if self.machines[i].ask_home && !matches!(self.links[i], Link::Open { .. }) => self.links[i] = Link::Up,
            (Link::Up, Some(route)) => {
                self.links[i] = Link::Open { usb: route.cable(), adb: matches!(route, Route::Adb { .. }) };
                self.routes[i] = route;
                if faster {
                    self.switch_faster(i);
                }
            }
            (Link::Up, None) => self.links[i] = Link::Up,
            (_, Some(_)) => {
                // Gone while mounted: its mount would hold whoever touches
                // it, so it is let go.
                self.links[i] = Link::Down;
                let m = self.machines[i].clone();
                std::thread::Builder::new().name("disconnect".into()).spawn(move || machines::disconnect(&m)).ok();
            }
            (_, None) => self.links[i] = Link::Down,
        }
    }

    /// A phone open one way is connected a faster way now (it was plugged
    /// in, or adb reaches it): it is opened again that way, unless a copy
    /// is using its mount. Tried once in five minutes.
    fn switch_faster(&mut self, m: usize) {
        if self.switch_tried.get(&m).is_some_and(|t| t.elapsed() < Duration::from_secs(300)) {
            return;
        }
        if jobs::uses(&self.machines[m].root) {
            return;
        }
        self.switch_tried.insert(m, Instant::now());
        self.links[m] = Link::Connecting;
        let (machine, tx) = (self.machines[m].clone(), self.tx.clone());
        std::thread::Builder::new()
            .name("connect".into())
            .spawn(move || {
                let result = open_machine(&machine, true);
                let _ = tx.send(AppEvent::Connected { machine: m, result });
            })
            .ok();
    }

    /// Opens machine `m` (mounts it), on its own thread.
    fn connect(&mut self, m: usize) {
        if self.machines[m].local || matches!(self.links[m], Link::Connecting | Link::Open { .. }) {
            return;
        }
        self.links[m] = Link::Connecting;
        let (machine, tx) = (self.machines[m].clone(), self.tx.clone());
        std::thread::Builder::new()
            .name("connect".into())
            .spawn(move || {
                let result = open_machine(&machine, false);
                let _ = tx.send(AppEvent::Connected { machine: m, result });
            })
            .ok();
    }

    fn on_connected(&mut self, m: usize, result: Result<(Route, Option<PathBuf>), String>) {
        match result {
            Ok((route, home)) => {
                let how = match &route {
                    Route::Adb { usb: true, .. } => " through adb on the USB cable",
                    Route::Adb { usb: false, .. } => " through adb over the network",
                    Route::Usb { .. } => " through the USB cable (SSH)",
                    Route::Network => "",
                };
                self.links[m] = Link::Open { usb: route.cable(), adb: matches!(route, Route::Adb { .. }) };
                self.routes[m] = route;
                // Its home, now that it said: a list waiting to show "its
                // home" (its "/" until now) goes there.
                let before = self.machines[m].home_here();
                // Asked once: a machine that could not say keeps its "/".
                self.machines[m].ask_home = false;
                if let Some(h) = home {
                    self.machines[m].home = h;
                    machines::register(&self.machines);
                }
                let mut went = false;
                for i in 0..2 {
                    if let Some((pm, path)) = self.panes[i].pending.clone()
                        && pm == m
                    {
                        let path = if path == before { self.machines[m].home_here() } else { path };
                        self.open_dir_in(i, path);
                        went = true;
                    }
                    if self.panes[i].awaits == Some(m) {
                        self.refresh_pane(i, false);
                    }
                }
                let name = self.machines[m].name.clone();
                if went {
                    self.say(Level::Ok, format!("{name} is open{how}"));
                } else if self.shown_panes().iter().any(|&i| self.panes[i].machine == m) {
                    // Opened again a faster way while it was shown.
                    self.files_changed(vec![self.machines[m].root.clone()]);
                    self.say(Level::Ok, format!("{name}: now{how}"));
                }
            }
            Err(e) => {
                self.links[m] = Link::Failed(e.clone());
                let home = self.machines[self.local()].home_here();
                for i in 0..2 {
                    if self.panes[i].pending.as_ref().is_some_and(|(pm, _)| *pm == m) {
                        self.panes[i].pending = None;
                        // It had nowhere to be yet (it was to start there).
                        if !self.machines[m].local && self.panes[i].cwd.starts_with(&self.machines[m].root) {
                            self.open_dir_in(i, home.clone());
                        }
                    }
                    if self.panes[i].awaits == Some(m) {
                        self.panes[i].awaits = None;
                        self.panes[i].results.error = Some(e.clone());
                    }
                }
                self.say(Level::Error, e);
            }
        }
    }

    /// Shows machine `m` in the active list: where it was left this time,
    /// else its home.
    pub fn go_machine(&mut self, m: usize) {
        let dir = self.last_dirs.get(&m).cloned().unwrap_or_else(|| self.machines[m].home_here());
        self.open_dir(dir);
        if !self.links[m].is_open() {
            let name = self.machines[m].name.clone();
            self.say(Level::Info, format!("opening {name}…"));
        }
    }

    /// alt+e: the next machine (alt+⇧e: the one before).
    fn cycle_machine(&mut self, step: isize) {
        let n = self.machines.len();
        if n < 2 {
            self.say(Level::Info, "no other machines (their vault notes matrix-host-<name> list them)");
            return;
        }
        let from = match self.ring {
            Some((m, at)) if at.elapsed() < Duration::from_secs(5) => m,
            _ => self.pane().pending.as_ref().map(|(m, _)| *m).unwrap_or(self.pane().machine),
        };
        let to = (from as isize + step).rem_euclid(n as isize) as usize;
        self.ring = Some((to, Instant::now()));
        self.go_machine(to);
    }

    /// The machine list `i` shows, or is waiting to show.
    pub fn pane_machine(&self, i: usize) -> usize {
        self.panes[i].pending.as_ref().map(|(m, _)| *m).unwrap_or(self.panes[i].machine)
    }

    // ------------------------------------------------------------ lists

    /// alt+b: a second list in the preview's place, or back to one.
    fn toggle_two(&mut self) {
        self.saved.two = !self.saved.two;
        self.save_state();
        if self.saved.two {
            self.player = None;
            self.preview.frame = None;
            let o = 1 - self.active;
            // It starts where the other one is, the first time.
            if self.panes[o].seq == 0 || self.panes[o].pending.is_some() {
                let cwd = self.pane().cwd.clone();
                self.open_dir_in(o, cwd);
            } else {
                self.refresh_pane(o, false);
            }
            self.say(Level::Info, "two lists: tab goes to the other; alt+c and alt+m copy and move to it");
        } else {
            self.preview.wanted = None;
            self.focus_changed();
        }
    }

    /// tab: the other list.
    fn switch_pane(&mut self) {
        if !self.saved.two {
            self.say(Level::Info, "one list: alt+b shows a second one");
            return;
        }
        self.active = 1 - self.active;
        self.focus_changed();
    }

    fn toggle_tiles(&mut self) {
        self.saved.tiles = !self.saved.tiles;
        self.save_state();
        for p in self.panes.iter_mut() {
            p.first = 0;
        }
        self.say(Level::Info, if self.saved.tiles { "tiles: pictures load by themselves; ←/→ go along a row" } else { "list" });
    }

    // ------------------------------------------------------------ events

    pub fn on_event(&mut self, ev: AppEvent) {
        match ev {
            AppEvent::Input(e) => self.on_input(e),
            AppEvent::InputClosed => {
                self.result = None;
                self.quit = true;
            }
            AppEvent::Results(r) => self.on_results(*r),
            AppEvent::Preview(d) => {
                if d.seq == self.preview.seq && Some(&d.preview.path) == self.preview.wanted.as_ref() {
                    self.preview.shown = Some(d.preview);
                    self.start_player();
                }
            }
            AppEvent::Frame(f) => {
                if self.player.as_ref().is_some_and(|p| p.seq == f.seq) {
                    self.preview.frame_pos = (f.segment, f.at);
                    self.preview.frame = Some(f.picture);
                }
            }
            AppEvent::Thumb { key, picture } => self.thumbs.done(key, picture.map(|p| *p)),
            AppEvent::JobNotStarted { id, error } => {
                if let Some(task) = self.jobs.remove(&id) {
                    self.tasks.remove(task);
                }
                jobs::forget(&id);
                self.say(Level::Error, format!("could not start it: {error}"));
                self.check_done();
            }
            AppEvent::MountSpace { seq, point, space } => {
                let local = self.local();
                if let Some(Popup::Devices { rows, seq: g, .. }) = &mut self.popup
                    && *g == seq
                {
                    for d in rows.iter_mut().filter(|d| d.machine == local && d.path.as_ref() == Some(&point)) {
                        if let Some((total, free)) = space {
                            d.size = Some(total);
                            d.free = Some(free);
                        }
                    }
                }
            }
            AppEvent::Probed { machine, link, mounted, faster } => self.on_probed(machine, link, mounted, faster),
            AppEvent::Connected { machine, result } => self.on_connected(machine, result),
            AppEvent::Devices { seq, machine, result } => self.on_devices(seq, machine, result),
            AppEvent::DeviceOpen { result } => match result {
                Ok((m, there)) => {
                    self.popup = None;
                    let p = self.machines[m].here(&there);
                    self.say(Level::Ok, format!("opened {}", tilde(&p)));
                    self.open_dir(p);
                }
                Err(e) => {
                    if let Some(Popup::Devices { busy, .. }) = &mut self.popup {
                        *busy = None;
                    }
                    self.say(Level::Error, e);
                }
            },
            AppEvent::DeviceGone { result } => match result {
                Ok(name) => {
                    self.say(Level::Ok, format!("{name} unmounted: it can be unplugged once nothing else uses it"));
                    self.open_devices();
                }
                Err(e) => {
                    if let Some(Popup::Devices { busy, .. }) = &mut self.popup {
                        *busy = None;
                    }
                    self.say(Level::Error, e);
                }
            },
        }
    }

    fn on_results(&mut self, r: Results) {
        let i = r.pane.min(1);
        if r.seq != self.panes[i].seq {
            return;
        }
        let m = self.panes[i].machine;
        // The machine went away under its mount: let go of it, so the next
        // look opens it again instead of waiting on a dead one.
        if !self.machines[m].local
            && r.error.as_deref().is_some_and(|e| e.contains("not connected") || e.contains("os error 107"))
        {
            self.links[m] = Link::Failed("the connection was lost".into());
            let mach = self.machines[m].clone();
            std::thread::Builder::new().name("disconnect".into()).spawn(move || machines::disconnect(&mach)).ok();
        }
        let p = &mut self.panes[i];
        let keep = if p.moved { p.focused().map(|e| e.path.clone()) } else { None };
        let keep = p.focus_after.take().or(keep);
        p.results = r;
        if let Some(path) = keep
            && let Some(at) = p.results.entries.iter().position(|e| e.path == path)
        {
            p.cursor = at;
        } else if !p.moved {
            p.cursor = 0;
        }
        p.cursor = p.cursor.min(p.results.entries.len().saturating_sub(1));
        if let Some(e) = p.results.error.clone()
            && i == self.active
        {
            self.say(Level::Error, e);
        }
        if i == self.active {
            self.focus_changed();
        }
    }

    pub fn on_tick(&mut self) {
        let now = Instant::now();
        if self.preview.due.is_some_and(|d| d <= now) {
            self.request_preview();
        }
        for i in self.shown_panes() {
            if self.panes[i].prewalk_due.is_some_and(|d| d <= now) {
                self.panes[i].prewalk_due = None;
                let m = self.panes[i].machine;
                if self.machines[m].local {
                    let _ = self.search_tx.send(Cmd::Prewalk { root: self.panes[i].cwd.clone(), hidden: self.saved.hidden, remote: None });
                }
            }
        }
        if self.message.as_ref().is_some_and(|m| m.at.elapsed() > Duration::from_secs(7)) {
            self.message = None;
        }
        // A list that has listed nothing yet and waits for nothing (where
        // the last pick was did not open, or esc stopped the wait) lists the
        // folder the dialog starts in.
        for i in self.shown_panes() {
            if self.panes[i].seq == 0 && self.panes[i].pending.is_none() {
                self.refresh_pane(i, true);
            }
        }
        // The current task changed what a search is for.
        if self.wants_dirs() != self.pane().dirs_only && !self.pane().query.is_empty() {
            self.refresh(false);
        }
        // A folder that changed under us (a download landing) lists again.
        if self.last_dir_check.elapsed() > Duration::from_millis(1200) {
            self.last_dir_check = now;
            for i in self.shown_panes() {
                let p = &self.panes[i];
                if !p.query.is_empty() || !self.machines[p.machine].local || p.pending.is_some() {
                    continue;
                }
                let stamp = std::fs::metadata(&p.cwd).ok().and_then(|m| m.modified().ok());
                if stamp != p.dir_stamp {
                    self.panes[i].dir_stamp = stamp;
                    self.meta_cache.clear();
                    self.refresh_pane(i, false);
                }
            }
        }
        // How the jobs are doing, and any that another picker started.
        if self.last_jobs.elapsed() > Duration::from_millis(250) {
            self.poll_jobs();
        }
        // Machines come and go: ask again now and then.
        if self.last_probe.elapsed() > Duration::from_secs(15) {
            self.probe_all();
        }
        // The pane changed size (window resized, panels toggled): pictures
        // are made again to fit.
        if let (Some(fit), Some(_)) = (self.preview.requested_fit, &self.preview.shown) {
            let now_fit = self.preview_fit();
            if (now_fit.cols != fit.cols || now_fit.rows != fit.rows) && self.preview.due.is_none() {
                self.preview.due = Some(now + Duration::from_millis(150));
                self.preview.requested_fit = Some(now_fit);
            }
        }
    }

    pub fn animating(&self) -> bool {
        self.panes.iter().any(|p| p.results.walking)
            || self.player.is_some()
            || self.tasks.running() > 0
            || self.preview.due.is_some()
            || self.links.iter().any(|l| matches!(l, Link::Connecting))
            || matches!(&self.popup, Some(Popup::Devices { waiting, busy, .. }) if !waiting.is_empty() || busy.is_some())
    }

    fn on_input(&mut self, e: Event) {
        match e {
            Event::Key(k) if k.kind != KeyEventKind::Release => self.on_key(Key::from(&k)),
            Event::Paste(s) => {
                if let Some(Popup::Places { filter, cursor, .. }) = &mut self.popup {
                    filter.insert_str(s.trim_end_matches('\n'));
                    *cursor = 0;
                } else if self.field_active() {
                    if let Some(t) = self.tasks.current_mut() {
                        t.field.insert_str(&s);
                        t.error = None;
                    }
                } else {
                    self.pane_mut().query.insert_str(s.trim_end_matches('\n'));
                    self.refresh(true);
                }
            }
            Event::Mouse(m) => self.on_mouse(m),
            Event::Resize(_, _) => {
                self.cell = crate::graphics::cell_size();
                self.kitty.forget();
                self.tiles.forget();
            }
            _ => {}
        }
    }

    /// The entry under the mouse in list `i`.
    fn entry_at(&self, i: usize, x: u16, y: u16) -> Option<usize> {
        let p = &self.panes[i];
        let r = self.areas.lists[i];
        let n = p.results.entries.len();
        let at = match (self.saved.tiles, self.areas.grids[i]) {
            (true, Some(g)) => {
                if x < g.x || y < g.y || g.w == 0 || g.h == 0 {
                    return None;
                }
                let (col, row) = (((x - g.x) / g.w) as usize, ((y - g.y) / g.h) as usize);
                if col >= g.cols {
                    return None;
                }
                (p.first + row) * g.cols + col
            }
            _ => p.first + (y - r.y) as usize,
        };
        (at < n).then_some(at)
    }

    fn on_mouse(&mut self, m: crossterm::event::MouseEvent) {
        let (x, y) = (m.column, m.row);
        let inside = |r: Rect| x >= r.x && x < r.x + r.width && y >= r.y && y < r.y + r.height;
        let list = (0..2).find(|&i| self.shown_panes().contains(&i) && inside(self.areas.lists[i]));
        match m.kind {
            MouseEventKind::ScrollDown | MouseEventKind::ScrollUp => {
                let down = matches!(m.kind, MouseEventKind::ScrollDown);
                if inside(self.areas.preview) {
                    let d: isize = if down { 3 } else { -3 };
                    self.preview.scroll = (self.preview.scroll as isize + d).max(0) as u16;
                } else if let Some(i) = list {
                    self.active = i;
                    match self.grid() {
                        Some(_) => self.move_row(if down { 1 } else { -1 }),
                        None => self.move_cursor(if down { 3 } else { -3 }),
                    }
                }
            }
            MouseEventKind::Down(MouseButton::Left) => {
                let double = self.last_click.is_some_and(|(t, cx, cy)| t.elapsed() < Duration::from_millis(400) && cx == x && cy == y);
                self.last_click = Some((Instant::now(), x, y));
                if let Some(i) = list {
                    if i != self.active {
                        self.active = i;
                        self.focus_changed();
                    }
                    if let Some(at) = self.entry_at(i, x, y) {
                        self.set_cursor(at);
                        if double {
                            self.enter(false);
                        }
                    }
                } else if inside(self.areas.tasks) {
                    let i = self.areas.tasks_first + (y - self.areas.tasks.y) as usize;
                    if i < self.tasks.list.len() {
                        self.tasks.cursor = i;
                        if double {
                            self.switch_task();
                        }
                    }
                } else if inside(self.areas.machines) {
                    let i = self.areas.machines_first + (y - self.areas.machines.y) as usize;
                    if i < self.machines.len() {
                        self.go_machine(i);
                    }
                } else if inside(self.areas.places) {
                    let i = self.areas.places_first + (y - self.areas.places.y) as usize;
                    if let Some(r) = self.place_rows().get(i) {
                        let place = r.place.clone();
                        self.go_place(&place);
                    }
                } else if inside(self.areas.selection) {
                    let i = self.areas.selection_first + (y - self.areas.selection.y) as usize;
                    if i < self.selection.len() {
                        self.sel_cursor = i;
                    }
                }
            }
            _ => {}
        }
    }

    // ------------------------------------------------------------ keys

    fn on_key(&mut self, k: Key) {
        if self.popup.is_some() {
            self.popup_key(k);
            return;
        }
        // Tasks: ctrl.
        if k.ctrl('j') || (k.ctrl && k.code == KeyCode::Down) {
            self.tasks.cursor_move(1);
            return;
        }
        if k.ctrl('k') || (k.ctrl && k.code == KeyCode::Up) {
            self.tasks.cursor_move(-1);
            return;
        }
        if k.ctrl && k.code == KeyCode::Enter {
            self.switch_task();
            return;
        }
        if k.ctrl('c') {
            if let Some(id) = self.tasks.cursor_id() {
                self.cancel_task(id);
            }
            return;
        }
        // The picker: alt.
        if k.alt && !k.ctrl {
            self.alt_key(k);
            return;
        }
        if k.plain(KeyCode::Enter) {
            self.enter(false);
            return;
        }
        if k.plain(KeyCode::Esc) {
            self.escape();
            return;
        }
        if k.plain(KeyCode::Tab) && !k.shift && !self.field_active() {
            self.switch_pane();
            return;
        }
        let tiles = self.grid().is_some() && !self.field_active();
        match k.code {
            KeyCode::Down if k.shift => self.preview.scroll = self.preview.scroll.saturating_add(3),
            KeyCode::Up if k.shift => self.preview.scroll = self.preview.scroll.saturating_sub(3),
            KeyCode::Down if !k.ctrl => self.move_row(1),
            KeyCode::Up if !k.ctrl => self.move_row(-1),
            // Along a row of tiles (the search box keeps ctrl+←/→, home and end).
            KeyCode::Right if tiles && !k.ctrl && !k.shift => self.move_cursor(1),
            KeyCode::Left if tiles && !k.ctrl && !k.shift => self.move_cursor(-1),
            KeyCode::PageDown => {
                let n = self.page();
                self.move_row(n);
            }
            KeyCode::PageUp => {
                let n = self.page();
                self.move_row(-n);
            }
            _ => self.text_key(k),
        }
    }

    /// Typing: into the bottom field when a task uses it, else the search.
    fn text_key(&mut self, k: Key) {
        let field = self.field_active();
        // A yes/no question takes y and n.
        if field {
            let confirm = self.tasks.current().and_then(|t| t.confirm.clone());
            let is_delete = matches!(self.tasks.current().map(|t| &t.kind), Some(Kind::Delete { .. }));
            if confirm.is_some() || is_delete {
                match k.code {
                    KeyCode::Char('y') | KeyCode::Char('Y') if !k.ctrl => self.submit_field(true),
                    KeyCode::Char('n') | KeyCode::Char('N') if !k.ctrl => {
                        if is_delete {
                            if let Some(id) = self.tasks.current {
                                self.cancel_task(id);
                            }
                        } else if let Some(t) = self.tasks.current_mut() {
                            t.confirm = None;
                        }
                    }
                    _ => {}
                }
                return;
            }
        }
        let active = self.active;
        let edit = if field { self.tasks.current_mut().map(|t| &mut t.field) } else { Some(&mut self.panes[active].query) };
        let Some(edit) = edit else { return };
        if !edit_key(edit, &k) {
            return;
        }
        if field {
            if let Some(t) = self.tasks.current_mut() {
                t.error = None;
            }
        } else {
            self.refresh(true);
        }
    }

    fn alt_key(&mut self, k: Key) {
        if k.code == KeyCode::Enter {
            self.enter(true);
            return;
        }
        if k.shift {
            match k.code {
                KeyCode::Char('j') => self.sel_move(1),
                KeyCode::Char('k') => self.sel_move(-1),
                KeyCode::Char('d') => self.sel_remove(),
                KeyCode::Char('x') => {
                    let n = self.selection.len();
                    self.selection.clear();
                    self.sel_dirs.clear();
                    self.sel_cursor = 0;
                    if n > 0 {
                        self.say(Level::Info, format!("selection cleared ({n})"));
                    }
                }
                KeyCode::Char('a') => {
                    let before = self.selection.len();
                    let all: Vec<(PathBuf, bool)> = self.pane().results.entries.iter().map(|e| (e.path.clone(), e.is_dir)).collect();
                    for (p, d) in all {
                        self.sel_add(p, d);
                    }
                    let added = self.selection.len() - before;
                    self.say(Level::Info, format!("{added} added · {} selected", self.selection.len()));
                }
                KeyCode::Char('s') => self.open_places(),
                KeyCode::Char('e') => self.cycle_machine(-1),
                // alt+? (and alt+/ on a layout where / needs shift).
                KeyCode::Char('/') | KeyCode::Char('?') | KeyCode::Char('7') => self.toggle_shortcuts(),
                _ => {}
            }
            return;
        }
        match k.code {
            KeyCode::Char('j') | KeyCode::Down => self.move_row(1),
            KeyCode::Char('k') | KeyCode::Up => self.move_row(-1),
            KeyCode::Char('l') | KeyCode::Right => {
                if let Some(e) = self.focused().cloned() {
                    if e.is_dir {
                        self.open_dir(e.path);
                    } else {
                        self.say(Level::Info, "that is a file: enter picks it");
                    }
                }
            }
            KeyCode::Char('h') | KeyCode::Left => self.up(),
            KeyCode::Char('m') => self.start_transfer(OpKind::Move),
            KeyCode::Char('c') => self.start_transfer(OpKind::Copy),
            KeyCode::Char('r') => self.start_rename(),
            KeyCode::Char('d') => self.start_delete(false),
            KeyCode::Char('n') => self.start_new_folder(),
            KeyCode::Char('s') => self.start_alias(),
            KeyCode::Char('y') => self.copy_paths(),
            KeyCode::Char('a') => self.toggle_selected(),
            KeyCode::Char('p') => self.open_devices(),
            KeyCode::Char('e') => self.cycle_machine(1),
            KeyCode::Char('t') => self.toggle_tiles(),
            KeyCode::Char('b') => self.toggle_two(),
            KeyCode::Char('.') => {
                self.saved.hidden = !self.saved.hidden;
                self.save_state();
                self.say(Level::Info, if self.saved.hidden { "hidden files shown" } else { "hidden files hidden" });
                for i in self.shown_panes() {
                    self.refresh_pane(i, false);
                }
            }
            KeyCode::Char('o') => {
                self.saved.sort = self.saved.sort.next();
                self.save_state();
                self.say(Level::Info, format!("sorted by {}", self.saved.sort.label(self.saved.reverse)));
                for i in self.shown_panes() {
                    self.refresh_pane(i, false);
                }
            }
            KeyCode::Char('i') => {
                self.saved.reverse = !self.saved.reverse;
                self.save_state();
                self.say(Level::Info, format!("sorted by {}", self.saved.sort.label(self.saved.reverse)));
                for i in self.shown_panes() {
                    self.refresh_pane(i, false);
                }
            }
            KeyCode::Char('v') => {
                self.saved.preview = !self.saved.preview;
                self.save_state();
                if !self.saved.preview {
                    self.player = None;
                    self.preview.frame = None;
                    self.preview.shown = None;
                } else {
                    self.preview.wanted = None;
                    self.focus_changed();
                }
            }
            KeyCode::Char('u') => {
                self.saved.sound = !self.saved.sound;
                self.save_state();
                self.say(Level::Info, if self.saved.sound { "preview sound on" } else { "preview sound off" });
                if self.player.is_some() {
                    self.start_player();
                }
            }
            // alt+g; alt+/ too, where / is a key of its own.
            KeyCode::Char('g') | KeyCode::Char('/') => self.toggle_shortcuts(),
            _ => {}
        }
    }

    fn toggle_shortcuts(&mut self) {
        self.saved.shortcuts = !self.saved.shortcuts;
        self.save_state();
    }

    // ------------------------------------------------------------ tasks

    fn switch_task(&mut self) {
        if let Some(id) = self.tasks.cursor_id() {
            if matches!(self.tasks.get(id).map(|t| &t.kind), Some(Kind::Running { .. })) {
                self.say(Level::Info, "that one is running; ctrl+c cancels it");
                return;
            }
            self.tasks.set_current(id);
        }
    }

    pub fn cancel_task(&mut self, id: u64) {
        let Some(task) = self.tasks.get(id) else { return };
        if let Kind::Running { job, .. } = &task.kind {
            jobs::cancel(job);
            self.say(Level::Warn, "cancelling…");
            return;
        }
        let gone = self.tasks.cancel(id);
        if let Some(t) = gone.first() {
            self.say(Level::Info, format!("cancelled: {}", t.label()));
        }
        self.check_done();
    }

    /// The dialog's job is done: these paths go back to the app.
    fn finish_dialog(&mut self, paths: Vec<PathBuf>) {
        for p in &paths {
            if p.as_os_str().to_string_lossy().contains('\n') {
                self.say(Level::Error, "a name with a line break cannot be handed to the app");
                return;
            }
        }
        let paths: Vec<PathBuf> = paths.into_iter().map(|p| normalize(&p)).collect();
        // The next dialog opens here.
        if let Some(p) = paths.first() {
            self.saved.last = Some(machines::place_of(&self.machines, p));
        }
        self.save_state();
        let ids: Vec<u64> = self.tasks.list.iter().filter(|t| t.kind.is_dialog()).map(|t| t.id).collect();
        for id in ids {
            self.tasks.remove(id);
        }
        let n = paths.len();
        self.result = Some(paths);
        if self.tasks.has_waiting() {
            self.say(Level::Ok, format!("picked {n} path{}: finish or cancel the other tasks to close", if n == 1 { "" } else { "s" }));
        }
        self.check_done();
    }

    /// Enter: the current task, done with the focused entry (or, with
    /// `here`, with the folder being shown).
    pub fn enter(&mut self, here: bool) {
        let Some(task) = self.tasks.current().cloned() else { return };
        if task.kind.is_field() {
            self.submit_field(false);
            return;
        }
        let cwd = self.pane().cwd.clone();
        let typed = {
            let ctx = self.ctx(self.pane().machine);
            let q = self.pane().query.text().trim();
            (q.starts_with('/') || q.starts_with('~')).then(|| typed_path(q, &cwd, &ctx))
        };
        let target: Option<(PathBuf, bool)> = if here {
            Some((cwd.clone(), true))
        } else if let Some(e) = self.focused() {
            Some((e.path.clone(), e.is_dir))
        } else {
            typed.map(|p| {
                let d = p.is_dir();
                (p, d)
            })
        };
        match task.kind {
            Kind::Open { multiple } => {
                if !self.selection.is_empty() && !here {
                    let files: Vec<PathBuf> = self.selection.iter().filter(|p| !self.sel_is_dir(p)).cloned().collect();
                    if files.is_empty() {
                        self.say(Level::Warn, "the selection has no files (alt+⇧x clears it)");
                    } else if !multiple && files.len() > 1 {
                        self.say(Level::Warn, format!("this app takes one file; {} are selected", files.len()));
                    } else {
                        self.finish_dialog(files);
                    }
                    return;
                }
                match target {
                    Some((p, true)) if !here => self.open_dir(p),
                    Some((p, false)) => {
                        if p.exists() {
                            self.finish_dialog(vec![p]);
                        } else {
                            self.say(Level::Error, format!("no such file: {}", tilde(&p)));
                        }
                    }
                    _ => self.say(Level::Info, "pick a file: enter on it"),
                }
            }
            Kind::Folder { multiple } => {
                if !self.selection.is_empty() && !here {
                    let dirs: Vec<PathBuf> = self.selection.iter().filter(|p| self.sel_is_dir(p)).cloned().collect();
                    if dirs.is_empty() {
                        self.say(Level::Warn, "the selection has no folders");
                    } else if !multiple && dirs.len() > 1 {
                        self.say(Level::Warn, format!("this app takes one folder; {} are selected", dirs.len()));
                    } else {
                        self.finish_dialog(dirs);
                    }
                    return;
                }
                match target {
                    Some((p, true)) => self.finish_dialog(vec![p]),
                    Some((_, false)) => self.say(Level::Info, "pick a folder (alt+enter picks the one shown)"),
                    None => {}
                }
            }
            Kind::SaveFolder => match target {
                Some((p, true)) => self.save_folder(task.id, task.group, p, None),
                Some((p, false)) => {
                    let parent = p.parent().map(Path::to_path_buf).unwrap_or_else(|| cwd.clone());
                    if parent.is_dir() {
                        self.save_folder(task.id, task.group, parent, Some(file_name(&p)));
                    } else {
                        self.say(Level::Error, format!("no such folder: {}", tilde(&parent)));
                    }
                }
                None => {}
            },
            Kind::Move { ref sources } | Kind::Copy { ref sources } => {
                let kind = if matches!(task.kind, Kind::Move { .. }) { OpKind::Move } else { OpKind::Copy };
                match target {
                    Some((dest, true)) => self.run_transfer(task.id, kind, sources.clone(), dest),
                    Some((_, false)) => self.say(Level::Info, "pick a folder to put them in (alt+enter: the one shown)"),
                    None => {}
                }
            }
            _ => {}
        }
    }

    fn save_folder(&mut self, id: u64, group: u64, folder: PathBuf, name: Option<String>) {
        let name_task = self.tasks.list.iter().find(|t| t.group == group && matches!(t.kind, Kind::SaveName)).map(|t| t.id);
        self.tasks.remove(id);
        let name_task = match name_task {
            Some(n) => n,
            None => self.tasks.push(Kind::SaveName, Some(group), false),
        };
        if let Some(t) = self.tasks.get_mut(name_task) {
            t.folder = Some(folder.clone());
            if let Some(n) = name {
                t.field = LineEdit::with(&n);
                t.field.cursor_before_extension();
            }
            t.error = None;
        }
        self.tasks.set_current(name_task);
        if folder != self.pane().cwd {
            self.open_dir(folder);
        }
    }

    /// Checks an alias name: one short word.
    fn alias_problem(&self, name: &str, keep: Option<&str>) -> Option<String> {
        if name.is_empty() || name.contains(char::is_whitespace) || name.contains('/') || name.contains(':') || name.starts_with('~') {
            return Some("one short word, no spaces, slashes or colons".into());
        }
        if self.cfg.aliases.contains_key(name) && !self.saved.aliases.contains_key(name) {
            return Some(format!("{name} is set in Nix; pick another"));
        }
        if Some(name) != keep && self.saved.aliases.contains_key(name) && keep.is_some() {
            return Some(format!("{name} is taken"));
        }
        None
    }

    /// Enter (or y) in the bottom field.
    fn submit_field(&mut self, yes: bool) {
        let Some(task) = self.tasks.current().cloned() else { return };
        let text = task.field.text().to_string();
        let set_error = |app: &mut App, e: String| {
            if let Some(t) = app.tasks.get_mut(task.id) {
                t.error = Some(e);
            }
        };
        match &task.kind {
            Kind::SaveName => {
                let name = text.trim();
                let folder = task.folder.clone().unwrap_or_else(|| self.pane().cwd.clone());
                let target = if name.starts_with('/') || name.starts_with("~/") {
                    let ctx = self.ctx(machines::which(&self.machines, &folder));
                    typed_path(name, &folder, &ctx)
                } else {
                    if let Err(e) = ops::check_name(name) {
                        return set_error(self, e);
                    }
                    folder.join(name)
                };
                if target.is_dir() {
                    return set_error(self, format!("{} is a folder", tilde(&target)));
                }
                if !target.parent().is_some_and(Path::is_dir) {
                    return set_error(self, "that folder does not exist".into());
                }
                // Enter on the question is a yes too.
                if target.exists() && task.confirm.is_none() && !yes {
                    if let Some(t) = self.tasks.get_mut(task.id) {
                        t.confirm = Some(format!("{} exists. Replace it?", file_name(&target)));
                    }
                    return;
                }
                self.finish_dialog(vec![target]);
            }
            Kind::Rename { target } => {
                let name = text.trim();
                if let Err(e) = ops::check_name(name) {
                    return set_error(self, e);
                }
                let dir = target.parent().map(Path::to_path_buf).unwrap_or_else(|| PathBuf::from("/"));
                let new = dir.join(name);
                if &new == target {
                    self.tasks.remove(task.id);
                    self.check_done();
                    return;
                }
                match ops::rename_noreplace(target, &new) {
                    Ok(()) => {
                        self.fct_renamed(&[(target.clone(), new.clone())]);
                        self.sel_renamed(target, &new);
                        self.tasks.remove(task.id);
                        self.say(Level::Ok, format!("renamed to {name}"));
                        let p = self.pane_mut();
                        p.focus_after = Some(new.clone());
                        p.moved = true;
                        self.files_changed(vec![dir]);
                        self.check_done();
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => set_error(self, format!("{name} already exists")),
                    Err(e) => set_error(self, e.to_string()),
                }
            }
            Kind::BatchRename { targets } => {
                let names = ops::batch_names(targets, &text);
                match ops::batch_rename(targets, &names) {
                    Ok(done) => {
                        self.fct_renamed(&done);
                        for (from, to) in &done {
                            self.sel_renamed(from, to);
                        }
                        let dirs: Vec<PathBuf> = done.iter().filter_map(|(f, _)| f.parent().map(Path::to_path_buf)).collect();
                        self.tasks.remove(task.id);
                        self.say(Level::Ok, format!("renamed {} files", done.len()));
                        self.files_changed(dirs);
                        self.check_done();
                    }
                    Err(e) => set_error(self, e),
                }
            }
            Kind::Alias { path } => {
                let name = text.trim();
                if let Some(e) = self.alias_problem(name, None) {
                    return set_error(self, e);
                }
                let place = machines::place_of(&self.machines, path);
                let old = self.saved.aliases.insert(name.to_string(), place);
                self.save_state();
                self.tasks.remove(task.id);
                let was = old.map(|o| format!(" (was {})", self.show_place(&o))).unwrap_or_default();
                self.say(Level::Ok, format!("alias {name} → {}{was}: type \"{name} words\" to search there", tilde(path)));
                self.check_done();
            }
            Kind::AliasRename { from } => {
                let name = text.trim();
                if name == from {
                    self.tasks.remove(task.id);
                    self.check_done();
                    return;
                }
                if let Some(e) = self.alias_problem(name, Some(from)) {
                    return set_error(self, e);
                }
                if let Some(place) = self.saved.aliases.remove(from) {
                    self.saved.aliases.insert(name.to_string(), place);
                    self.save_state();
                }
                self.tasks.remove(task.id);
                self.say(Level::Ok, format!("alias {from} is now {name}"));
                self.check_done();
            }
            Kind::NewFolder { parent } => {
                let name = text.trim();
                if let Err(e) = ops::check_name(name) {
                    return set_error(self, e);
                }
                let new = parent.join(name);
                match std::fs::create_dir(&new) {
                    Ok(()) => {
                        self.tasks.remove(task.id);
                        self.say(Level::Ok, format!("made {}", tilde(&new)));
                        self.files_changed(vec![parent.clone()]);
                        self.open_dir(new);
                        self.check_done();
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => set_error(self, format!("{name} already exists")),
                    Err(e) => set_error(self, e.to_string()),
                }
            }
            Kind::Delete { targets, permanent } => {
                if *permanent && !yes {
                    return set_error(self, "press y to delete for good, n to keep".into());
                }
                let label = if *permanent { "Deleting" } else { "Trashing" };
                let label = format!("{label} {}", if targets.len() == 1 { file_name(&targets[0]) } else { format!("{} items", targets.len()) });
                self.tasks.remove(task.id);
                let kind = if *permanent { JobKind::Delete } else { JobKind::Trash };
                self.start_job(kind, targets.clone(), PathBuf::new(), label);
            }
            _ => {}
        }
    }

    // ------------------------------------------------------------ starting tasks

    /// The paths an action works on: the selection when there is one, else
    /// the focused entry.
    fn subjects(&self) -> Vec<PathBuf> {
        if !self.selection.is_empty() {
            self.selection.clone()
        } else {
            self.focused().map(|e| vec![e.path.clone()]).unwrap_or_default()
        }
    }

    fn start_transfer(&mut self, kind: OpKind) {
        let sources = self.subjects();
        if sources.is_empty() {
            self.say(Level::Info, "nothing here to move or copy");
            return;
        }
        let k = match kind {
            OpKind::Move => Kind::Move { sources: sources.clone() },
            OpKind::Copy => Kind::Copy { sources: sources.clone() },
        };
        // Two lists: straight into the other one's folder.
        if self.saved.two {
            let other = &self.panes[1 - self.active];
            if other.pending.is_some() || !self.links[other.machine].is_open() {
                self.say(Level::Info, "the other list is still opening its machine");
                return;
            }
            let dest = other.cwd.clone();
            let id = self.tasks.push(k, None, false);
            self.run_transfer(id, kind, sources, dest);
            return;
        }
        self.tasks.push(k, None, true);
        self.say(Level::Info, "now go to the folder they go to: enter on it, or alt+enter for the one shown");
    }

    fn run_transfer(&mut self, task: u64, kind: OpKind, sources: Vec<PathBuf>, dest: PathBuf) {
        if let Some(s) = into_itself(&sources, &dest) {
            self.tasks.remove(task);
            self.say(Level::Error, format!("{} cannot go into itself", file_name(&s)));
            return;
        }
        if kind == OpKind::Move && sources.iter().all(|s| s.parent() == Some(dest.as_path())) {
            self.tasks.remove(task);
            self.say(Level::Info, "already in that folder");
            return;
        }
        let what = if sources.len() == 1 { file_name(&sources[0]) } else { format!("{} items", sources.len()) };
        let verb = if kind == OpKind::Move { "Moving" } else { "Copying" };
        let label = format!("{verb} {what} → {}", tilde(&dest));
        self.tasks.remove(task);
        if kind == OpKind::Move && sources == self.selection {
            self.selection.clear();
            self.sel_dirs.clear();
            self.sel_cursor = 0;
        }
        let kind = if kind == OpKind::Move { JobKind::Move } else { JobKind::Copy };
        self.start_job(kind, sources, dest, label);
    }

    // ------------------------------------------------------------ jobs

    /// Starts a copy, move or delete as a job (jobs.rs): its own process,
    /// which goes on when the window closes. Its task shows how far it is.
    fn start_job(&mut self, kind: JobKind, sources: Vec<PathBuf>, dest: PathBuf, label: String) {
        let job = Job { id: jobs::new_id(), kind, sources, dest, label: label.clone(), asked: crate::util::now_secs(), ..Job::default() };
        if let Err(e) = jobs::save(&job) {
            self.say(Level::Error, format!("could not start it: {e}"));
            return;
        }
        let task = self.tasks.push(Kind::Running { job: job.id.clone(), label, done: 0, total: 0 }, None, false);
        self.jobs.insert(job.id.clone(), task);
        let (id, config, tx) = (job.id, self.cfg.path.clone(), self.tx.clone());
        // systemd-run answers in a moment, but not on the thread that draws.
        std::thread::Builder::new()
            .name("job".into())
            .spawn(move || {
                if let Err(error) = jobs::launch(&id, config.as_deref()) {
                    let _ = tx.send(AppEvent::JobNotStarted { id, error });
                }
            })
            .ok();
    }

    /// Reads the jobs: a running one is a task here (one this picker did
    /// not start too: an earlier picker's, another dialog's), one that ended
    /// is said, and let go.
    fn poll_jobs(&mut self) {
        self.last_jobs = Instant::now();
        let mut present = HashSet::new();
        let mut ended: Vec<(Job, bool)> = Vec::new();
        for mut job in jobs::scan() {
            present.insert(job.id.clone());
            jobs::lost(&self.cfg, &self.machines, &mut job);
            let known = self.jobs.contains_key(&job.id);
            if job.ended {
                ended.push((job, known));
                continue;
            }
            match self.jobs.get(&job.id) {
                Some(&task) => {
                    if let Some(t) = self.tasks.get_mut(task)
                        && let Kind::Running { done, total, .. } = &mut t.kind
                    {
                        *done = job.done;
                        *total = job.total;
                    }
                }
                None => {
                    let kind = Kind::Running { job: job.id.clone(), label: job.label.clone(), done: job.done, total: job.total };
                    let task = self.tasks.push(kind, None, false);
                    self.jobs.insert(job.id, task);
                }
            }
        }
        // Another picker said how one of these ended, and let it go.
        let gone: Vec<String> = self.jobs.keys().filter(|id| !present.contains(*id)).cloned().collect();
        for id in gone {
            if let Some(task) = self.jobs.remove(&id) {
                self.tasks.remove(task);
            }
        }
        if ended.is_empty() {
            return;
        }
        let said: Vec<(Level, String)> = ended.into_iter().filter_map(|(job, known)| self.job_ended(job, known)).collect();
        let rank = |l: Level| match l {
            Level::Info => 0,
            Level::Ok => 1,
            Level::Warn => 2,
            Level::Error => 3,
        };
        if let Some(level) = said.iter().map(|(l, _)| *l).max_by_key(|l| rank(*l)) {
            let text = said.into_iter().map(|(_, t)| t).collect::<Vec<_>>().join(" · ");
            self.say(level, text);
        }
        self.check_done();
    }

    /// A job ended: the lists show what changed, and the message line how
    /// it went (None when a question takes its place). `known`: it was a
    /// task here while it ran; else it ran in the background meanwhile.
    fn job_ended(&mut self, job: Job, known: bool) -> Option<(Level, String)> {
        if let Some(task) = self.jobs.remove(&job.id) {
            self.tasks.remove(task);
        }
        jobs::forget(&job.id);
        let (level, text) = jobs::summary(&job);
        let out = &job.outcome;
        let mut changed: Vec<PathBuf> = Vec::new();
        match job.kind {
            JobKind::Copy | JobKind::Move => {
                for (from, to) in &out.done {
                    changed.extend(from.parent().map(Path::to_path_buf));
                    changed.extend(to.parent().map(Path::to_path_buf));
                    if std::fs::symlink_metadata(from).is_err() {
                        self.sel_renamed(from, to);
                    }
                }
                // The list that shows where they went keeps them in focus.
                if known && let Some((_, to)) = out.done.first() {
                    let shown = self.shown_panes();
                    let i = shown.iter().copied().find(|&i| Some(self.panes[i].cwd.as_path()) == to.parent()).unwrap_or(self.active);
                    self.panes[i].focus_after = Some(to.clone());
                    self.panes[i].moved = true;
                }
            }
            JobKind::Trash | JobKind::Delete => {
                changed.extend(job.sources.iter().filter_map(|p| p.parent().map(Path::to_path_buf)));
                let gone: Vec<PathBuf> = job.sources.iter().filter(|p| std::fs::symlink_metadata(p).is_err()).cloned().collect();
                self.selection.retain(|s| !gone.contains(s));
                self.sel_dirs.retain(|s, _| !gone.contains(s));
                self.sel_cursor = self.sel_cursor.min(self.selection.len().saturating_sub(1));
                // The trash would not take some: deleting them for good is
                // offered, here and now only.
                let left: Vec<PathBuf> = job.sources.iter().filter(|p| std::fs::symlink_metadata(p).is_ok()).cloned().collect();
                if known && job.kind == JobKind::Trash && !out.cancelled && !out.errors.is_empty() && !left.is_empty() {
                    let id = self.tasks.push(Kind::Delete { targets: left, permanent: true }, None, true);
                    if let Some(t) = self.tasks.get_mut(id) {
                        t.error = Some(format!("the trash refused: {}", out.errors.join("; ")));
                    }
                    self.files_changed(changed);
                    return None;
                }
            }
        }
        changed.sort();
        changed.dedup();
        if !changed.is_empty() {
            self.files_changed(changed);
        }
        Some((level, if known { text } else { format!("in the background: {text}") }))
    }

    /// Tells fct about renames done here (copies and moves tell it
    /// themselves).
    fn fct_renamed(&self, pairs: &[(PathBuf, PathBuf)]) {
        let Some(f) = &self.fct else { return };
        let place = |p: &Path| fct::place(&self.machines, p);
        let record = match pairs {
            [] => return,
            [(from, to)] => Record {
                name: file_name(from),
                source: place(from),
                target: place(to),
                log: "Renamed in the file picker.".into(),
                ..Record::default()
            },
            many => {
                let folder = many[0].0.parent().unwrap_or(Path::new("/"));
                let names: Vec<String> = many.iter().map(|(f, t)| format!("{} → {}", file_name(f), file_name(t))).collect();
                Record {
                    name: format!("{} files", many.len()),
                    source: place(folder),
                    target: place(folder),
                    log: format!("Renamed in the file picker: {}.", fct::names(&names)),
                    ..Record::default()
                }
            }
        };
        f.write(&Record { command: "mv".into(), status: "success".into(), total: Some(pairs.len() as u64), ..record });
    }

    fn start_rename(&mut self) {
        if !self.selection.is_empty() {
            let files: Vec<PathBuf> = self.selection.iter().filter(|p| !self.sel_is_dir(p)).cloned().collect();
            if files.is_empty() {
                self.say(Level::Info, "the selection has only folders; renaming several works on files");
                return;
            }
            let id = self.tasks.push(Kind::BatchRename { targets: files }, None, true);
            if let Some(t) = self.tasks.get_mut(id) {
                t.field = LineEdit::with("{name}{ext}");
            }
            return;
        }
        let Some(e) = self.focused().cloned() else { return };
        let id = self.tasks.push(Kind::Rename { target: e.path.clone() }, None, true);
        if let Some(t) = self.tasks.get_mut(id) {
            t.field = LineEdit::with(&e.name);
            if !e.is_dir {
                t.field.cursor_before_extension();
            }
        }
    }

    fn start_delete(&mut self, permanent: bool) {
        let targets = self.subjects();
        if targets.is_empty() {
            return;
        }
        // The trash here would copy a file from another machine over the
        // network into this machine's trash: there it is deleted for good,
        // after asking.
        let elsewhere = targets.iter().any(|p| !self.machines[machines::which(&self.machines, p)].local);
        if elsewhere && !permanent {
            self.say(Level::Warn, "on another machine there is no trash: y deletes for good");
        }
        self.tasks.push(Kind::Delete { targets, permanent: permanent || elsewhere }, None, true);
    }

    fn start_new_folder(&mut self) {
        let parent = self.pane().cwd.clone();
        self.tasks.push(Kind::NewFolder { parent }, None, true);
    }

    /// alt+s: the focused folder (or the one shown) into the places, as an
    /// alias.
    fn start_alias(&mut self) {
        let cwd = self.pane().cwd.clone();
        let path = match self.focused() {
            Some(e) if e.is_dir => e.path.clone(),
            Some(e) => e.path.parent().map(Path::to_path_buf).unwrap_or(cwd),
            None => cwd,
        };
        let taken = self.aliases();
        let suggestion = file_name(&path)
            .chars()
            .find(|c| c.is_alphanumeric())
            .map(|c| c.to_lowercase().to_string())
            .filter(|s| !taken.contains_key(s))
            .unwrap_or_default();
        let id = self.tasks.push(Kind::Alias { path }, None, true);
        if let Some(t) = self.tasks.get_mut(id) {
            t.field = LineEdit::with(&suggestion);
        }
    }

    fn copy_paths(&mut self) {
        let paths = self.subjects();
        if paths.is_empty() {
            return;
        }
        let text = paths.iter().map(|p| p.display().to_string()).collect::<Vec<_>>().join("\n");
        // wl-copy hands the text to a background copy of itself and exits
        // (it keeps serving the clipboard after the window closes): its exit
        // status says whether the clipboard took it.
        let ok = std::process::Command::new("wl-copy")
            .arg("--")
            .arg(&text)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .is_ok_and(|s| s.success());
        if ok {
            let what = if paths.len() == 1 { tilde(&paths[0]) } else { format!("{} paths", paths.len()) };
            self.say(Level::Ok, format!("copied {what}"));
        } else {
            self.say(Level::Error, "could not copy: wl-copy failed (no Wayland session?)");
        }
    }

    // ------------------------------------------------------------ selection

    fn toggle_selected(&mut self) {
        let Some((p, is_dir)) = self.focused().map(|e| (e.path.clone(), e.is_dir)) else { return };
        if let Some(i) = self.selection.iter().position(|s| *s == p) {
            self.selection.remove(i);
            self.sel_dirs.remove(&p);
            self.sel_cursor = self.sel_cursor.min(self.selection.len().saturating_sub(1));
        } else {
            self.sel_add(p, is_dir);
            self.sel_cursor = self.selection.len() - 1;
        }
        self.move_cursor(1);
    }

    fn sel_move(&mut self, d: isize) {
        let n = self.selection.len();
        if n > 0 {
            self.sel_cursor = ((self.sel_cursor as isize + d).rem_euclid(n as isize)) as usize;
        }
    }

    fn sel_remove(&mut self) {
        if self.sel_cursor < self.selection.len() {
            let p = self.selection.remove(self.sel_cursor);
            self.sel_dirs.remove(&p);
            self.sel_cursor = self.sel_cursor.min(self.selection.len().saturating_sub(1));
        }
    }

    // ------------------------------------------------------------ escape

    fn escape(&mut self) {
        if let Some(t) = self.tasks.current().cloned() {
            if t.confirm.is_some() {
                if let Some(t) = self.tasks.current_mut() {
                    t.confirm = None;
                }
                return;
            }
            match t.kind {
                Kind::SaveName => {
                    // Back to choosing the folder.
                    let step = self.tasks.list.iter().find(|x| x.group == t.group && matches!(x.kind, Kind::SaveFolder)).map(|x| x.id);
                    let id = match step {
                        Some(id) => id,
                        None => self.tasks.push(Kind::SaveFolder, Some(t.group), false),
                    };
                    self.tasks.set_current(id);
                    return;
                }
                k if k.is_field() => {
                    self.tasks.remove(t.id);
                    self.check_done();
                    return;
                }
                _ => {}
            }
        }
        if !self.pane().query.is_empty() {
            self.pane_mut().query.clear();
            self.refresh(true);
            return;
        }
        // A list waiting for a machine: stop waiting.
        if self.pane().pending.is_some() {
            self.pane_mut().pending = None;
            self.say(Level::Info, "stopped waiting for that machine");
            return;
        }
        // A move or copy not started yet: back out of it, not of the dialog.
        if let Some(t) = self.tasks.current()
            && matches!(t.kind, Kind::Move { .. } | Kind::Copy { .. })
        {
            let id = t.id;
            self.cancel_task(id);
            return;
        }
        // Close: whatever was not done is dropped; a copy under way goes on
        // without the window (jobs.rs).
        let waiting: Vec<u64> = self.tasks.list.iter().filter(|t| !matches!(t.kind, Kind::Running { .. })).map(|t| t.id).collect();
        for id in waiting {
            self.tasks.remove(id);
        }
        self.check_done();
    }

    // ------------------------------------------------------------ places

    /// The aliases (Nix's, then the ones made here, by name).
    pub fn place_rows(&self) -> Vec<PlaceRow> {
        let mut rows: Vec<PlaceRow> = Vec::new();
        for (k, v) in &self.cfg.aliases {
            rows.push(PlaceRow { name: k.clone(), place: v.clone(), nix: true });
        }
        for (k, v) in &self.saved.aliases {
            rows.retain(|r| r.name != *k);
            rows.push(PlaceRow { name: k.clone(), place: v.clone(), nix: false });
        }
        rows.sort_by(|a, b| a.name.cmp(&b.name));
        rows
    }

    /// A place as the screen shows it: "mjolnir:~/Music", "~/Documents".
    pub fn show_place(&self, place: &str) -> String {
        match machines::resolve(&self.machines, place) {
            Some((_, p)) => tilde(&p),
            None => place.to_string(),
        }
    }

    /// The rows of the places popup that match what is typed in it, best
    /// first.
    pub fn places_shown(&self) -> Vec<usize> {
        let Some(Popup::Places { rows, filter, .. }) = &self.popup else { return Vec::new() };
        let text = filter.text().trim();
        if text.is_empty() {
            return (0..rows.len()).collect();
        }
        let pattern = crate::search::parse_pattern(text);
        let mut m = nucleo_matcher::Matcher::new(crate::search::matcher_config());
        let mut buf = Vec::new();
        let mut scored: Vec<(u32, usize)> = rows
            .iter()
            .enumerate()
            .filter_map(|(i, r)| {
                let hay = format!("{} {}", r.name, self.show_place(&r.place));
                pattern.score(nucleo_matcher::Utf32Str::new(&hay, &mut buf), &mut m).map(|s| (s, i))
            })
            .collect();
        scored.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)));
        scored.into_iter().map(|(_, i)| i).collect()
    }

    fn open_places(&mut self) {
        let rows = self.place_rows();
        self.popup = Some(Popup::Places { rows, cursor: 0, filter: LineEdit::default() });
    }

    /// Goes to a place: its machine (opened first when it has to be), then
    /// the folder, or a file's folder with the file in focus.
    pub fn go_place(&mut self, place: &str) {
        match machines::resolve(&self.machines, place) {
            Some((_, p)) => self.open_dir(p),
            None => self.say(Level::Error, format!("no such place: {place}")),
        }
    }

    fn places_key(&mut self, k: Key) {
        let shown = self.places_shown();
        let n = shown.len();
        let row = {
            let Some(Popup::Places { rows, cursor, .. }) = &mut self.popup else { return };
            if k.code == KeyCode::Down || k.alt('j') {
                if n > 0 {
                    *cursor = (*cursor + 1) % n;
                }
                return;
            }
            if k.code == KeyCode::Up || k.alt('k') {
                if n > 0 {
                    *cursor = (*cursor + n - 1) % n;
                }
                return;
            }
            shown.get(*cursor).and_then(|&i| rows.get(i)).cloned()
        };
        if k.plain(KeyCode::Esc) || k.alt_shift('s') || k.ctrl('c') {
            self.popup = None;
            return;
        }
        if k.code == KeyCode::Enter && !k.ctrl {
            if let Some(r) = row {
                self.popup = None;
                self.go_place(&r.place);
            }
            return;
        }
        if k.alt('d') {
            let Some(r) = row else { return };
            if r.nix {
                self.say(Level::Warn, format!("{} is set in Nix (pathPicker.aliases)", r.name));
                return;
            }
            self.saved.aliases.remove(&r.name);
            self.save_state();
            self.say(Level::Ok, format!("alias {} deleted", r.name));
            let rows = self.place_rows();
            if let Some(Popup::Places { rows: old, cursor, .. }) = &mut self.popup {
                *old = rows;
                *cursor = cursor.saturating_sub(usize::from(*cursor + 1 >= n));
            }
            return;
        }
        // alt+r renames an alias.
        if k.alt('r') {
            let Some(r) = row else { return };
            if r.nix {
                self.say(Level::Warn, format!("{} is set in Nix (pathPicker.aliases)", r.name));
                return;
            }
            self.popup = None;
            let id = self.tasks.push(Kind::AliasRename { from: r.name.clone() }, None, true);
            if let Some(t) = self.tasks.get_mut(id) {
                t.field = LineEdit::with(&r.name);
            }
            return;
        }
        // Typing narrows the list.
        if let Some(Popup::Places { filter, cursor, .. }) = &mut self.popup
            && !k.alt
            && edit_key(filter, &k)
        {
            *cursor = 0;
        }
    }

    // ------------------------------------------------------------ devices

    /// alt+p: what is plugged into every machine. Each machine answers on
    /// its own thread, and the list fills in as they do.
    fn open_devices(&mut self) {
        self.mounts_seq += 1;
        let seq = self.mounts_seq;
        let mut waiting = Vec::new();
        let mut failed = Vec::new();
        for (i, m) in self.machines.iter().enumerate() {
            if !m.local && matches!(self.links[i], Link::Down) {
                failed.push((i, "does not answer".to_string()));
                continue;
            }
            waiting.push(i);
            let (m, route, all, tx) = (m.clone(), self.routes[i].clone(), self.machines.clone(), self.tx.clone());
            std::thread::Builder::new()
                .name("devices".into())
                .spawn(move || {
                    let result = devices::list(&m, &route).map(|l| {
                        let mut rows = devices::rows(i, &l, &all);
                        if m.local {
                            let mounts = devices::local_mounts(i, &rows);
                            rows.extend(mounts);
                        }
                        rows
                    });
                    let _ = tx.send(AppEvent::Devices { seq, machine: i, result });
                })
                .ok();
        }
        self.popup = Some(Popup::Devices { rows: Vec::new(), cursor: 0, moved: false, seq, waiting, failed, busy: None });
    }

    fn on_devices(&mut self, seq: u64, machine: usize, result: Result<Vec<Device>, String>) {
        let local = self.machines[machine].local;
        let mut measure: Vec<PathBuf> = Vec::new();
        {
            let Some(Popup::Devices { rows, cursor, moved, seq: s, waiting, failed, .. }) = &mut self.popup else { return };
            if *s != seq {
                return;
            }
            waiting.retain(|&m| m != machine);
            match result {
                Ok(new) => {
                    if local {
                        measure = new.iter().filter_map(|d| d.path.clone()).collect();
                    }
                    // A row the user moved to stays in focus as others come
                    // in; otherwise the first row is.
                    let focused = rows.get(*cursor).cloned().filter(|_| *moved);
                    rows.extend(new);
                    rows.sort_by_key(|d| d.machine);
                    *cursor = focused.and_then(|f| rows.iter().position(|d| *d == f)).unwrap_or(if *moved { *cursor } else { 0 });
                }
                Err(e) => failed.push((machine, e)),
            }
        }
        // How full this machine's mounts are comes a moment later.
        crate::mounts::measure(measure, seq, &self.tx);
    }

    fn devices_key(&mut self, k: Key) {
        let row = {
            let Some(Popup::Devices { rows, cursor, moved, busy, .. }) = &mut self.popup else { return };
            let n = rows.len();
            let down = k.code == KeyCode::Down || k.alt('j') || (k.code == KeyCode::Char('j') && !k.alt && !k.ctrl);
            let up = k.code == KeyCode::Up || k.alt('k') || (k.code == KeyCode::Char('k') && !k.alt && !k.ctrl);
            if down && n > 0 {
                *cursor = (*cursor + 1) % n;
                *moved = true;
                return;
            }
            if up && n > 0 {
                *cursor = (*cursor + n - 1) % n;
                *moved = true;
                return;
            }
            if busy.is_some() && !(k.plain(KeyCode::Esc) || k.alt('p') || k.ctrl('c')) {
                return;
            }
            rows.get(*cursor).cloned()
        };
        if k.plain(KeyCode::Esc) || k.alt('p') || k.ctrl('c') {
            self.popup = None;
            return;
        }
        if k.code == KeyCode::Enter && !k.ctrl {
            if let Some(d) = row {
                self.device_open(d);
            }
            return;
        }
        if k.alt('d') {
            if let Some(d) = row {
                self.device_unmount(d);
            }
            return;
        }
        if k.alt('r') {
            self.open_devices();
        }
    }

    fn device_busy(&mut self, text: &str) {
        if let Some(Popup::Devices { busy, .. }) = &mut self.popup {
            *busy = Some(text.to_string());
        }
    }

    /// Enter on a device: open it, mounting it first where it is plugged in.
    fn device_open(&mut self, d: Device) {
        if let Some(p) = &d.problem {
            self.say(Level::Warn, p.clone());
            return;
        }
        let m = d.machine;
        match (&d.kind, &d.path) {
            // One of your phones, on the cable: it opens as its machine,
            // through the cable.
            (DevKind::Adb { machine: Some(phone), .. }, _) => {
                let phone = *phone;
                self.popup = None;
                if matches!(self.links[phone], Link::Open { usb: false, .. }) {
                    // Open over the network: again, through the cable.
                    let dir = self.last_dirs.get(&phone).cloned().unwrap_or_else(|| self.machines[phone].home_here());
                    self.pane_mut().pending = Some((phone, dir));
                    self.links[phone] = Link::Connecting;
                    let (mach, tx) = (self.machines[phone].clone(), self.tx.clone());
                    std::thread::Builder::new()
                        .name("connect".into())
                        .spawn(move || {
                            let result = open_machine(&mach, true);
                            let _ = tx.send(AppEvent::Connected { machine: phone, result });
                        })
                        .ok();
                } else {
                    self.go_machine(phone);
                }
            }
            (DevKind::Volume | DevKind::Mount, Some(p)) | (DevKind::Drive { .. }, Some(p)) => {
                self.popup = None;
                let here = self.machines[m].here(p);
                self.open_dir(here);
            }
            (DevKind::Volume | DevKind::Mount, None) => self.say(Level::Info, "not mounted"),
            // A drive to mount, or a phone (mounted or not: the script finds
            // its shared storage either way).
            _ => {
                self.device_busy("mounting…");
                let (mach, route, tx) = (self.machines[m].clone(), self.routes[m].clone(), self.tx.clone());
                std::thread::Builder::new()
                    .name("mount".into())
                    .spawn(move || {
                        let result = devices::mount(&mach, &route, &d).map(|there| (m, there));
                        let _ = tx.send(AppEvent::DeviceOpen { result });
                    })
                    .ok();
            }
        }
    }

    /// alt+d on a device: unmount it where it is plugged in.
    fn device_unmount(&mut self, d: Device) {
        let can = match &d.kind {
            DevKind::Drive { .. } => d.path.is_some(),
            DevKind::Adb { machine: None, .. } | DevKind::Mtp { .. } => d.path.is_some(),
            _ => false,
        };
        if !can {
            self.say(Level::Info, "nothing to unmount there");
            return;
        }
        // A list showing it moves away first, or the drive stays busy.
        if let Some(p) = &d.path {
            let there = self.machines[d.machine].here(p);
            let home = self.machines[self.local()].home_here();
            for i in 0..2 {
                if self.panes[i].cwd.starts_with(&there) {
                    self.open_dir_in(i, home.clone());
                }
            }
        }
        self.player = None;
        self.device_busy("unmounting…");
        let (mach, route, tx) = (self.machines[d.machine].clone(), self.routes[d.machine].clone(), self.tx.clone());
        std::thread::Builder::new()
            .name("unmount".into())
            .spawn(move || {
                let result = devices::unmount(&mach, &route, &d).map(|_| d.name.clone());
                let _ = tx.send(AppEvent::DeviceGone { result });
            })
            .ok();
    }

    fn popup_key(&mut self, k: Key) {
        match self.popup {
            Some(Popup::Devices { .. }) => self.devices_key(k),
            Some(Popup::Places { .. }) => self.places_key(k),
            None => {}
        }
    }

    // ------------------------------------------------------------ for ui

    /// What enter (and alt+enter) would do now, for the field line.
    pub fn hint(&self) -> String {
        let Some(task) = self.tasks.current() else {
            return String::new();
        };
        if let Some((m, _)) = &self.pane().pending {
            return format!("opening {}… (esc stops waiting)", self.machines[*m].name);
        }
        let f = self.focused();
        let name = |e: &Entry| if e.is_dir { format!("{}/", e.name) } else { e.name.clone() };
        let here = tilde(&self.pane().cwd);
        let two = if self.saved.two { " · alt+c/alt+m: to the other list" } else { "" };
        let hint = match &task.kind {
            Kind::Open { multiple } => {
                if !self.selection.is_empty() {
                    let n = self.selection.iter().filter(|p| !self.sel_is_dir(p)).count();
                    if *multiple || n == 1 {
                        format!("enter: open the {n} selected file{}", if n == 1 { "" } else { "s" })
                    } else {
                        format!("enter: this app takes one file, {n} selected")
                    }
                } else {
                    match f {
                        Some(e) if e.is_dir => format!("enter: go into {}", name(e)),
                        Some(e) => format!("enter: open {}", name(e)),
                        None => "type to search; enter picks".into(),
                    }
                }
            }
            Kind::Folder { .. } => match f {
                Some(e) if e.is_dir => format!("enter: choose {} · alt+enter: choose {here}", name(e)),
                _ => format!("alt+enter: choose {here}"),
            },
            Kind::SaveFolder => match f {
                Some(e) if e.is_dir => format!("enter: save in {} · alt+enter: save in {here}", name(e)),
                Some(e) => format!("enter: save over {} · alt+enter: save in {here}", name(e)),
                None => format!("alt+enter: save in {here}"),
            },
            Kind::Move { .. } | Kind::Copy { .. } => {
                let verb = if matches!(task.kind, Kind::Move { .. }) { "move" } else { "copy" };
                return match f {
                    Some(e) if e.is_dir => format!("enter: {verb} into {} · alt+enter: {verb} into {here}", name(e)),
                    _ => format!("alt+enter: {verb} into {here}"),
                };
            }
            _ => return String::new(),
        };
        format!("{hint}{two}")
    }

    /// The folder a save goes to, for the field's label.
    pub fn save_folder_for(&self, folder: &Option<PathBuf>) -> PathBuf {
        folder.clone().unwrap_or_else(|| self.pane().cwd.clone())
    }

    /// Sizes and dates for the entries of list `i` on screen. Not for a
    /// search on another machine: each would be a trip over the network.
    pub fn stat_visible(&mut self, i: usize, first: usize, count: usize) {
        if self.panes[i].results.remote {
            return;
        }
        let end = (first + count).min(self.panes[i].results.entries.len());
        for at in first..end {
            if self.panes[i].results.entries[at].meta.is_none() {
                let p = self.panes[i].results.entries[at].path.clone();
                let m = match self.meta_cache.get(&p) {
                    Some(m) => Some(*m),
                    None => {
                        let m = Meta::of(&p);
                        if let Some(m) = m {
                            self.meta_cache.insert(p, m);
                        }
                        m
                    }
                };
                self.panes[i].results.entries[at].meta = m;
            }
        }
    }
}

/// Opens a machine (on a thread of its own): mounts it, after letting go of
/// the old mount when `again`, and asks its home when Nix gave none.
fn open_machine(m: &Machine, again: bool) -> Result<(Route, Option<PathBuf>), String> {
    if again {
        machines::disconnect(m);
    }
    let route = machines::connect(m)?;
    let home = if m.ask_home { machines::find_home(m, &route) } else { None };
    Ok((route, home))
}

/// One key in a one-line field (the search box, the bottom field, the
/// places filter). True when the text changed.
fn edit_key(edit: &mut LineEdit, k: &Key) -> bool {
    match k.code {
        KeyCode::Char('w') if k.ctrl => edit.delete_word(),
        KeyCode::Char('u') if k.ctrl => edit.clear_to_start(),
        KeyCode::Char('a') if k.ctrl => {
            edit.home();
            false
        }
        KeyCode::Char('e') if k.ctrl => {
            edit.end();
            false
        }
        KeyCode::Char(c) if !k.ctrl => {
            edit.insert(k.typed.unwrap_or(c));
            true
        }
        KeyCode::Backspace if k.ctrl => edit.delete_word(),
        KeyCode::Backspace => edit.backspace(),
        KeyCode::Delete => edit.delete(),
        KeyCode::Left if k.ctrl => {
            edit.word_left();
            false
        }
        KeyCode::Right if k.ctrl => {
            edit.word_right();
            false
        }
        KeyCode::Left => {
            edit.left();
            false
        }
        KeyCode::Right => {
            edit.right();
            false
        }
        KeyCode::Home => {
            edit.home();
            false
        }
        KeyCode::End => {
            edit.end();
            false
        }
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn here() -> Ctx {
        Ctx { root: PathBuf::from("/"), home: PathBuf::from("/home/u") }
    }

    #[test]
    fn queries() {
        let cwd = PathBuf::from("/home/u");
        let mut aliases = BTreeMap::new();
        aliases.insert("p".to_string(), PathBuf::from("/home/u/Projects"));
        assert_eq!(parse_query("", &cwd, &here(), &aliases).0, Query::List { dir: cwd.clone() });
        assert_eq!(parse_query("docmy", &cwd, &here(), &aliases).0, Query::Fuzzy { root: cwd.clone(), pattern: "docmy".into() });
        let (q, a) = parse_query("p matrix", &cwd, &here(), &aliases);
        assert_eq!(q, Query::Fuzzy { root: PathBuf::from("/home/u/Projects"), pattern: "matrix".into() });
        assert_eq!(a.unwrap().0, "p");
        assert_eq!(parse_query("p ", &cwd, &here(), &aliases).0, Query::List { dir: PathBuf::from("/home/u/Projects") });
        // Not an alias: the whole text is searched.
        assert_eq!(parse_query("q matrix", &cwd, &here(), &aliases).0, Query::Fuzzy { root: cwd.clone(), pattern: "q matrix".into() });
        assert_eq!(
            parse_query("/etc/ni", &cwd, &here(), &aliases).0,
            Query::Complete { dir: PathBuf::from("/etc"), name: "ni".into(), exact: PathBuf::from("/etc/ni") }
        );
        assert_eq!(
            parse_query("/etc/", &cwd, &here(), &aliases).0,
            Query::Complete { dir: PathBuf::from("/etc"), name: "".into(), exact: PathBuf::from("/etc") }
        );
    }

    #[test]
    fn typed_paths_on_another_machine() {
        // mjolnir's "/" is mounted here; typed paths stay on it.
        let root = PathBuf::from("/run/u/mpp/machines/mjolnir");
        let ctx = Ctx { root: root.clone(), home: root.join("home/riley") };
        let cwd = root.join("home/riley/Music");
        let aliases = BTreeMap::new();
        assert_eq!(
            parse_query("/etc/ni", &cwd, &ctx, &aliases).0,
            Query::Complete { dir: root.join("etc"), name: "ni".into(), exact: root.join("etc/ni") }
        );
        assert_eq!(
            parse_query("~/Mu", &cwd, &ctx, &aliases).0,
            Query::Complete { dir: root.join("home/riley"), name: "Mu".into(), exact: root.join("home/riley/Mu") }
        );
        assert_eq!(parse_query("/", &cwd, &ctx, &aliases).0, Query::Complete { dir: root.clone(), name: "".into(), exact: root.clone() });
        // ".." cannot climb out of its "/".
        assert_eq!(typed_path("/../../..", &cwd, &ctx), root);
        assert_eq!(typed_path("../..", &cwd, &ctx), root.join("home"));
    }
}
