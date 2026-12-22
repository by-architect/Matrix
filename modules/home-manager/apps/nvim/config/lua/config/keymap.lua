local opts = { noremap = true, silent = true }

--#region Fundamental
require("config.portable-keymap")
-- format without prettier using the Built in
vim.keymap.set("n", "<leader>u", vim.lsp.buf.format, { desc = "Format buffer with LSP" })
-- neotree
vim.keymap.set("n", "<leader>e", "<Cmd>Neotree<CR>", { desc = "Open file explorer" })
--vim.keymap.set("n", "<leader>o", "<C-w>p")
vim.keymap.set({ "n", "v" }, "<leader>u", function()
	local conform = require("conform")
	conform.format({
		lsp_fallback = true,
		async = false,
		timeout_ms = 1000,
	})
end, { desc = "Format file or range with Conform" })
--#endregion

--#region Debug And Run commands (r)
vim.keymap.set("n", "<leader>r", "", { desc = "Run And Debug" })
vim.keymap.set("n", "<leader>rt", "<cmd>FlutterRun<cr>", { desc = "Flutter run" })
vim.keymap.set("n", "<leader>rq", "<cmd>FlutterQuit<cr>", { desc = "Flutter quit" })
vim.keymap.set("n", "<leader>re", "<cmd>FlutterEmulators<cr>", { desc = "Flutter emulators" })
vim.keymap.set("n", "<leader>rr", ":RunCode<CR>", { desc = "Run code", noremap = true, silent = false })
vim.keymap.set("n", "<leader>rf", ":RunFile<CR>", { desc = "Run file", noremap = true, silent = false })
vim.keymap.set("n", "<leader>rp", ":RunProject<CR>", { desc = "Run project", noremap = true, silent = false })
vim.keymap.set("n", "<leader>rc", ":RunClose<CR>", { desc = "Close runner", noremap = true, silent = false })
vim.keymap.set("n", "<leader>rs", ":DBUIToggle<CR>", { desc = "Open Sql", noremap = true, silent = false })
-- vim.keymap.set(
-- 	"n",
-- 	"<leader>crf",
-- 	":CRFiletype<CR>",
-- 	{ desc = "Open config for filetype", noremap = true, silent = false }
-- )
-- vim.keymap.set("n", "<leader>crp", ":CRProjects<CR>", { desc = "Open projects config", noremap = true, silent = false })
-- vim.keymap.set("n", "<Leader>rb", function()
-- 	require("dap").toggle_breakpoint()
-- end, { desc = "DAP: Toggle breakpoint" })
-- vim.keymap.set("n", "<Leader>rc", function()
-- 	require("dap").continue()
-- end, { desc = "DAP: Continue execution" })
-- vim.keymap.set("n", "<Leader>rs", function()
-- 	require("dap").step_over()
-- end, { desc = "DAP: Step over" })
-- vim.keymap.set("n", "<Leader>ri", function()
-- 	require("dap").step_into()
-- end, { desc = "DAP: Step into" })
-- vim.keymap.set("n", "<Leader>ro", function()
-- 	require("dap").step_out()
-- end, { desc = "DAP: Step out" })
-- vim.keymap.set("n", "<Leader>rk", function()
-- 	require("nvim-emmet").wrap_with_abbreviation()
-- end, { desc = "Emmet: Wrap with abbreviation" })
-- vim.keymap.set("n", "<Leader>rt", function()
-- 	require("dap").terminate()
-- end, { desc = "DAP: Terminate" })
-- vim.keymap.set("n", "<Leader>ru", function()
-- 	require("dapui").toggle()
-- end, { desc = "DAP: Toggle UI" })
--#endregion

--#region File Commands  (x)
vim.keymap.set("n", "<leader>x", "", { silent = true, desc = "File Commands" })
-- Copy filepath to the clipboard
vim.keymap.set("n", "<leader>xp", function()
	local filePath = vim.fn.expand("%:~")
	vim.fn.setreg("+", filePath)
	print("File path copied to clipboard: " .. filePath)
end, { desc = "Copy file path to clipboard" })
-- Executes shell command from in here making file executable
vim.keymap.set("n", "<leader>xx", "<cmd>!chmod +x %<CR>", { silent = true, desc = "Make file executable" })
vim.keymap.set("n", "<leader>xi", "<cmd>PasteImage<cr>", { desc = "Paste image from system clipboard" })
--#endregion

