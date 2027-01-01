local theme = require("theme")
return {
	"nvim-lualine/lualine.nvim",
	dependencies = { "nvim-tree/nvim-web-devicons" },
	config = function()
		local lualine = require("lualine")
		local lazy_status = require("lazy.status")

		local function refresh()
			local ui = theme.ui
			local function mode(accent)
				return {
					a = { fg = ui.bgAlt, bg = accent, gui = "bold" },
					b = { fg = ui.fg, bg = ui.surfaceAlt },
					c = { fg = ui.fg, bg = ui.bgAlt },
				}
			end

			lualine.setup({
				options = {
					theme = {
						normal = mode(ui.accent),
						insert = mode(ui.success),
						visual = mode(theme.ansi.magenta),
						replace = mode(ui.error),
						command = mode(ui.warning),
						inactive = mode(ui.fgDim),
					},
					component_separators = { left = "|", right = "|" },
					section_separators = { left = "|", right = "" },
				},
				sections = {
					lualine_a = { { "mode", fmt = function(str) return " " .. str end } },
					lualine_b = { { "branch", icon = { "", color = { fg = ui.accentAlt } }, "|" } },
					lualine_c = {
						{ "diff", colored = true, symbols = { added = " ", modified = " ", removed = " " } },
						{ "filename", file_status = true, path = 0 },
					},
					lualine_x = {
						{ lazy_status.updates, cond = lazy_status.has_updates, color = { fg = ui.warning } },
						{ "filetype" },
					},
				},
			})
		end

		refresh()
		vim.api.nvim_create_autocmd("User", { pattern = "MatrixTheme", callback = refresh })
	end,
}
