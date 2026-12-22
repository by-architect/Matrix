-- :Codeium Auth
--
-- 1. Pre-declare functions so Lua knows about them
local setup_codeium

-- 2. Plugin Definition
local spec = {
	"Exafunction/codeium.nvim",
	dependencies = {
		"nvim-lua/plenary.nvim",
	},
	config = function()
		setup_codeium()
	end,
}

-- =============================================================================
-- 3. FUNCTION IMPLEMENTATIONS (At the bottom)
-- =============================================================================

setup_codeium = function()
	require("codeium").setup({
		-- Disable the standard completion menu integration (we want ghost text instead)
		enable_cmp_source = false,

		-- Enable the VS Code style "Ghost Text"
		virtual_text = {
			enabled = true,

			-- CUSTOM KEYBINDINGS
			key_bindings = {
				accept = "<C-b>",
				next = "<C-j>",
				prev = "<C-k>",
				accept_word = false,
				accept_line = false,
				clear = "<C-x>", -- Ctrl + x to clear the AI suggestion
			},
		},
	})
end

-- 4. Return the configured spec back to Lazy.nvim
return spec
