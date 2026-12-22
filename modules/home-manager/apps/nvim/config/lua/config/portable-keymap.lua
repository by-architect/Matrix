-- Editing and navigation shortcuts shared with Neovim in OpenShell.
vim.g.mapleader = " "
vim.g.localleader = " "
vim.keymap.set("n", "<C-d>", "<C-d>zz", { desc = "Move down half page with cursor centered" })
vim.keymap.set("n", "<C-u>", "<C-u>zz", { desc = "Move up half page with cursor centered" })
vim.keymap.set("n", "n", "nzzzv", { desc = "Next search result centered" })
vim.keymap.set("n", "N", "Nzzzv", { desc = "Previous search result centered" })
vim.keymap.set("v", "<", "<gv", { desc = "Indent left and reselect" })
vim.keymap.set("v", ">", ">gv", { desc = "Indent right and reselect" })
vim.keymap.set("v", "J", ":m '>+1<CR>gv=gv", { desc = "Move lines down in visual selection" })
vim.keymap.set("v", "K", ":m '<-2<CR>gv=gv", { desc = "Move lines up in visual selection" })
vim.keymap.set("x", "<leader>p", [["_dP]], { desc = "Paste without yanking replaced text" })
vim.keymap.set("v", "p", '"_dp', { desc = "Paste without yanking deleted text" })
vim.keymap.set({ "n", "v" }, "<leader>d", [["_d]], { desc = "Delete without yanking" })
vim.keymap.set("n", "<ESC>", "<Cmd>nohl<CR>", { desc = "Clear search highlight", silent = true })

vim.keymap.set("n", "<leader>i", "A{<CR>}<Esc>O", { desc = "Open braces on new line" })
vim.keymap.set("n", "Q", "<nop>", { desc = "Disable Ex mode" })
vim.api.nvim_create_autocmd("TextYankPost", {
	desc = "Highlight when yanking (copying) text",
	group = vim.api.nvim_create_augroup("kickstart-highlight-yank", { clear = true }),
	callback = function()
		vim.hl.on_yank()
	end,
})
vim.keymap.set("n", "<leader>o", "<C-w>v", { desc = "Split window vertically" })
vim.keymap.set("n", "<leader>b", "<C-w>s", { desc = "Split window horizontally" })
