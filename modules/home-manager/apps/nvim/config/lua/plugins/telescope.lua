return {
	"nvim-telescope/telescope.nvim",
	-- Tracks the latest stable tag rather than a hard-pinned one. The pin
	-- this replaces, 0.1.8, called `require("nvim-treesitter.parsers").ft_to_lang`,
	-- and treesitter.lua moving to nvim-treesitter's main branch turned that
	-- module into a plain table of parser definitions with no functions on
	-- it -- so the call went nil and every preview that tried to highlight
	-- died at previewers/utils.lua:135. Upstream fixed it in v0.2.0, which
	-- reads the filetype through core's `vim.treesitter.language.get_lang`
	-- and drops the nvim-treesitter dependency altogether: exactly the
	-- coupling that broke here. `version = "*"` is what upstream documents,
	-- and a floating stable tag is what keeps this from rotting into the
	-- next Neovim release the way 0.1.8 did.
	version = "*",
	-- Still required by v0.2.x.
	dependencies = { "nvim-lua/plenary.nvim" },
	config = function()
		local telescope = require("telescope")
		local actions = require("telescope.actions")

		telescope.setup({
			defaults = {
				mappings = {
					i = {
						["<C-b>"] = actions.select_horizontal,
						["<C-o>"] = actions.select_vertical,
						-- Open in tmux horizontal split
						-- ["<C-x>"] = function(prompt_bufnr)
						-- 	local selection = require("telescope.actions.state").get_selected_entry()
						-- 	actions.close(prompt_bufnr)
						-- 	vim.cmd("silent !tmux split-window -h 'nvim " .. selection.path .. "'")
						-- end,
						--
						-- -- Open in tmux vertical split
						-- ["<C-v>"] = function(prompt_bufnr)
						-- 	local selection = require("telescope.actions.state").get_selected_entry()
						-- 	actions.close(prompt_bufnr)
						-- 	vim.cmd("silent !tmux split-window -v 'nvim " .. selection.path .. "'")
						-- end,
					},
					n = {
						["<C-b>"] = actions.select_horizontal,
						["<C-o>"] = actions.select_vertical,
						-- ["<C-x>"] = function(prompt_bufnr)
						-- 	local selection = require("telescope.actions.state").get_selected_entry()
						-- 	actions.close(prompt_bufnr)
						-- 	vim.cmd("silent !tmux split-window -h 'nvim " .. selection.path .. "'")
						-- end,
						--
						-- ["<C-v>"] = function(prompt_bufnr)
						-- 	local selection = require("telescope.actions.state").get_selected_entry()
						-- 	actions.close(prompt_bufnr)
						-- 	vim.cmd("silent !tmux split-window -v 'nvim " .. selection.path .. "'")
						-- end,
					},
				},
			},
			extensions = {
				fyler_zoxide = {
					-- Extension configuration
				},
			},
		})
	end,
} --   keys = {
--   { "<leader><leader>", function() require("telescope.builtin").find_files() end, desc = "Find Files" },
--   { "<leader>fo",       function() require("telescope.builtin").live_grep()  end, desc = "Live Grep"  },
-- }
