// tasks — what the picker is doing, as a list. The dialog's own job (open a
// file, choose a folder, save: choose the folder, then name the file) is a
// task; so is each thing started on the way: move, copy, rename, alias (and
// renaming one), new folder, delete. The newest is the current one, and Enter does it. ctrl+j/k
// look through the list, ctrl+enter switches to one, ctrl+c cancels one.
// When the last task is done, the picker closes. A copy, move or delete
// under way is a task too, but it is a job (jobs.rs): it goes on after the
// picker closes, and the next picker shows it again.

use std::path::{Path, PathBuf};

use crate::input::LineEdit;
use crate::util::{file_name, tilde};

#[derive(Clone, Debug)]
pub enum Kind {
    Open { multiple: bool },
    Folder { multiple: bool },
    /// Save, step one: the folder.
    SaveFolder,
    /// Save, step two: the name (the field).
    SaveName,
    Move { sources: Vec<PathBuf> },
    Copy { sources: Vec<PathBuf> },
    Rename { target: PathBuf },
    /// Several files at once, from a pattern: {name} {ext} {n}.
    BatchRename { targets: Vec<PathBuf> },
    Alias { path: PathBuf },
    /// A new name for an alias made here (alt+r in the places).
    AliasRename { from: String },
    NewFolder { parent: PathBuf },
    Delete { targets: Vec<PathBuf>, permanent: bool },
    /// A copy, move or delete running on its own (jobs.rs).
    Running { job: String, label: String, done: u64, total: u64 },
}

impl Kind {
    /// Tasks done in the bottom field.
    pub fn is_field(&self) -> bool {
        matches!(
            self,
            Kind::SaveName
                | Kind::Rename { .. }
                | Kind::BatchRename { .. }
                | Kind::Alias { .. }
                | Kind::AliasRename { .. }
                | Kind::NewFolder { .. }
                | Kind::Delete { .. }
        )
    }

    /// The dialog's own tasks: their result goes back to the app.
    pub fn is_dialog(&self) -> bool {
        matches!(self, Kind::Open { .. } | Kind::Folder { .. } | Kind::SaveFolder | Kind::SaveName)
    }
}

fn items_label(paths: &[PathBuf]) -> String {
    match paths {
        [one] => file_name(one),
        many => format!("{} items", many.len()),
    }
}

#[derive(Clone, Debug)]
pub struct Task {
    pub id: u64,
    pub kind: Kind,
    /// The bottom field's text while this task is current.
    pub field: LineEdit,
    /// Save's two steps share a group: cancelling one cancels both.
    pub group: u64,
    /// SaveName: the folder step one chose.
    pub folder: Option<PathBuf>,
    /// A yes/no question in the field ("replace it?"), with what a yes does.
    pub confirm: Option<String>,
    /// Why the field's text cannot be used yet.
    pub error: Option<String>,
}

impl Task {
    pub fn label(&self) -> String {
        match &self.kind {
            Kind::Open { multiple: false } => "Open a file".into(),
            Kind::Open { multiple: true } => "Open files".into(),
            Kind::Folder { multiple: false } => "Choose a folder".into(),
            Kind::Folder { multiple: true } => "Choose folders".into(),
            Kind::SaveFolder => "Save: choose the folder".into(),
            Kind::SaveName => "Save: name the file".into(),
            Kind::Move { sources } => format!("Move {}", items_label(sources)),
            Kind::Copy { sources } => format!("Copy {}", items_label(sources)),
            Kind::Rename { target } => format!("Rename {}", file_name(target)),
            Kind::BatchRename { targets } => format!("Rename {} files", targets.len()),
            Kind::Alias { path } => format!("Alias for {}", tilde(path)),
            Kind::AliasRename { from } => format!("Rename alias {from}"),
            Kind::NewFolder { parent } => format!("New folder in {}", tilde(parent)),
            Kind::Delete { targets, permanent: false } => format!("Trash {}", items_label(targets)),
            Kind::Delete { targets, permanent: true } => {
                format!("Delete {} for good", items_label(targets))
            }
            Kind::Running { label, done, total, .. } => {
                if *total > 0 {
                    format!("{label} · {}%", (done * 100 / total).min(100))
                } else {
                    label.clone()
                }
            }
        }
    }
}

#[derive(Default, Debug)]
pub struct Tasks {
    pub list: Vec<Task>,
    pub current: Option<u64>,
    /// The highlighted row in the task list (ctrl+j/k).
    pub cursor: usize,
    history: Vec<u64>,
    next_id: u64,
}

impl Tasks {
    pub fn push(&mut self, kind: Kind, group: Option<u64>, current: bool) -> u64 {
        self.next_id += 1;
        let id = self.next_id;
        self.list.push(Task {
            id,
            kind,
            field: LineEdit::default(),
            group: group.unwrap_or(id),
            folder: None,
            confirm: None,
            error: None,
        });
        if current {
            self.set_current(id);
        }
        id
    }

    pub fn get(&self, id: u64) -> Option<&Task> {
        self.list.iter().find(|t| t.id == id)
    }

