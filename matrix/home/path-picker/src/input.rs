// input — a one-line text field: the search box and the bottom field share
// it. The cursor moves by grapheme (an emoji or an accented letter is one
// step); ctrl+w, ctrl+u and ctrl+a/e behave as in a shell.

use unicode_segmentation::UnicodeSegmentation;
use unicode_width::UnicodeWidthStr;

#[derive(Clone, Debug, Default)]
pub struct LineEdit {
    text: String,
    /// Byte offset, always on a grapheme boundary.
    cursor: usize,
}

impl LineEdit {
    pub fn with(text: &str) -> Self {
        Self {
            text: text.to_string(),
            cursor: text.len(),
        }
    }

    pub fn text(&self) -> &str {
        &self.text
    }

    pub fn is_empty(&self) -> bool {
        self.text.is_empty()
    }

    pub fn clear(&mut self) {
        self.text.clear();
        self.cursor = 0;
    }

    /// Puts the cursor just before a file name's extension, so "notes.txt"
    /// can be renamed without retyping ".txt".
    pub fn cursor_before_extension(&mut self) {
        if let Some(dot) = self.text.rfind('.')
            && dot > 0
        {
            self.cursor = dot;
            return;
        }
        self.cursor = self.text.len();
    }

    pub fn insert(&mut self, c: char) {
        self.text.insert(self.cursor, c);
        self.cursor += c.len_utf8();
    }

    pub fn insert_str(&mut self, s: &str) {
        let clean: String = s.chars().filter(|c| !c.is_control()).collect();
        self.text.insert_str(self.cursor, &clean);
        self.cursor += clean.len();
    }

    fn prev_boundary(&self) -> usize {
        self.text[..self.cursor]
            .grapheme_indices(true)
            .next_back()
            .map(|(i, _)| i)
            .unwrap_or(0)
    }

    fn next_boundary(&self) -> usize {
        self.text[self.cursor..]
            .graphemes(true)
            .next()
            .map(|g| self.cursor + g.len())
            .unwrap_or(self.text.len())
    }

    pub fn backspace(&mut self) -> bool {
        if self.cursor == 0 {
            return false;
        }
        let p = self.prev_boundary();
        self.text.replace_range(p..self.cursor, "");
        self.cursor = p;
        true
    }

    pub fn delete(&mut self) -> bool {
        if self.cursor >= self.text.len() {
            return false;
        }
        let n = self.next_boundary();
        self.text.replace_range(self.cursor..n, "");
        true
    }

    pub fn left(&mut self) {
        self.cursor = self.prev_boundary();
    }

    pub fn right(&mut self) {
        self.cursor = self.next_boundary();
    }

    pub fn home(&mut self) {
        self.cursor = 0;
    }

    pub fn end(&mut self) {
        self.cursor = self.text.len();
    }

    /// ctrl+w: the word before the cursor, and the spaces or slashes after it.
    pub fn delete_word(&mut self) -> bool {
        if self.cursor == 0 {
            return false;
        }
        let before = &self.text[..self.cursor];
        let trimmed = before.trim_end_matches([' ', '/']);
        let start = trimmed
            .rfind([' ', '/'])
            .map(|i| i + 1)
            .unwrap_or(0);
        self.text.replace_range(start..self.cursor, "");
        self.cursor = start;
        true
    }

    /// ctrl+u: everything before the cursor.
    pub fn clear_to_start(&mut self) -> bool {
        if self.cursor == 0 {
            return false;
        }
        self.text.replace_range(..self.cursor, "");
        self.cursor = 0;
        true
    }

    pub fn word_left(&mut self) {
        let before = &self.text[..self.cursor];
        let trimmed = before.trim_end_matches([' ', '/', '.', '-', '_']);
        self.cursor = trimmed
            .rfind([' ', '/', '.', '-', '_'])
            .map(|i| i + 1)
            .unwrap_or(0);
    }

    pub fn word_right(&mut self) {
        let after = &self.text[self.cursor..];
        let skip = after.len() - after.trim_start_matches([' ', '/', '.', '-', '_']).len();
        let rest = &after[skip..];
        let end = rest.find([' ', '/', '.', '-', '_']).unwrap_or(rest.len());
        self.cursor += skip + end;
    }

    /// The visible slice for a field `width` columns wide, and the cursor's
    /// column in it: the text scrolls sideways to keep the cursor in view.
    pub fn view(&self, width: usize) -> (String, usize) {
        let width = width.max(1);
        let before = &self.text[..self.cursor];
        let cursor_col = before.width();
        if self.text.width() < width {
            return (self.text.clone(), cursor_col);
        }
        // Scroll so the cursor sits within the field, keeping a little of
        // what follows it visible.
        let mut start_col = cursor_col.saturating_sub(width.saturating_sub(4).max(1));
        if cursor_col < width {
            start_col = 0;
        }
        let mut out = String::new();
        let mut col = 0;
        let mut out_w = 0;
        for g in self.text.graphemes(true) {
            let gw = g.width();
            if col >= start_col && out_w + gw <= width {
                out.push_str(g);
                out_w += gw;
            }
            col += gw;
        }
        (out, cursor_col - start_col)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn editing() {
        let mut l = LineEdit::with("hello world");
        assert!(l.delete_word());
        assert_eq!(l.text(), "hello ");
        l.insert_str("there");
        assert_eq!(l.text(), "hello there");
        l.home();
        l.delete();
        assert_eq!(l.text(), "ello there");
        l.end();
        l.backspace();
        assert_eq!(l.text(), "ello ther");
        assert!(l.clear_to_start());
        assert_eq!(l.text(), "");
    }

    #[test]
    fn graphemes() {
        let mut l = LineEdit::with("añ👍🏽b");
        l.left();
        l.left();
        l.backspace();
        assert_eq!(l.text(), "a👍🏽b");
    }

    #[test]
    fn extension_cursor() {
        let mut l = LineEdit::with("notes.final.txt");
        l.cursor_before_extension();
        l.insert('2');
        assert_eq!(l.text(), "notes.final2.txt");
        let mut l = LineEdit::with(".bashrc");
        l.cursor_before_extension();
        l.insert('x');
        assert_eq!(l.text(), ".bashrcx");
    }

    #[test]
    fn scrolling_view() {
        let l = LineEdit::with("abcdefghijklmnopqrstuvwxyz");
        let (s, c) = l.view(10);
        assert!(s.len() <= 10);
        assert!(c <= 10);
        assert!(s.ends_with('z'));
    }
}
