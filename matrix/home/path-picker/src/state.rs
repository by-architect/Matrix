// state — what the picker remembers between dialogs: sort order, hidden
// files, preview and sound, the shortcuts panel, tiles or a list, one list
// or two, the aliases made with alt+s and where the last pick was (the next
// dialog opens there). One JSON file in $XDG_STATE_HOME/matrix-path-picker/,
// rewritten whole (to a temporary file, then renamed) on every change.

use std::collections::BTreeMap;
use std::path::PathBuf;

use serde::{Deserialize, Serialize};

#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq, Debug, Default)]
#[serde(rename_all = "lowercase")]
pub enum SortKey {
    #[default]
    Modified,
    Name,
    Size,
    Type,
}

impl SortKey {
    pub fn next(self) -> Self {
        match self {
            SortKey::Modified => SortKey::Name,
            SortKey::Name => SortKey::Size,
            SortKey::Size => SortKey::Type,
            SortKey::Type => SortKey::Modified,
        }
    }

    /// For the View panel, where room is short.
    pub fn short(self, reverse: bool) -> &'static str {
        match (self, reverse) {
            (SortKey::Modified, false) => "newest first",
            (SortKey::Modified, true) => "oldest first",
            (SortKey::Name, false) => "name A→Z",
            (SortKey::Name, true) => "name Z→A",
            (SortKey::Size, false) => "largest first",
            (SortKey::Size, true) => "smallest first",
            (SortKey::Type, false) => "by type",
            (SortKey::Type, true) => "by type, reversed",
        }
    }

    pub fn label(self, reverse: bool) -> &'static str {
        match (self, reverse) {
            (SortKey::Modified, false) => "modified, newest first",
            (SortKey::Modified, true) => "modified, oldest first",
            (SortKey::Name, false) => "name, A to Z",
            (SortKey::Name, true) => "name, Z to A",
            (SortKey::Size, false) => "size, largest first",
            (SortKey::Size, true) => "size, smallest first",
            (SortKey::Type, false) => "type (extension)",
            (SortKey::Type, true) => "type, reversed",
        }
    }
}

#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(default, rename_all = "camelCase")]
pub struct Saved {
    pub sort: SortKey,
    pub reverse: bool,
    pub hidden: bool,
    pub preview: bool,
    pub sound: bool,
    pub shortcuts: bool,
    /// Tiles with pictures (alt+t) instead of a list.
    pub tiles: bool,
    /// A second list in place of the preview (alt+b).
    pub two: bool,
    /// Short names for places: "/path" here, "machine:/path" elsewhere.
    pub aliases: BTreeMap<String, String>,
    /// Where the last pick was, written the same way: the next dialog opens
    /// there.
    pub last: Option<String>,
    /// The places picked lately, newest first, as older pickers kept them:
    /// read once, for `last`, and not written back.
    #[serde(skip_serializing)]
    recent: Vec<String>,
}

impl Default for Saved {
    fn default() -> Self {
        Self {
            sort: SortKey::Modified,
            reverse: false,
            hidden: false,
            preview: true,
            sound: true,
            shortcuts: true,
            tiles: false,
            two: false,
            aliases: BTreeMap::new(),
            last: None,
            recent: Vec::new(),
        }
    }
}

fn dir() -> PathBuf {
    // MATRIX_PICKER_STATE_DIR: somewhere else, for trying things out.
    if let Some(d) = std::env::var_os("MATRIX_PICKER_STATE_DIR") {
        return PathBuf::from(d);
    }
    let base = std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .unwrap_or_else(|| crate::util::home().join(".local/state"));
    base.join("matrix-path-picker")
}

impl Saved {
    pub fn load() -> Self {
        Self::load_from(&dir())
    }

    pub fn save(&self) -> std::io::Result<()> {
        self.save_to(&dir())
    }

    fn load_from(d: &std::path::Path) -> Self {
        let mut s: Self = std::fs::read_to_string(d.join("state.json"))
            .ok()
            .and_then(|t| serde_json::from_str(&t).ok())
            .unwrap_or_default();
        if s.last.is_none() {
            s.last = s.recent.first().cloned();
        }
        s
    }

    fn save_to(&self, d: &std::path::Path) -> std::io::Result<()> {
        std::fs::create_dir_all(d)?;
        let tmp = d.join(format!(".state.json.{}", std::process::id()));
        let text = serde_json::to_string_pretty(self).map_err(std::io::Error::other)?;
        std::fs::write(&tmp, text + "\n")?;
        std::fs::rename(&tmp, d.join("state.json"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip() {
        let tmp = std::env::temp_dir().join(format!("mpp-state-{}", std::process::id()));
        let mut s = Saved::default();
        assert_eq!(s.sort, SortKey::Modified);
        s.sort = SortKey::Size;
        s.hidden = true;
        s.aliases.insert("h".into(), "/home/x".into());
        s.last = Some("mjolnir:/home/riley/Music".into());
        s.save_to(&tmp).unwrap();
        let back = Saved::load_from(&tmp);
        assert_eq!(back.sort, SortKey::Size);
        assert!(back.hidden);
        assert_eq!(back.aliases.get("h").map(String::as_str), Some("/home/x"));
        assert_eq!(back.last.as_deref(), Some("mjolnir:/home/riley/Music"));
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn recent_places_become_the_last_pick() {
        let tmp = std::env::temp_dir().join(format!("mpp-state-old-{}", std::process::id()));
        std::fs::create_dir_all(&tmp).unwrap();
        std::fs::write(tmp.join("state.json"), r#"{"hidden": true, "recent": ["/home/x/new.pdf", "/home/x/old"]}"#).unwrap();
        let s = Saved::load_from(&tmp);
        assert!(s.hidden);
        assert_eq!(s.last.as_deref(), Some("/home/x/new.pdf"));
        // Written back without the list.
        s.save_to(&tmp).unwrap();
        let text = std::fs::read_to_string(tmp.join("state.json")).unwrap();
        assert!(!text.contains("recent") && !text.contains("/home/x/old"));
        assert_eq!(Saved::load_from(&tmp).last.as_deref(), Some("/home/x/new.pdf"));
        let _ = std::fs::remove_dir_all(&tmp);
    }
}