    pub fn get_mut(&mut self, id: u64) -> Option<&mut Task> {
        self.list.iter_mut().find(|t| t.id == id)
    }

    pub fn current(&self) -> Option<&Task> {
        self.current.and_then(|id| self.get(id))
    }

    pub fn current_mut(&mut self) -> Option<&mut Task> {
        let id = self.current?;
        self.get_mut(id)
    }

    pub fn set_current(&mut self, id: u64) {
        if let Some(pos) = self.list.iter().position(|t| t.id == id) {
            if matches!(self.list[pos].kind, Kind::Running { .. }) {
                return;
            }
            self.current = Some(id);
            self.cursor = pos;
            self.history.retain(|&h| h != id);
            self.history.push(id);
        }
    }

    /// The current task when nothing else is said: the last one worked on
    /// that is still there, or else the newest.
    fn pick_current(&mut self) {
        while let Some(&id) = self.history.last() {
            if self.get(id).is_some_and(|t| !matches!(t.kind, Kind::Running { .. })) {
                self.current = Some(id);
                self.cursor = self.list.iter().position(|t| t.id == id).unwrap_or(0);
                return;
            }
            self.history.pop();
        }
        let newest = self
            .list
            .iter()
            .rev()
            .find(|t| !matches!(t.kind, Kind::Running { .. }))
            .map(|t| t.id);
        self.current = newest;
        self.cursor = newest
            .and_then(|id| self.list.iter().position(|t| t.id == id))
            .unwrap_or(0);
        if let Some(id) = newest {
            self.history.push(id);
        }
    }

    pub fn remove(&mut self, id: u64) -> Option<Task> {
        let pos = self.list.iter().position(|t| t.id == id)?;
        let t = self.list.remove(pos);
        self.history.retain(|&h| h != id);
        if self.current == Some(id) || self.current.is_none() {
            self.pick_current();
        }
        self.cursor = self.cursor.min(self.list.len().saturating_sub(1));
        Some(t)
    }

    /// Cancels a task and every task of its group. Returns what went.
    pub fn cancel(&mut self, id: u64) -> Vec<Task> {
        let Some(group) = self.get(id).map(|t| t.group) else { return Vec::new() };
        let ids: Vec<u64> = self.list.iter().filter(|t| t.group == group).map(|t| t.id).collect();
        ids.into_iter().filter_map(|i| self.remove(i)).collect()
    }

    /// Anything left that is not a job running on its own?
    pub fn has_waiting(&self) -> bool {
        self.list.iter().any(|t| !matches!(t.kind, Kind::Running { .. }))
    }

    pub fn running(&self) -> usize {
        self.list.iter().filter(|t| matches!(t.kind, Kind::Running { .. })).count()
    }

    pub fn cursor_move(&mut self, delta: isize) {
        if self.list.is_empty() {
            return;
        }
        let n = self.list.len() as isize;
        self.cursor = ((self.cursor as isize + delta).rem_euclid(n)) as usize;
    }

    pub fn cursor_id(&self) -> Option<u64> {
        self.list.get(self.cursor).map(|t| t.id)
    }
}

/// Is `dest` inside (or the same as) one of `sources`? A folder cannot be
/// moved or copied into itself.
pub fn into_itself(sources: &[PathBuf], dest: &Path) -> Option<PathBuf> {
    sources.iter().find(|s| dest.starts_with(s)).cloned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn current_follows_the_newest_and_falls_back() {
        let mut t = Tasks::default();
        let open = t.push(Kind::Open { multiple: false }, None, true);
        let mv = t.push(Kind::Move { sources: vec!["/a".into()] }, None, true);
        assert_eq!(t.current, Some(mv));
        t.remove(mv);
        assert_eq!(t.current, Some(open));
        t.remove(open);
        assert!(t.list.is_empty());
        assert_eq!(t.current, None);
    }

    #[test]
    fn save_steps_cancel_together() {
        let mut t = Tasks::default();
        let a = t.push(Kind::SaveFolder, None, true);
        let _b = t.push(Kind::SaveName, Some(a), false);
        let c = t.push(Kind::Copy { sources: vec!["/x".into()] }, None, false);
        assert_eq!(t.current, Some(a));
        let gone = t.cancel(a);
        assert_eq!(gone.len(), 2);
        assert_eq!(t.list.len(), 1);
        assert_eq!(t.current, Some(c));
    }

    #[test]
    fn running_tasks_are_never_current() {
        let mut t = Tasks::default();
        let open = t.push(Kind::Open { multiple: false }, None, true);
        let r = t.push(Kind::Running { job: "1".into(), label: "Copy".into(), done: 0, total: 0 }, None, true);
        assert_eq!(t.current, Some(open));
        t.remove(open);
        assert_eq!(t.current, None);
        assert!(!t.has_waiting());
        assert_eq!(t.running(), 1);
        t.remove(r);
        assert!(t.list.is_empty());
    }

    #[test]
    fn folder_into_itself() {
        let s = vec![PathBuf::from("/a/b")];
        assert!(into_itself(&s, Path::new("/a/b/c")).is_some());
        assert!(into_itself(&s, Path::new("/a/bc")).is_none());
    }
}
