local theme = require("theme")
-- 1. Pre-declare functions so Lua knows about them
local handle_search
local paste_from_clipboard
local copy_file_uri_to_clipboard
local copy_file_content_to_clipboard
local focus_diagnostic_file -- REFACTORED: Handles both next and previous
local focus_main_editor
local apply_jetbrains_colors
local setup_neotree_autocmds

-- 2. Plugin Definition
local spec = {
	"nvim-neo-tree/neo-tree.nvim",
	branch = "v3.x",
	dependencies = {
		"nvim-lua/plenary.nvim",
		"MunifTanjim/nui.nvim",
		"nvim-tree/nvim-web-devicons",
	},
	lazy = false,
	opts = {
		window = {
			width = 40,
			popup = {
				border = "NC",
			},
			mappings = {
				["?"] = "show_help",
				["H"] = "toggle_hidden",

				["/"] = {
					function()
						handle_search()
					end,
					desc = "Native Search",
				},
				["<C-o>"] = "open_vsplit",
				["<C-b>"] = "open_split",

				-- DIAGNOSTIC NAVIGATION
				["<C-n>"] = {
					function(state)
						focus_diagnostic_file(state, 1) -- 1 for next
					end,
					desc = "Focus Next Diagnostic File",
				},
				["<C-p>"] = {
					function(state)
						focus_diagnostic_file(state, -1) -- -1 for previous
					end,
					desc = "Focus Prev Diagnostic File",
				},

				["fp"] = {
					function(state)
						paste_from_clipboard(state)
					end,
					desc = "Paste from System Clipboard",
				},
				["fc"] = {
					function(state)
						copy_file_uri_to_clipboard(state)
					end,
					desc = "Copy File URI (Wayland)",
				},
				["ft"] = {
					function(state)
						copy_file_content_to_clipboard(state)
					end,
					desc = "Copy File Content",
				},
				["<Esc>"] = {
					function()
						focus_main_editor()
					end,
					desc = "Focus Main Editor",
				},
			},
		},
		filesystem = {
			follow_current_file = {
				enabled = true, -- Track and reveal current file
				leave_dirs_open = true, -- Keep directories open when revealing files
			},
		},
	},
	config = function(_, opts)
		require("neo-tree").setup(opts)

		-- Call our separated configuration functions
		apply_jetbrains_colors()
		vim.api.nvim_create_autocmd("User", { pattern = "MatrixTheme", callback = apply_jetbrains_colors })
		setup_neotree_autocmds()
	end,
}

-- =============================================================================
-- 3. FUNCTION IMPLEMENTATIONS (At the bottom)
-- =============================================================================

handle_search = function()
	vim.fn.feedkeys("/", "n")
end

paste_from_clipboard = function(state)
	local node = state.tree:get_node()
	local dest_dir = node.type == "directory" and node.path or vim.fn.fnamemodify(node.path, ":h")
	local clipboard = vim.fn.getreg("+")
	clipboard = clipboard:gsub("[\n\r]+$", "")
	if clipboard:match("^file://") then
		clipboard = clipboard:gsub("^file://", "")
	end
	local stat = vim.loop.fs_stat(clipboard)
	if stat then
		local filename = vim.fn.fnamemodify(clipboard, ":t")
		local dest = dest_dir .. "/" .. filename
		vim.fn.system({ "cp", "-r", clipboard, dest })
		require("neo-tree.sources.manager").refresh("filesystem")
		vim.notify("Pasted: " .. filename, vim.log.levels.INFO)
	else
		vim.notify("Not a valid path: " .. clipboard:sub(1, 100), vim.log.levels.WARN)
	end
end

copy_file_uri_to_clipboard = function(state)
	local node = state.tree:get_node()
	local uri = "file://" .. node.path

	vim.fn.system({ "wl-copy", "--type", "text/uri-list" }, uri)

	if vim.v.shell_error == 0 then
		vim.notify("Copied URI: " .. node.name, vim.log.levels.INFO)
	else
		vim.notify("Failed to copy URI to clipboard", vim.log.levels.ERROR)
	end
end

copy_file_content_to_clipboard = function(state)
	local node = state.tree:get_node()

	if node.type ~= "file" then
		vim.notify("Can only copy content of files, not directories.", vim.log.levels.WARN)
		return
	end

	local safe_path = vim.fn.shellescape(node.path)
	local cmd = "wl-copy < " .. safe_path
	vim.fn.system(cmd)

	if vim.v.shell_error == 0 then
		vim.notify("Copied content of: " .. node.name, vim.log.levels.INFO)
	else
		vim.notify("Failed to copy file content", vim.log.levels.ERROR)
	end
