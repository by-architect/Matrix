local theme = require("theme")
return {
	"hrsh7th/nvim-cmp",
	event = "InsertEnter",
	branch = "main",
	dependencies = {
		"hrsh7th/cmp-buffer",
		"hrsh7th/cmp-path",
		"f3fora/cmp-spell",
		{
			"L3MON4D3/LuaSnip",
			version = "v2.*",
			build = "make install_jsregexp",
		},
		"saadparwaiz1/cmp_luasnip",
		"rafamadriz/friendly-snippets",
		"nvim-treesitter/nvim-treesitter",
		"onsails/lspkind.nvim",
		"roobert/tailwindcss-colorizer-cmp.nvim",
	},
	config = function()
		local cmp = require("cmp")
		local has_luasnip, luasnip = pcall(require, "luasnip")
		local lspkind = require("lspkind")
		local colorizer = require("tailwindcss-colorizer-cmp").formatter

		local rhs = function(keys)
			return vim.api.nvim_replace_termcodes(keys, true, true, true)
		end

		local lsp_kinds = {
			Class = " ",
			Color = " ",
			Constant = " ",
			Constructor = " ",
			Enum = " ",
			EnumMember = " ",
			Event = " ",
			Field = " ",
			File = " ",
			Folder = " ",
			Function = " ",
			Interface = " ",
			Keyword = " ",
			Method = " ",
			Module = " ",
			Operator = " ",
			Property = " ",
			Reference = " ",
			Snippet = " ",
			Struct = " ",
			Text = " ",
			TypeParameter = " ",
			Unit = " ",
			Value = " ",
			Variable = " ",
		}

		local column = function()
			local _line, col = unpack(vim.api.nvim_win_get_cursor(0))
			return col
		end

		local in_snippet = function()
			local session = require("luasnip.session")
			local node = session.current_nodes[vim.api.nvim_get_current_buf()]
			if not node then
				return false
			end
			local snippet = node.parent.snippet
			local snip_begin_pos, snip_end_pos = snippet.mark:pos_begin_end()
			local pos = vim.api.nvim_win_get_cursor(0)
			if pos[1] - 1 >= snip_begin_pos[1] and pos[1] - 1 <= snip_end_pos[1] then
				return true
			end
		end

		local in_whitespace = function()
			local col = column()
			return col == 0 or vim.api.nvim_get_current_line():sub(col, col):match("%s")
		end

		local in_leading_indent = function()
			local col = column()
			local line = vim.api.nvim_get_current_line()
			local prefix = line:sub(1, col)
			return prefix:find("^%s*$")
		end

		local shift_width = function()
			if vim.o.softtabstop <= 0 then
				return vim.fn.shiftwidth()
			else
				return vim.o.softtabstop
			end
		end

		local smart_bs = function(dedent)
			local keys = nil
			if vim.o.expandtab then
				if dedent then
					keys = rhs("<C-D>")
				else
					keys = rhs("<BS>")
				end
			else
				local col = column()
				local line = vim.api.nvim_get_current_line()
				local prefix = line:sub(1, col)
				if in_leading_indent() then
					keys = rhs("<BS>")
				else
					local previous_char = prefix:sub(#prefix, #prefix)
					if previous_char ~= " " then
						keys = rhs("<BS>")
					else
						keys = rhs("<C-\\><C-o>:set expandtab<CR><BS><C-\\><C-o>:set noexpandtab<CR>")
					end
				end
			end
			vim.api.nvim_feedkeys(keys, "nt", true)
		end

		local smart_tab = function(opts)
			local keys = nil
			if vim.o.expandtab then
				keys = "<Tab>"
			else
				local col = column()
				local line = vim.api.nvim_get_current_line()
				local prefix = line:sub(1, col)
				local in_leading_indent = prefix:find("^%s*$")
				if in_leading_indent then
					keys = "<Tab>"
				else
					local sw = shift_width()
					local previous_char = prefix:sub(#prefix, #prefix)
					local previous_column = #prefix - #previous_char + 1
					local current_column = vim.fn.virtcol({ vim.fn.line("."), previous_column }) + 1
					local remainder = (current_column - 1) % sw
					local move = remainder == 0 and sw or sw - remainder
					keys = (" "):rep(move)
				end
			end

			vim.api.nvim_feedkeys(rhs(keys), "nt", true)
		end

		local select_next_item = function(fallback)
			if cmp.visible() then
				cmp.select_next_item()
			else
				fallback()
			end
		end

		local select_prev_item = function(fallback)
			if cmp.visible() then
				cmp.select_prev_item()
			else
				fallback()
			end
		end

		local confirm = function(entry)
			local behavior = cmp.ConfirmBehavior.Replace
			if entry then
				local completion_item = entry.completion_item
				local newText = ""
				if completion_item.textEdit then
					newText = completion_item.textEdit.newText
				elseif type(completion_item.insertText) == "string" and completion_item.insertText ~= "" then
					newText = completion_item.insertText
				else
					newText = completion_item.word or completion_item.label or ""
				end

				local diff_after = math.max(0, entry.replace_range["end"].character + 1) - entry.context.cursor.col

				if entry.context.cursor_after_line:sub(1, diff_after) ~= newText:sub(-diff_after) then
					behavior = cmp.ConfirmBehavior.Insert
				end
			end
			cmp.confirm({ select = true, behavior = behavior })
		end

		require("luasnip.loaders.from_vscode").lazy_load()

		-- JetBrains-style highlight groups (DISABLED - let darcula-solid handle colors)
		--[[
        vim.api.nvim_create_autocmd({ "ColorScheme", "VimEnter" }, {
            pattern = "*",
            callback = function()
                -- Main completion popup
                vim.api.nvim_set_hl(0, "CmpNormal", { bg = theme.ui.surface, fg = theme.ui.fg })
                vim.api.nvim_set_hl(0, "CmpBorder", { fg = theme.ui.border, bg = theme.ui.surface })
                vim.api.nvim_set_hl(0, "CmpCursorLine", { bg = theme.ui.surfaceAlt })  -- Lighter selection
                vim.api.nvim_set_hl(0, "Pmenu", { bg = theme.ui.surface, fg = theme.ui.fg })
                vim.api.nvim_set_hl(0, "PmenuSel", { bg = theme.ui.surfaceAlt, fg = theme.ui.fg })  -- Better selection visibility

                -- Documentation popup
                vim.api.nvim_set_hl(0, "CmpDocNormal", { bg = theme.ui.surface, fg = theme.ui.fg })
                vim.api.nvim_set_hl(0, "CmpDocBorder", { fg = theme.ui.border, bg = theme.ui.surface })
                vim.api.nvim_set_hl(0, "CmpDocCursorLine", { bg = theme.ui.surfaceAlt })

                -- Ghost text (like IntelliJ's gray suggestion) - FORCE gray color
                vim.api.nvim_set_hl(0, "CmpGhostText", { fg = theme.ui.fgMuted, italic = true, force = true })

                -- Override any theme that might interfere
                vim.cmd("highlight! link CmpGhostText Comment")
                vim.cmd("highlight CmpGhostText guifg=" .. theme.ui.fgMuted .. " gui=italic")

                -- Item kind highlighting
                vim.api.nvim_set_hl(0, "CmpItemAbbrDeprecated", { fg = theme.ui.fgDim, strikethrough = true })
                vim.api.nvim_set_hl(0, "CmpItemAbbrMatch", { fg = theme.ui.warning, bold = true })
                vim.api.nvim_set_hl(0, "CmpItemAbbrMatchFuzzy", { fg = theme.ui.warning, bold = true })

                -- Kind-specific colors (JetBrains theme)
                vim.api.nvim_set_hl(0, "CmpItemKindVariable", { fg = theme.ansi.brightBlue })
                vim.api.nvim_set_hl(0, "CmpItemKindInterface", { fg = theme.ui.fg })
                vim.api.nvim_set_hl(0, "CmpItemKindText", { fg = theme.ui.fg })
                vim.api.nvim_set_hl(0, "CmpItemKindFunction", { fg = theme.ui.warning })
                vim.api.nvim_set_hl(0, "CmpItemKindMethod", { fg = theme.ui.warning })
                vim.api.nvim_set_hl(0, "CmpItemKindKeyword", { fg = theme.ansi.yellow })
                vim.api.nvim_set_hl(0, "CmpItemKindProperty", { fg = theme.ansi.brightBlue })
                vim.api.nvim_set_hl(0, "CmpItemKindUnit", { fg = theme.ansi.green })
                vim.api.nvim_set_hl(0, "CmpItemKindClass", { fg = theme.ui.warning })
                vim.api.nvim_set_hl(0, "CmpItemKindModule", { fg = theme.ansi.yellow })
                vim.api.nvim_set_hl(0, "CmpItemKindOperator", { fg = theme.ansi.yellow })
                vim.api.nvim_set_hl(0, "CmpItemKindReference", { fg = theme.ui.fg })
                vim.api.nvim_set_hl(0, "CmpItemKindTypeParameter", { fg = theme.ui.warning })
                vim.api.nvim_set_hl(0, "CmpItemKindSnippet", { fg = theme.ansi.green })
                vim.api.nvim_set_hl(0, "CmpItemKindConstructor", { fg = theme.ui.warning })
                vim.api.nvim_set_hl(0, "CmpItemKindField", { fg = theme.ansi.brightBlue })
                vim.api.nvim_set_hl(0, "CmpItemKindValue", { fg = theme.ansi.green })
                vim.api.nvim_set_hl(0, "CmpItemKindEnum", { fg = theme.ui.warning })
                vim.api.nvim_set_hl(0, "CmpItemKindEnumMember", { fg = theme.ansi.green })
                vim.api.nvim_set_hl(0, "CmpItemKindConstant", { fg = theme.ansi.brightBlue })
                vim.api.nvim_set_hl(0, "CmpItemKindStruct", { fg = theme.ui.warning })
                vim.api.nvim_set_hl(0, "CmpItemKindEvent", { fg = theme.ansi.green })
                vim.api.nvim_set_hl(0, "CmpItemKindFile", { fg = theme.ui.fg })
                vim.api.nvim_set_hl(0, "CmpItemKindFolder", { fg = theme.ui.fg })
                vim.api.nvim_set_hl(0, "CmpItemKindColor", { fg = theme.ui.fg })
            end,
        })
        --]]

		-- Apply highlights immediately and with delay to override any theme (DISABLED - let darcula-solid handle colors)
		--[[
        vim.schedule(function()
            vim.api.nvim_set_hl(0, "CmpGhostText", { fg = theme.ui.fgMuted, italic = true })
            vim.api.nvim_set_hl(0, "PmenuSel", { bg = theme.ui.surfaceAlt, fg = theme.ui.fg })
            vim.cmd("highlight CmpGhostText guifg=" .. theme.ui.fgMuted .. " gui=italic")
        end)
        --]]

		cmp.setup({
			experimental = {
				ghost_text = {
					hl_group = "CmpGhostText",
				},
			},
			completion = {
				completeopt = "menu,menuone,noselect",
				keyword_length = 1,
				keyword_pattern = [[\%(-\?\d\+\%(\.\d\+\)\?\|\h\w*\%(-\w*\)*\)]],
			},
			preselect = cmp.PreselectMode.Item,
			window = {
				documentation = {
					border = "none",
					scrollbar = false,
					col_offset = 1,
					side_padding = 1,
					-- winhighlight = "Normal:CmpDocNormal,FloatBorder:CmpDocBorder,CursorLine:CmpDocCursorLine,Search:None", -- DISABLED - let darcula-solid handle colors
				},
				completion = {
					border = "none",
					scrollbar = false,
					col_offset = 0,
					side_padding = 1,
					-- winhighlight = "Normal:CmpNormal,FloatBorder:CmpBorder,CursorLine:CmpCursorLine,Search:None", -- DISABLED - let darcula-solid handle colors
				},
			},
			snippet = {
				expand = function(args)
					luasnip.lsp_expand(args.body)
				end,
			},
			sources = cmp.config.sources({
				{ name = "luasnip" },
				{ name = "lazydev" },
				{ name = "nvim_lsp" },
				{ name = "vim-dadbod-completion" }, -- ADD THIS LINE
				{ name = "buffer" },
				{ name = "path" },
				{ name = "tailwindcss-colorizer-cmp" },
				{
					name = "spell",
					option = {
						enable_in_context = function()
							local ft = vim.bo.filetype
							return ft == "markdown" or ft == "text"
						end,
					},
				},
			}),
			mapping = cmp.mapping.preset.insert({
				["<C-e>"] = cmp.mapping.abort(),
				["<C-d>"] = cmp.mapping(function()
					cmp.close_docs()
				end, { "i", "s" }),

				["<C-f>"] = cmp.mapping.scroll_docs(4),
				["<C-b>"] = cmp.mapping.scroll_docs(-4),
				-- ["<C-j>"] = cmp.mapping(select_next_item),
				-- ["<C-k>"] = cmp.mapping(select_prev_item),
				["<Down>"] = cmp.mapping(select_next_item),
				["<Up>"] = cmp.mapping(select_prev_item),
				["<C-Space>"] = cmp.mapping.complete(),

				["<C-y>"] = cmp.mapping(function(fallback)
					if cmp.visible() then
						local entry = cmp.get_selected_entry()
						confirm(entry)
					else
						fallback()
					end
				end, { "i", "s" }),

				["<CR>"] = cmp.mapping(function(fallback)
					if cmp.visible() then
						local entry = cmp.get_selected_entry()
						confirm(entry)
					else
						fallback()
					end
				end, { "i", "s" }),

				["<S-Tab>"] = cmp.mapping(function(fallback)
					if cmp.visible() then
						cmp.select_prev_item()
					elseif has_luasnip and in_snippet() and luasnip.jumpable(-1) then
						luasnip.jump(-1)
					elseif in_leading_indent() then
						smart_bs(true)
					elseif in_whitespace() then
						smart_bs()
					else
						fallback()
					end
				end, { "i", "s" }),

				["<Tab>"] = cmp.mapping(function(_fallback)
					if cmp.visible() then
						local entries = cmp.get_entries()
						if #entries == 1 then
							confirm(entries[1])
						else
							cmp.select_next_item()
						end
					elseif has_luasnip and luasnip.expand_or_locally_jumpable() then
						luasnip.expand_or_jump()
					elseif in_whitespace() then
						smart_tab()
					else
						cmp.complete()
					end
				end, { "i", "s" }),
			}),
			formatting = {
				expandable_indicator = false,
				fields = { "kind", "abbr", "menu" },
				format = function(entry, vim_item)
					-- JetBrains-style kind icons with better spacing
					local kind_icons = {
						Class = "󰠱",
						Color = "󰏘",
						Constant = "󰏿",
						Constructor = "",
						Enum = "",
						EnumMember = "",
						Event = "",
						Field = "󰇽",
						File = "󰈙",
						Folder = "󰉋",
						Function = "󰊕",
						Interface = "",
						Keyword = "󰌋",
						Method = "󰆧",
						Module = "",
						Operator = "󰆕",
						Property = "󰜢",
						Reference = "",
						Snippet = "",
						Struct = "",
						Text = "",
						TypeParameter = "󰅲",
						Unit = "",
						Value = "󰎠",
						Variable = "󰂡",
					}

					-- Set kind icon and text
					vim_item.kind = string.format("%s %s", kind_icons[vim_item.kind] or "", vim_item.kind)

					-- JetBrains-style source indicators
					local source_menu = {
						buffer = "󰈙 Buffer",
						nvim_lsp = "󰒋 LSP",
						luasnip = "󰩫 Snippet",
						nvim_lua = " Lua",
						latex_symbols = "󰊄 LaTeX",
						["vim-dadbod-completion"] = "󰆼 DB",
						path = "󰉖 Path",
						spell = "󰓆 Spell",
						["tailwindcss-colorizer-cmp"] = "󰸌 TW",
					}

					vim_item.menu = source_menu[entry.source.name] or ""

					-- Limit width like IntelliJ
					local content = vim_item.abbr
					if #content > 35 then
						vim_item.abbr = content:sub(1, 32) .. "..."
					end

					-- Apply tailwind colorizer for CSS
					if entry.source.name == "nvim_lsp" then
						vim_item = colorizer(entry, vim_item)
					end

					return vim_item
				end,
			},
		})

		-- IMPORTANT: Setup vim-dadbod-completion for SQL filetypes
		vim.api.nvim_create_autocmd("FileType", {
			pattern = { "sql", "mysql", "plsql" },
			callback = function()
				cmp.setup.buffer({
					sources = {
						{ name = "vim-dadbod-completion" },
						{ name = "buffer" },
						{ name = "luasnip" },
					},
				})
			end,
		})
	end,
}
