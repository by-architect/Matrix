// Runs in Codex's chat_composer::vim_register::tests module.
use crate::app_event::AppEvent;
use crate::key_hint::KeyBindingListExt;
use crate::keymap::RuntimeKeymap;

fn matrix_keymap() -> RuntimeKeymap {
    let config: toml::Value = toml::from_str(include_str!("claude-defaults.toml")).unwrap();
    let keymap = config["tui"]["keymap"].clone().try_into().unwrap();
    RuntimeKeymap::from_config(&keymap).unwrap()
}

#[test]
fn vim_visual_question_and_redo_shortcuts() {
    let keys = matrix_keymap();
    let open = &keys.chat.edit_queued_message;
    assert!(open.is_pressed(KeyEvent::new(KeyCode::Enter, KeyModifiers::ALT)));
    assert!(!open.is_pressed(KeyEvent::new(KeyCode::Left, KeyModifiers::SHIFT)));
    let (mut composer, _) = new_test_composer();
    composer.set_keymap_bindings(&keys);
    composer.set_text_content("one\ntwo\nthree".into(), vec![], vec![]);
    composer.set_vim_enabled(true);
    composer.draft.textarea.set_cursor(0);
    composer.handle_key_event(KeyEvent::new(KeyCode::Char('v'), KeyModifiers::SHIFT));
    assert_eq!(
        composer.vim_mode_indicator_span().unwrap().content,
        "V-LINE"
    );
    commands(&mut composer, "jd");
    assert_eq!(composer.current_text(), "three");
    commands(&mut composer, "u");
    assert_eq!(composer.current_text(), "one\ntwo\nthree");
    let ctrl_r = KeyEvent::new(KeyCode::Char('r'), KeyModifiers::CONTROL);
    composer.handle_key_event(ctrl_r);
    assert_eq!(composer.current_text(), "three");
    assert!(!composer.history_search_active());
    commands(&mut composer, "v");
    composer.handle_key_event(ctrl_r);
    assert!(!composer.history_search_active());
    assert!(composer.draft.textarea.is_visual());
    key(&mut composer, KeyCode::Esc);
    commands(&mut composer, "i");
    composer.handle_key_event(ctrl_r);
    assert!(composer.history_search_active());
}

#[test]
fn vim_visual_clipboard_uses_inclusive_selection_without_editing() {
    for (text, command, expected) in [
        ("first\nlast", "jVk\"+y", "first\nlast\n"),
        ("first\nlast", "V\"+y", "first\n"),
        ("a👍🏻bc", "2lvh\"+y", "👍🏻b"),
        ("alpha beta", "wviw\"+y", "beta"),
        ("abcdef", "v2lo\"+y", "abc"),
        ("abc\n", "jV\"+y", "\n"),
    ] {
        let (mut composer, mut events) = new_test_composer();
        composer.set_text_content(text.to_owned(), vec![], vec![]);
        composer.set_vim_enabled(true);
        composer.draft.textarea.set_cursor(0);
        commands(&mut composer, command);
        assert_eq!(composer.current_text(), text);
        assert_eq!(
            composer.vim_mode_indicator_span().unwrap().content,
            "NORMAL"
        );
        let AppEvent::CopySelection { text, .. } = events.try_recv().unwrap() else {
            panic!("Expected clipboard copy for {command}");
        };
        assert_eq!(&*text, expected);
    }
}

#[test]
fn vim_visual_selects_wrapped_lines_and_tracks_relabelled_elements() {
    use ratatui::style::Modifier;
    use ratatui::widgets::StatefulWidgetRef;
    let (mut composer, mut events) = new_test_composer();
    composer.set_text_content("abcdefgh\nij\nkl".to_owned(), vec![], vec![]);
    composer.set_vim_enabled(true);
    composer.draft.textarea.set_cursor(0);
    let area = ratatui::layout::Rect::new(0, 0, 4, 6);
    let mut state = super::super::super::textarea::TextAreaState::default();
    let mut buffer = ratatui::buffer::Buffer::empty(area);
    commands(&mut composer, "V");
    (&composer.draft.textarea).render_ref(area, &mut buffer, &mut state);
    assert!(buffer[(0, 0)].modifier.contains(Modifier::REVERSED));
    commands(&mut composer, "j\"+y");
    let AppEvent::CopySelection { text, .. } = events.try_recv().unwrap() else {
        panic!("Expected clipboard copy");
    };
    assert_eq!(&*text, "abcdefgh\nij\n");

    let editor = &mut composer.draft.textarea;
    let id = editor.add_element_range(0..8).unwrap();
    editor.set_cursor(9);
    commands(&mut composer, "vl");
    assert!(
        composer
            .draft
            .textarea
            .replace_element_payload_by_id(id, "🖼")
    );
    commands(&mut composer, "\"+y");
    let AppEvent::CopySelection { text, .. } = events.try_recv().unwrap() else {
        panic!("Expected clipboard copy after relabeling");
    };
    assert_eq!(&*text, "ij");
}

#[test]
fn vim_visual_cancel_and_plain_yank_keep_clipboard_private() {
    let (mut composer, mut events) = new_test_composer();
    composer.set_text_content("one two".into(), vec![], vec![]);
    composer.set_vim_enabled(true);
    composer.draft.textarea.set_cursor(0);
    commands(&mut composer, "V\"+");
    key(&mut composer, KeyCode::Esc);
    commands(&mut composer, "viwywviwp");
    assert_eq!(composer.current_text(), "one one");
    assert!(events.try_recv().is_err());
    commands(&mut composer, "Vc");
    assert_eq!(
        composer.vim_mode_indicator_span().unwrap().content,
        "INSERT"
    );
    key(&mut composer, KeyCode::Esc);
    commands(&mut composer, "u");
    assert_eq!(composer.current_text(), "one one");
}

#[test]
fn vim_visual_expands_selected_paste_only() {
    let (mut composer, mut events) = new_test_composer();
    let pasted = "z".repeat(LARGE_PASTE_CHAR_THRESHOLD + 1);
    composer.set_text_content("prefix ".into(), vec![], vec![]);
    composer.draft.textarea.set_cursor("prefix ".len());
    composer.handle_paste(pasted.clone());
    composer.set_vim_enabled(true);
    composer.draft.textarea.set_cursor("prefix ".len());
    commands(&mut composer, "v\"+y");
    let AppEvent::CopySelection { text, .. } = events.try_recv().unwrap() else {
        panic!("Expected clipboard copy");
    };
    assert_eq!(&*text, pasted);
    assert_eq!(
        composer.current_text_with_pending(),
        format!("prefix {pasted}")
    );
}
