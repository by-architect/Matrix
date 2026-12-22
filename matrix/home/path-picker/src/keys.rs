// keys — every shortcut, written once: app.rs matches keys against the same
// names the shortcuts panel shows. The picker's own keys all use alt; the
// task list uses ctrl; tab goes between the two lists.

use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};

/// A key press with shift folded in: alt+J and alt+shift+j are the same
/// press, told apart differently by the legacy and the kitty keyboard
/// protocols.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Key {
    pub code: KeyCode,
    pub ctrl: bool,
    pub alt: bool,
    pub shift: bool,
    /// The character as typed (case kept), for text fields.
    pub typed: Option<char>,
}

impl Key {
    pub fn from(ev: &KeyEvent) -> Key {
        let m = ev.modifiers;
        let typed = match ev.code {
            KeyCode::Char(c) => Some(if m.contains(KeyModifiers::SHIFT) && c.is_ascii_lowercase() { c.to_ascii_uppercase() } else { c }),
            _ => None,
        };
        let mut shift = m.contains(KeyModifiers::SHIFT);
        let chord = m.intersects(KeyModifiers::ALT | KeyModifiers::META | KeyModifiers::CONTROL);
        let code = match ev.code {
            KeyCode::Char(c) if c.is_ascii_uppercase() => {
                shift = true;
                KeyCode::Char(c.to_ascii_lowercase())
            }
            // On a Turkish keyboard the key marked I types ı (and İ with
            // shift): as a shortcut it is i.
            KeyCode::Char('ı') if chord => KeyCode::Char('i'),
            KeyCode::Char('İ') if chord => {
                shift = true;
                KeyCode::Char('i')
            }
            // Some terminals send shift+tab as BackTab.
            KeyCode::BackTab => {
                shift = true;
                KeyCode::Tab
            }
            c => c,
        };
        Key {
            code,
            ctrl: m.contains(KeyModifiers::CONTROL),
            alt: m.contains(KeyModifiers::ALT) || m.contains(KeyModifiers::META),
            shift,
            typed,
        }
    }

    pub fn alt(&self, c: char) -> bool {
        self.alt && !self.ctrl && !self.shift && self.code == KeyCode::Char(c)
    }

    pub fn alt_shift(&self, c: char) -> bool {
        self.alt && !self.ctrl && self.shift && self.code == KeyCode::Char(c)
    }

    pub fn ctrl(&self, c: char) -> bool {
        self.ctrl && !self.alt && self.code == KeyCode::Char(c)
    }

    pub fn plain(&self, code: KeyCode) -> bool {
        !self.ctrl && !self.alt && self.code == code
    }
}

pub struct Shortcut {
    pub group: &'static str,
    pub keys: &'static str,
    pub what: &'static str,
}

const fn s(group: &'static str, keys: &'static str, what: &'static str) -> Shortcut {
    Shortcut { group, keys, what }
}

/// The shortcuts panel, in reading order (column by column).
pub const SHORTCUTS: &[Shortcut] = &[
    s("Move", "enter", "do the current task"),
    s("Move", "alt+enter", "…with the folder shown"),
    s("Move", "alt+j/k", "down / up"),
    s("Move", "alt+l", "open the folder"),
    s("Move", "alt+h", "up one folder"),
    s("Move", "alt+e", "next machine"),
    s("Move", "alt+⇧e", "machine before"),
    s("Move", "alt+p", "devices, every machine"),
    s("Move", "alt+⇧s", "places (aliases)"),
    s("Move", "esc", "back, then close"),
    s("Files", "alt+m", "move to… / the other list"),
    s("Files", "alt+c", "copy to… / the other list"),
    s("Files", "alt+r", "rename"),
    s("Files", "alt+d", "delete (trash)"),
    s("Files", "alt+n", "new folder"),
    s("Files", "alt+s", "add to places (alias)"),
    s("Files", "alt+y", "copy the path"),
    s("Select", "alt+a", "select / unselect"),
    s("Select", "alt+⇧a", "select all listed"),
    s("Select", "alt+⇧j/k", "move in selection"),
    s("Select", "alt+⇧d", "unselect that one"),
    s("Select", "alt+⇧x", "clear selection"),
    s("Tasks", "ctrl+j/k", "look through tasks"),
    s("Tasks", "ctrl+enter", "switch to that task"),
    s("Tasks", "ctrl+c", "cancel that task"),
    s("View", "alt+t", "tiles / list"),
    s("View", "←/→", "along the tiles"),
    s("View", "alt+b", "two lists / preview"),
    s("View", "tab", "the other list"),
    s("View", "alt+.", "hidden files"),
    s("View", "alt+o", "sort by…"),
    s("View", "alt+i", "reverse the sort"),
    s("View", "alt+v", "preview on/off"),
    s("View", "alt+u", "preview sound"),
    s("View", "shift+↑/↓", "scroll the preview"),
    s("View", "alt+g", "hide shortcuts"),
];

/// Shown in the empty search box: what typing does.
pub const SEARCH_TIPS: &str =
    "type to search below this folder · docmy finds Documents/myfile · ~/ or / types a path · an alias, a space, words: search there";

#[cfg(test)]
mod tests {
    use super::*;
    use crossterm::event::{KeyEventKind, KeyEventState};

    fn ev(code: KeyCode, m: KeyModifiers) -> KeyEvent {
        KeyEvent { code, modifiers: m, kind: KeyEventKind::Press, state: KeyEventState::NONE }
    }

    #[test]
    fn alt_shift_both_ways() {
        // Legacy: ESC J arrives as alt + 'J'.
        let a = Key::from(&ev(KeyCode::Char('J'), KeyModifiers::ALT));
        // Kitty protocol: 'j' with alt and shift.
        let b = Key::from(&ev(KeyCode::Char('j'), KeyModifiers::ALT | KeyModifiers::SHIFT));
        assert!(a.alt_shift('j'));
        assert!(b.alt_shift('j'));
        assert!(!a.alt('j'));
    }

    #[test]
    fn turkish_i() {
        let k = Key::from(&ev(KeyCode::Char('ı'), KeyModifiers::ALT));
        assert!(k.alt('i'));
        // Typed without alt it stays ı.
        let k = Key::from(&ev(KeyCode::Char('ı'), KeyModifiers::NONE));
        assert_eq!(k.typed, Some('ı'));
    }

    #[test]
    fn ctrl_keys() {
        let k = Key::from(&ev(KeyCode::Char('j'), KeyModifiers::CONTROL));
        assert!(k.ctrl('j'));
        assert!(!k.alt('j'));
    }
}
