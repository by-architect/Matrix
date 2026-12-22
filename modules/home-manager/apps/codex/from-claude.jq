# from-claude — Codex's settings from Claude Code's (~/.claude/settings.json), the ones both have.
#
# Reads Claude Code's settings and prints them as Codex settings (JSON, which
# merge-config.py merges into ~/.codex/config.toml). A setting Claude Code does
# not have leaves Codex's as it is.
#
#   editorMode "vim"         → tui.vim_mode_default
#   tui "fullscreen"         → tui.alternate_screen "always" (else "auto", Codex's default)
#   effortLevel              → model_reasoning_effort (Claude's "max" is Codex's "xhigh")
#   agentPushNotifEnabled    → tui.notifications (terminal notifications)
#
# Claude Code's global CLAUDE.md becomes Codex's ~/.codex/AGENTS.md in ./default.nix.

def effort: {"low": "low", "medium": "medium", "high": "high", "xhigh": "xhigh", "max": "xhigh"}[.];

(if (.editorMode | type) == "string" then {tui: {vim_mode_default: (.editorMode == "vim")}} else {} end)
* (if (.tui | type) == "string" then {tui: {alternate_screen: (if .tui == "fullscreen" then "always" else "auto" end)}} else {} end)
* (if (.effortLevel | type) == "string" and (.effortLevel | effort) != null then {model_reasoning_effort: (.effortLevel | effort)} else {} end)
* (if (.agentPushNotifEnabled | type) == "boolean" then {tui: {notifications: .agentPushNotifEnabled}} else {} end)