end

-- REFACTORED FUNCTION (Handles Next & Prev)
focus_diagnostic_file = function(state, direction)
	-- direction: 1 for next, -1 for previous
	local current_node = state.tree:get_node()
	local current_path = current_node and current_node.path or ""

	local diags = vim.diagnostic.get(nil)
	if #diags == 0 then
		vim.notify("No diagnostics found", vim.log.levels.INFO)
		return
	end

	local file_severities = {}
	for _, d in ipairs(diags) do
		local path = vim.api.nvim_buf_get_name(d.bufnr)
		if path and path ~= "" and vim.loop.fs_stat(path) then
			if not file_severities[path] or d.severity < file_severities[path] then
				file_severities[path] = d.severity
			end
		end
	end

	local files_by_sev = { {}, {}, {}, {} }
	for path, sev in pairs(file_severities) do
		table.insert(files_by_sev[sev], path)
	end

	local target_sev = nil
	for s = 1, 3 do
		if #files_by_sev[s] > 0 then
			target_sev = s
			break
		end
	end

	if not target_sev then
		vim.notify("No errors, warnings, or info found", vim.log.levels.INFO)
		return
	end

	local target_files = files_by_sev[target_sev]
	table.sort(target_files)

	-- Determine start point based on direction
	local target_path = direction == 1 and target_files[1] or target_files[#target_files]

	-- Look for current path in the list to jump to the next/prev one
	for i, path in ipairs(target_files) do
		if path == current_path then
			if direction == 1 then
				target_path = target_files[i + 1] or target_files[1]
			else
				target_path = target_files[i - 1] or target_files[#target_files]
			end
			break
		end
	end

	require("neo-tree.command").execute({
		action = "focus",
		source = state.name,
		reveal_file = target_path,
	})
end

focus_main_editor = function()
	vim.cmd("wincmd p")
end

apply_jetbrains_colors = function()
	vim.api.nvim_set_hl(0, "NeoTreeNormal", { bg = theme.ui.surface })
	vim.api.nvim_set_hl(0, "NeoTreeNormalNC", { bg = theme.ui.surface })
	vim.api.nvim_set_hl(0, "NeoTreeCursorLine", { bg = theme.ui.surfaceAlt })
	vim.api.nvim_set_hl(0, "NeoTreeDirectoryIcon", { fg = theme.ui.accent })
	vim.api.nvim_set_hl(0, "NeoTreeDirectoryName", { fg = theme.ui.fg })
	vim.api.nvim_set_hl(0, "NeoTreeFileName", { fg = theme.ui.fg })
	vim.api.nvim_set_hl(0, "NeoTreeFileNameOpened", { fg = theme.ui.fg, bold = true })
	vim.api.nvim_set_hl(0, "NeoTreeGitModified", { fg = theme.ui.accent })
	vim.api.nvim_set_hl(0, "NeoTreeGitAdded", { fg = theme.ansi.green })
	vim.api.nvim_set_hl(0, "NeoTreeGitDeleted", { fg = theme.ansi.yellow })
	vim.api.nvim_set_hl(0, "NeoTreeGitUntracked", { fg = theme.ansi.green })
	vim.api.nvim_set_hl(0, "NeoTreeRootName", { fg = theme.ansi.yellow, bold = true })
	vim.api.nvim_set_hl(0, "NeoTreeIndentMarker", { fg = theme.ui.border })
	vim.api.nvim_set_hl(0, "NeoTreeExpander", { fg = theme.ui.fg })
	vim.api.nvim_set_hl(0, "NeoTreeWinSeparator", { fg = "NONE", bg = "NONE" })
	vim.api.nvim_set_hl(0, "WinSeparator", { fg = "NONE", bg = "NONE" })
	vim.api.nvim_set_hl(0, "VertSplit", { fg = "NONE", bg = "NONE" })
end

setup_neotree_autocmds = function()
	vim.api.nvim_create_autocmd("FileType", {
		pattern = "neo-tree",
		callback = function()
			vim.keymap.set("n", "/", "/", { buffer = true, noremap = true })
			vim.keymap.set("n", "?", "?", { buffer = true, noremap = true })
			vim.opt_local.fillchars = { vert = " " }
		end,
	})
end

-- 4. Return the configured spec back to Lazy.nvim
return spec