--#region Window settings (w)
vim.keymap.set("n", "<leader>w", "<C-w>=", { desc = "Window Settings" })
vim.keymap.set("n", "<leader>we", "<C-w>=", { desc = "Make splits equal size" })
vim.keymap.set("n", "<leader>wx", "<cmd>close<CR>", { desc = "Close current split" })
--#endregion

--#region Lsp (z)
vim.keymap.set("n", "<leader>l", "", { desc = "LSP" })
vim.keymap.set("n", "<leader>ll", function()
	require("lint").try_lint()
end, { desc = "Lint: Trigger linting" })
vim.keymap.set("n", "<leader>lc", function()
	local lint = require("lint")
	local ft = vim.bo.filetype
	local linters = lint.linters_by_ft[ft] or {}
	if #linters > 0 then
		print("Linters for " .. ft .. ": " .. table.concat(linters, ", "))
	else
		print("No linters configured for " .. ft)
	end
end, { desc = "Lint: Show configured linters" })
vim.keymap.set("n", "<leader>lt", "<cmd>Trouble diagnostics toggle<CR>", { desc = "Trouble: Workspace diagnostics" })
vim.keymap.set(
	"n",
	"<leader>ld",
	"<cmd>Trouble diagnostics toggle filter.buf=0<CR>",
	{ desc = "Trouble: Document diagnostics" }
)
local diagnostic_config = {
	[vim.diagnostic.severity.ERROR] = true,
	[vim.diagnostic.severity.WARN] = true,
	[vim.diagnostic.severity.HINT] = true,
	[vim.diagnostic.severity.INFO] = true,
}
local function toggle_diagnostic_severity(severity, name)
	diagnostic_config[severity] = not diagnostic_config[severity]

	local enabled_severities = {}
	for sev, enabled in pairs(diagnostic_config) do
		if enabled then
			table.insert(enabled_severities, sev)
		end
	end
	vim.diagnostic.config({
		virtual_text = {
			severity = enabled_severities,
		},
		signs = {
			severity = enabled_severities,
		},
		underline = {
			severity = enabled_severities,
		},
	})
	local status = diagnostic_config[severity] and "enabled" or "disabled"
	print(name .. " diagnostics " .. status)
end
vim.keymap.set("n", "<leader>le", function()
	toggle_diagnostic_severity(vim.diagnostic.severity.ERROR, "Error")
end, { desc = "Toggle ERROR diagnostics" })
vim.keymap.set("n", "<leader>lw", function()
	toggle_diagnostic_severity(vim.diagnostic.severity.WARN, "Warning")
end, { desc = "Toggle WARN diagnostics" })
vim.keymap.set("n", "<leader>lh", function()
	toggle_diagnostic_severity(vim.diagnostic.severity.HINT, "Hint")
end, { desc = "Toggle HINT diagnostics" })
vim.keymap.set("n", "<leader>li", function()
	toggle_diagnostic_severity(vim.diagnostic.severity.INFO, "Info")
end, { desc = "Toggle INFO diagnostics" })
vim.keymap.set("n", "<leader>la", function()
	local all_disabled = true
	for _, enabled in pairs(diagnostic_config) do
		if enabled then
			all_disabled = false
			break
		end
	end
	local new_state = all_disabled
	for severity, _ in pairs(diagnostic_config) do
		diagnostic_config[severity] = new_state
	end
	if new_state then
		vim.diagnostic.config({
			virtual_text = true,
			signs = true,
			underline = true,
		})
		print("All diagnostics enabled")
	else
		vim.diagnostic.config({
			virtual_text = false,
			signs = false,
			underline = false,
		})
		print("All diagnostics disabled")
	end
end, { desc = "Toggle ALL diagnostics" }) --#endregion

--#region Git (g)
vim.keymap.set("n", "<leader>g", "", { desc = "Git" })

vim.keymap.set("n", "<leader>gc", function()
	vim.cmd("Git add .")
	vim.cmd("Git commit")
end, { desc = "Git add all & commit" })

-- Git push
vim.keymap.set("n", "<leader>gp", function()
	vim.cmd("Git push")
end, { desc = "Git push" })

vim.keymap.set("n", "<leader>gP", function()
	vim.cmd("Git push --force")
end, { desc = "Git force push" })
-- Git pull with rebase
vim.keymap.set("n", "<leader>gi", function()
	vim.cmd("Git pull --rebase")
end, { desc = "Git pull with rebase" })

