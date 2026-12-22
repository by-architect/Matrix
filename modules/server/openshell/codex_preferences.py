"""Host preferences shared by the Matrix and project shell launchers."""

import sys
import tomllib


def codex_preferences(home):
    # Home Manager already merged the Matrix defaults, Claude preferences and
    # the user's changes. Never copy providers, auth commands, hooks or trust.
    try:
        with (home / ".codex/config.toml").open("rb") as file:
            settings = tomllib.load(file)
    except FileNotFoundError:
        return {}
    except (OSError, ValueError):
        print("Could not read Codex preferences, keeping sandbox settings.", file=sys.stderr)
        return {}
    keys = ("model", "model_reasoning_effort", "model_reasoning_summary", "model_verbosity",
            "personality", "project_doc_fallback_filenames")
    prefs = {k: settings[k] for k in keys if k in settings}
    tui = settings.get("tui", {})
    ui_keys = ("vim_mode_default", "alternate_screen", "notifications", "notification_method",
               "keymap", "theme", "status_line", "animations", "show_tooltips")
    if isinstance(tui, dict) and any(k in tui for k in ui_keys):
        prefs["tui"] = {k: tui[k] for k in ui_keys if k in tui}
        # Ghostty handles Ctrl+Shift+C itself when selecting terminal text.
        # Keep the desktop bindings and give Codex a key tmux passes through.
        keymap = tui.get("keymap")
        global_keys = keymap.get("global") if isinstance(keymap, dict) else None
        if isinstance(global_keys, dict) and global_keys.get("copy") == ["ctrl-shift-c"]:
            global_keys["copy"].append("alt-y")
    return prefs
