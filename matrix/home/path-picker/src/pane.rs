// pane — one file list: the machine and folder it shows, what is typed in
// its search box, and what it lists. The picker has two: the second shows
// in the preview's place when both lists are on (alt+b), so files go from
// one place to the other with alt+c and alt+m; tab moves between them.

use std::path::PathBuf;
use std::time::{Instant, SystemTime};

use crate::input::LineEdit;
use crate::listing::Entry;
use crate::search::Results;

pub struct Pane {
    /// The machine it shows (machines.rs), by its place in the list.
    pub machine: usize,
    pub cwd: PathBuf,
    pub query: LineEdit,
    pub results: Results,
    pub seq: u64,
    pub cursor: usize,
    /// The user moved off the top: keep their place when results refresh.
    pub moved: bool,
    /// The first row shown (a row of tiles, in the tiles view).
    pub first: usize,
    /// The last search asked for folders only.
    pub dirs_only: bool,
    pub alias_in_use: Option<(String, PathBuf)>,
    /// The entry to focus once the next results come.
    pub focus_after: Option<PathBuf>,
    pub dir_stamp: Option<SystemTime>,
    pub prewalk_due: Option<Instant>,
    /// Waiting for a machine to open: it, and the path to show there.
    pub pending: Option<(usize, PathBuf)>,
    /// A search waiting for a machine to open (an alias that points there).
    pub awaits: Option<usize>,
}

impl Pane {
    pub fn new(machine: usize, cwd: PathBuf) -> Pane {
        Pane {
            machine,
            cwd,
            query: LineEdit::default(),
            results: Results::default(),
            seq: 0,
            cursor: 0,
            moved: false,
            first: 0,
            dirs_only: false,
            alias_in_use: None,
            focus_after: None,
            dir_stamp: None,
            prewalk_due: Some(Instant::now()),
            pending: None,
            awaits: None,
        }
    }

    pub fn focused(&self) -> Option<&Entry> {
        self.results.entries.get(self.cursor)
    }
}