vim.keymap.set("n", "<leader>gh", function()
	vim.cmd("Git stash")
end, { desc = "Git stash" })

vim.keymap.set("n", "<leader>gm", function()
	vim.cmd("Git pull --no-rebase")
end, { desc = "Git pull with merge" })

vim.keymap.set("n", "<leader>gv", function()
	-- Ask the user for the branch name
	local branch_name = vim.fn.input("New branch name: ")
	if branch_name ~= "" then
		-- Create and checkout the new branch
		vim.cmd("Git checkout -b " .. branch_name)
	else
		print("Branch creation cancelled")
	end
end, { desc = "Create and switch to new branch" })

vim.keymap.set("n", "<leader>gu", function()
	vim.cmd("Git reset --soft HEAD~1")
end, { desc = "Git undo last commit and keep editing" })

vim.keymap.set("n", "<leader>gt", function()
	vim.cmd("Git push origin -f")
end, { desc = "Git undo last push" })

-- Git push and set upstream (leaves you in command mode to type branch name)
vim.keymap.set("n", "<leader>gn", ":Git push -u origin ", { desc = "Git push set upstream" })

-- Open Fugitive status
vim.keymap.set("n", "<leader>go", vim.cmd.Git, { desc = "Git: Show changed files" })

vim.keymap.set("n", "<leader>gl", function()
	vim.cmd("LazyGit")
end, { desc = "Open LazyGit" })

-- Undo tree
-- vim.keymap.set("n", "<leader>gu", vim.cmd.UndotreeToggle, { desc = "Toggle undo tree" })

-- Git worktrees (Telescope)
-- vim.keymap.set("n", "<leader>gw", function()
-- 	require("telescope").extensions.git_worktree.git_worktrees()
-- end, { desc = "List Git worktrees" })

-- vim.keymap.set("n", "<leader>gl", function()
-- 	require("telescope").extensions.git_worktree.create_git_worktree()
-- end, { desc = "Create Git worktree" })

-- Git branches (Snacks)
vim.keymap.set("n", "<leader>gb", function()
	require("snacks").picker.git_branches({ layout = "select" })
end, { desc = "Snacks: Pick and switch Git branches" })
--#endregion

--#region session (s)
vim.keymap.set("n", "<leader>s", "", { desc = "AutoSession" })
vim.keymap.set("n", "<leader>sr", "<cmd>AutoSession restore<cr>", { desc = "Restore session for cwd" })
vim.keymap.set("n", "<leader>ss", "<cmd>AutoSession save<cr>", { desc = "Save session for auto session root dir" })
vim.keymap.set("n", "<leader>sd", "<cmd>AutoSession delete<cr>", { desc = "Delete session for auto session root dir" })
vim.keymap.set("n", "<leader>st", "<cmd>AutoSession toggle<cr>", { desc = "Toggle autosession" })
--#endregion

--
--#region harpoon (h)
vim.keymap.set("n", "<leader>h", "", { desc = "Harpoon" })
local harpoon_cmd = function(method)
	return function()
		require("harpoon"):list()[method](require("harpoon"):list())
	end
end
vim.keymap.set("n", "<leader>ha", harpoon_cmd("add"), { desc = "Harpoon: Add file" })
vim.keymap.set("n", "<leader>hr", harpoon_cmd("remove"), { desc = "Harpoon: Remove file" })
-- Toggle menu
vim.keymap.set("n", "<leader>hh", function()
	local harpoon = require("harpoon")
	harpoon.ui:toggle_quick_menu(harpoon:list())
end, { desc = "Harpoon: Toggle menu" })
-- Select files 1-9
for i = 1, 9 do
	vim.keymap.set("n", "<leader>" .. i, function()
		require("harpoon"):list():select(i)
	end, { desc = "Harpoon: Go to file " .. i })
end
vim.keymap.set("n", "<leader>j", harpoon_cmd("prev"), { desc = "Harpoon: Previous file" })
vim.keymap.set("n", "<leader>k", harpoon_cmd("next"), { desc = "Harpoon: Next file" })
--#endregion

--#region Folding (z)
vim.keymap.set("n", "zz", function()
	require("ufo").openAllFolds()
end, { desc = "UFO: Open all folds" })
vim.keymap.set("n", "zc", function()
	require("ufo").closeAllFolds()
end, { desc = "UFO: Close all folds" })
--#endregion

