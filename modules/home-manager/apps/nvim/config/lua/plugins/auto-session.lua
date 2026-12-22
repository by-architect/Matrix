return {
	"rmagatti/auto-session",
	config = function()
		vim.o.sessionoptions = "blank,buffers,curdir,folds,help,tabpages,winsize,winpos,terminal,localoptions"

		local auto_session = require("auto-session")
		auto_session.setup({
			auto_restore = true,
			suppressed_dirs = { "~/", "~/Dev/", "~/Downloads", "~/Documents", "~/Desktop/" },

			-- Restore last opened file after session restore
			post_restore_cmds = {
				"if bufnr('#') != -1 | buffer # | endif",
			},
		})
	end,
}
