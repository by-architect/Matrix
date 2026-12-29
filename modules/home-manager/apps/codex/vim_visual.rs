//! Visual selections in the prompt. Keep the moving end on the normal-mode
//! cursor so counts, searches, find motions and atomic elements still work.

use super::vim_commands::vim_command_char;
use super::*;

#[derive(Debug, Clone, Copy, Default)]
enum Prefix {
    #[default]
    None,
    Register,
    Clipboard,
    Object(VimTextObjectScope),
}

#[derive(Debug, Clone, Copy)]
pub(super) struct Selection {
    pub(super) anchor: usize,
    pub(super) linewise: bool,
    prefix: Prefix,
}

impl Selection {
    fn range(self, area: &TextArea) -> Range<usize> {
        let start = self.anchor.min(area.cursor_pos);
        let last = self.anchor.max(area.cursor_pos);
        let range = if self.linewise {
            let end = area.end_of_line(last);
            area.beginning_of_line(start)..(end + usize::from(end < area.text.len()))
        } else {
            start..area.next_atomic_boundary(last)
        };
        area.expand_range_to_element_boundaries(range)
    }

    fn includes_final_line(self, area: &TextArea) -> bool {
        self.linewise && area.end_of_line(self.anchor.max(area.cursor_pos)) == area.text.len()
    }
}

impl TextArea {
    pub(in crate::bottom_pane) fn is_visual(&self) -> bool {
        self.visual.is_some()
    }

    pub(super) fn visual_range(&self) -> Option<Range<usize>> {
        self.visual.map(|selection| selection.range(self))
    }

    pub(super) fn handle_visual(&mut self, event: KeyEvent) -> bool {
        let ch = vim_command_char(event);
        let Some(mut selection) = self.visual.take() else {
            // Explicit Normal-mode bindings and chord prefixes take priority.
            if !matches!(ch, Some('v' | 'V'))
                || self
                    .keymap
                    .has_binding_or_prefix(event, self.keymap_contexts())
            {
                return false;
            }
            self.visual = Some(Selection {
                anchor: self.cursor_pos,
                linewise: ch == Some('V'),
                prefix: Prefix::None,
            });
            return true;
        };
        let keys = &self.keymap.vim_normal;
        if keys.cancel_operator.is_pressed(event) {
            return true;
        }

        let prefix = std::mem::take(&mut selection.prefix);
        if let Prefix::Register = prefix {
            if ch == Some('+') {
                selection.prefix = Prefix::Clipboard;
            }
        } else if let Prefix::Object(scope) = prefix {
            if let Some(object) = self.vim_text_object_for_event(event)
                && let Some(range) = self.text_object_range(object, scope)
                && !range.is_empty()
            {
                let range = self.expand_range_to_element_boundaries(range);
                selection.anchor = range.start;
                selection.linewise = false;
                self.set_cursor(self.prev_atomic_boundary(range.end));
            }
        } else if matches!(ch, Some('v' | 'V')) {
            if selection.linewise == (ch == Some('V')) {
                return true;
            }
            selection.linewise = !selection.linewise;
        } else if ch == Some('"') {
            selection.prefix = Prefix::Register;
        } else if let Some(scope) = self.vim_text_object_scope_for_event(event) {
            selection.prefix = Prefix::Object(scope);
        } else if ch == Some('o') {
            let other = std::mem::replace(&mut selection.anchor, self.cursor_pos);
            self.set_cursor(other);
        } else if let Some(motion) = self.vim_normal_motion(event) {
            self.move_visual(motion, self.vim_commands.counts.value());
        } else if keys.jump_top.is_pressed(event)
            || keys.jump_bottom.is_pressed(event)
            || keys.find_forward.is_pressed(event)
            || keys.find_backward.is_pressed(event)
            || keys.till_forward.is_pressed(event)
            || keys.till_backward.is_pressed(event)
        {
            self.handle_vim_extra_command(event);
        } else if keys.start_yank_operator.is_pressed(event) || keys.yank_line.is_pressed(event) {
            self.finish_visual(
                selection,
                VimOperator::Yank,
                matches!(prefix, Prefix::Clipboard),
            );
            return true;
        } else if keys.start_delete_operator.is_pressed(event) || keys.delete_char.is_pressed(event)
        {
            self.finish_visual(selection, VimOperator::Delete, false);
            return true;
        } else if keys.start_change_operator.is_pressed(event)
            || keys.substitute_char.is_pressed(event)
        {
            self.finish_visual(selection, VimOperator::Change, false);
            return true;
        } else if keys.paste_after.is_pressed(event) || keys.paste_before.is_pressed(event) {
            self.put_visual(selection);
            return true;
        }
        self.visual = Some(selection);
        true
    }

    // A wrapped prompt still has one logical line per newline. In particular,
    // Vj should always select two lines even when the first fills the screen.
    fn move_visual(&mut self, motion: VimMotion, count: usize) {
        if !matches!(motion, VimMotion::Up | VimMotion::Down) {
            self.move_vim_counted(motion, count);
            return;
        }
        let column = self
            .preferred_col
            .unwrap_or_else(|| self.current_display_col());
        let mut start = self.beginning_of_current_line();
        for _ in 0..count {
            if motion == VimMotion::Down {
                let end = self.end_of_line(start);
                if end == self.text.len() {
                    break;
                }
                start = end + 1;
            } else if start > 0 {
                start = self.beginning_of_line(start - 1);
            } else {
                break;
            }
        }
        let end = self.end_of_line(start);
        let last = if start == end {
            end
        } else {
            self.prev_atomic_boundary(end)
        };
        self.move_to_display_col_on_line(start, last, column);
        self.preferred_col = Some(column);
    }

    fn finish_visual(&mut self, selection: Selection, op: VimOperator, clipboard: bool) {
        let mut range = selection.range(self);
        let final_line = selection.includes_final_line(self);
        let kind = if selection.linewise {
            KillBufferKind::Linewise
        } else {
            KillBufferKind::Characterwise
        };
        self.store_kill_buffer(range.clone(), kind);
        if final_line {
            self.kill_buffer.push('\n');
        }
        if clipboard
            && let Some(register::RegisterEvent::Copied(_, text)) =
                &mut self.register_elements.event
        {
            *text = Some(self.kill_buffer.clone());
        }

        if op != VimOperator::Yank {
            // Delete the separator before a final line. Change leaves an
            // empty line in its place, even when more lines follow.
            if op == VimOperator::Delete && final_line && range.start > 0 {
                range.start -= 1;
            } else if op == VimOperator::Change && selection.linewise && !final_line {
                range.end -= 1;
            }
            self.vim_commands = VimCommandState::default();
            self.replace_range(range.clone(), "");
        }
        self.set_cursor(range.start);
        if op == VimOperator::Change {
            self.enter_vim_insert_mode();
        }
    }

    // Match the Neovim visual p mapping. Keep the original register for the next put.
    fn put_visual(&mut self, selection: Selection) {
        let range = selection.range(self);
        if self.kill_buffer.is_empty() {
            return;
        }
        let mut replacement = self.kill_buffer.clone();
        if selection.linewise {
            if self.kill_buffer_kind == KillBufferKind::Linewise && replacement.ends_with('\n') {
                replacement.pop();
            }
            if !selection.includes_final_line(self) {
                replacement.push('\n');
            }
        }
        self.vim_commands = VimCommandState::default();
        let start = range.start;
        self.replace_range(range, &replacement);
        register::paste(self, start);
        self.set_cursor(start);
    }
}