--File Word Picker Changer (f)
vim.keymap.set("n", "<leader>f", "", { desc = "File Picker Changer" })
vim.keymap.set("n", "<leader>fc", function()
	require("snacks").picker.files({ cwd = "~/dotfiles/nvim/.config/nvim/lua" })
end, { desc = "Snacks: Find config file" })
vim.keymap.set("n", "<leader>fw", function()
	require("snacks").picker.grep_word()
end, { desc = "Snacks: Search visual selection or word" })
vim.keymap.set("n", "<leader>ft", function()
	require("snacks").picker.todo_comments()
end, { desc = "Snacks: Todo comments" })
vim.keymap.set("n", "<leader>fT", function()
	require("snacks").picker.todo_comments({ keywords = { "TODO", "FIX", "FIXME" } })
end, { desc = "Snacks: Todo/Fix/Fixme comments" })
vim.keymap.set("n", "<leader><leader>", function()
	require("telescope.builtin").find_files()
end, { desc = "Telescope: Find files" })
vim.keymap.set("n", "<leader>fo", function()
	require("telescope.builtin").live_grep()
end, { desc = "Telescope: Live grep" })
vim.keymap.set(
	"n",
	"<leader>fr",
	[[:%s/\<<C-r><C-w>\>/<C-r><C-w>/gI<Left><Left><Left>]],
	{ desc = "Replace word under cursor globally" }
)
--#endregion

--#region Todo
vim.keymap.set("n", "<leader>t", "", { desc = "Todo" })
vim.keymap.set("n", "<leader>tn", function()
	require("todo-comments").jump_next()
end, { desc = "Todo: Next comment" })
vim.keymap.set("n", "<leader>tp", function()
	require("todo-comments").jump_prev()
end, { desc = "Todo: Previous comment" })
--#endregion

--#region Quickfix (o)
-- Trouble keymaps
vim.keymap.set("n", "<leader>o", "", { desc = "Quickfix" })
vim.keymap.set("n", "<leader>oo", "<cmd>Trouble quickfix toggle<CR>", { desc = "Trouble: Quickfix list" })
vim.keymap.set("n", "<leader>ol", "<cmd>Trouble loclist toggle<CR>", { desc = "Trouble: Location list" })
vim.keymap.set("n", "<leader>ot", "<cmd>Trouble todo toggle<CR>", { desc = "Trouble: Todo list" })
vim.keymap.set("n", "<leader>sm", "<cmd>MaximizerToggle<CR>", { desc = "Maximize/minimize split window" })
--#endregion

--#region terminal
-- vim.keymap.set("n", "<leader>t", function()
--     vim.cmd("split | terminal")
-- end, { desc = "Open terminal in split" })
-- vim.keymap.set("t", "<Esc>", "<C-\\><C-n>", { desc = "Exit terminal mode" })
--#endregion

--[[
--Stars new tmux session from in here
vim.keymap.set("n", "<C-f>", "<cmd>silent !tmux neww tmux-sessionizer<CR>")

-- prevent x delete from registering when next paste
vim.keymap.set("n", "x", '"_x', opts)

-- tab stuff
vim.keymap.set("n", "<leader>to", "<cmd>tabnew<CR>")   --open new tab
vim.keymap.set("n", "<leader>tx", "<cmd>tabclose<CR>") --close current tab
vim.keymap.set("n", "<leader>tn", "<cmd>tabn<CR>")     --go to next
vim.keymap.set("n", "<leader>tp", "<cmd>tabp<CR>")     --go to pre
vim.keymap.set("n", "<leader>tf", "<cmd>tabnew %<CR>") --open current tab in new tab
]]
-- telescope
--local builtin = require('telescope.builtin')
--vim.keymap.set('n', '<leader><leader>', builtin.find_files, { desc = 'Telescope find files' })
--vim.keymap.set('n', '<leader>fg', builtin.live_grep, { desc = 'Telescope live grep' })
--vim.keymap.set('n', '<leader>fb', builtin.buffers, { desc = 'Telescope buffers' })
--vim.keymap.set('n', '<leader>fh', builtin.help_tags, { desc = 'Telescope help tags' })
--
-- vim.keymap.set("n", "<leader>th", function()
-- 	require("snacks").picker.colorschemes({ layout = "ivy" })
-- end, { desc = "Snacks: Pick color schemes" })
--
--
-- vim.keymap.set("n", "<leader>vh", function()
-- 	require("snacks").picker.help()
-- end, { desc = "Snacks: Help pages" })
