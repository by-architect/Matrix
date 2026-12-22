-- 1. Pre-declare functions so Lua knows about them
local goto_smart_diagnostic
local on_lsp_attach
local setup_diagnostics
local setup_servers

-- 2. Plugin Definition
local spec = {
	"neovim/nvim-lspconfig",
	event = { "BufReadPre", "BufNewFile" },
	dependencies = {
		"hrsh7th/cmp-nvim-lsp",
		{ "antosha417/nvim-lsp-file-operations", config = true },
	},
	config = function()
		-- Configure UI and Servers
		setup_diagnostics()
		setup_servers()

		-- Register the LSP Keybinds autocmd
		vim.api.nvim_create_autocmd("LspAttach", {
			group = vim.api.nvim_create_augroup("UserLspConfig", {}),
			callback = on_lsp_attach,
		})
	end,
}

-- =============================================================================
-- 3. FUNCTION IMPLEMENTATIONS (At the bottom)
-- =============================================================================

-- Smart diagnostic jumping helper
goto_smart_diagnostic = function(dir)
	local diags = vim.diagnostic.get(0) -- 0 means current buffer
	if #diags == 0 then
		return
	end

	-- Find the highest severity present in the file (1: Error, 2: Warn, 3: Info, 4: Hint)
	local target_severity = nil
	for s = 1, 4 do
		for _, d in ipairs(diags) do
			if d.severity == s then
				target_severity = s
				break
			end
		end
		if target_severity then
			break
		end
	end

	-- Jump to the diagnostic using the modern API
	vim.diagnostic.jump({
		count = dir, -- 1 for forward, -1 for backward
		severity = target_severity,
		float = true, -- Automatically open the floating error message
	})
end

-- Runs every time an LSP attaches to a buffer (Keybinds go here)
on_lsp_attach = function(ev)
	local opts = { buffer = ev.buf, silent = true }

	opts.desc = "Show LSP references"
	vim.keymap.set("n", "gr", "<cmd>Telescope lsp_references<CR>", opts)

	opts.desc = "Go to declaration"
	vim.keymap.set("n", "gD", vim.lsp.buf.declaration, opts)

	opts.desc = "Show LSP definitions"
	vim.keymap.set("n", "gd", "<cmd>Telescope lsp_definitions<CR>", opts)

	opts.desc = "Show LSP implementations"
	vim.keymap.set("n", "gi", "<cmd>Telescope lsp_implementations<CR>", opts)

	opts.desc = "Show LSP type definitions"
	vim.keymap.set("n", "gt", "<cmd>Telescope lsp_type_definitions<CR>", opts)

	opts.desc = "See available code actions"
	vim.keymap.set({ "n", "v" }, "<leader><enter>", function()
		vim.lsp.buf.code_action()
	end, opts)

	opts.desc = "Smart rename"
	vim.keymap.set("n", "<leader>rn", vim.lsp.buf.rename, opts)

	opts.desc = "Show buffer diagnostics"
	vim.keymap.set("n", "<leader>D", "<cmd>Telescope diagnostics bufnr=0<CR>", opts)

	opts.desc = "Show line diagnostics"
	vim.keymap.set("n", "<leader>d", vim.diagnostic.open_float, opts)

	opts.desc = "Go to next diagnostic (Error > Warn > Info)"
	vim.keymap.set("n", "<C-n>", function()
		goto_smart_diagnostic(1)
	end, opts)

	opts.desc = "Go to previous diagnostic (Error > Warn > Info)"
	vim.keymap.set("n", "<C-p>", function()
		goto_smart_diagnostic(-1)
	end, opts)

	opts.desc = "Show documentation for what is under cursor"
	vim.keymap.set("n", "K", vim.lsp.buf.hover, opts)

	opts.desc = "Restart LSP"
	vim.keymap.set("n", "<leader>rs", ":LspRestart<CR>", opts)

	opts.desc = "Show signature help"
	vim.keymap.set("i", "<C-h>", function()
		vim.lsp.buf.signature_help()
	end, opts)
end

-- Configures diagnostic signs and virtual text
setup_diagnostics = function()
	local signs = {
		[vim.diagnostic.severity.ERROR] = " ",
		[vim.diagnostic.severity.WARN] = " ",
		[vim.diagnostic.severity.HINT] = "󰠠 ",
		[vim.diagnostic.severity.INFO] = " ",
	}

	vim.diagnostic.config({
		signs = {
			text = signs,
		},
		virtual_text = true,
		underline = true,
		update_in_insert = false,
	})
end

-- Configures and enables all LSP servers
setup_servers = function()
	local cmp_nvim_lsp = require("cmp_nvim_lsp")
	local capabilities = cmp_nvim_lsp.default_capabilities()

	-- Global LSP settings (applied to all servers)
	vim.lsp.config("*", {
		capabilities = capabilities,
	})

	-- lua_ls
	vim.lsp.config("lua_ls", {
		settings = {
			Lua = {
				diagnostics = { globals = { "vim" } },
				completion = { callSnippet = "Replace" },
				workspace = {
					library = {
						[vim.fn.expand("$VIMRUNTIME/lua")] = true,
						[vim.fn.stdpath("config") .. "/lua"] = true,
					},
				},
			},
		},
	})
	vim.lsp.enable("lua_ls")

	-- emmet_language_server
	vim.lsp.config("emmet_language_server", {
		filetypes = {
			"css",
			"eruby",
			"html",
			"javascript",
			"javascriptreact",
			"less",
			"sass",
			"scss",
			"pug",
			"typescriptreact",
		},
		init_options = {
			includeLanguages = {},
			excludeLanguages = {},
			extensionsPath = {},
			preferences = {},
			showAbbreviationSuggestions = true,
			showExpandedAbbreviation = "always",
			showSuggestionsAsSnippets = false,
			syntaxProfiles = {},
			variables = {},
		},
	})
	vim.lsp.enable("emmet_language_server")

	-- emmet_ls
	vim.lsp.config("emmet_ls", {
		filetypes = {
			"html",
			"typescriptreact",
			"javascriptreact",
			"css",
			"sass",
			"scss",
			"less",
			"svelte",
		},
	})
	vim.lsp.enable("emmet_ls")

	-- ts_ls (TypeScript/JavaScript)
	vim.lsp.config("ts_ls", {
		filetypes = {
			"javascript",
			"javascriptreact",
			"typescript",
			"typescriptreact",
		},
		single_file_support = true,
		init_options = {
			preferences = {
				includeCompletionsForModuleExports = true,
				includeCompletionsForImportStatements = true,
			},
		},
	})
	vim.lsp.enable("ts_ls")

	-- nil (Nix Language Server)
	vim.lsp.config("nil", {})
	vim.lsp.enable("nil")

	-- qmlls
	vim.lsp.config("qmlls", {
		cmd = { "qmlls-wrapped" },
		filetypes = { "qml" },
		single_file_support = true,
	})
	vim.lsp.enable("qmlls")

	-- gopls
	vim.lsp.config("gopls", {
		settings = {
			gopls = {
				analyses = { unusedparams = true },
				staticcheck = true,
				gofumpt = true,
			},
		},
	})
	vim.lsp.enable("gopls")

	-- marksman (from nixpkgs, see nvim/default.nix, not Mason -- see mason.lua)
	vim.lsp.config("marksman", {})
	vim.lsp.enable("marksman")

	-- omnisharp (C#)
	-- NOTE: do NOT override `cmd` here. lspconfig's default omnisharp cmd
	-- includes the required `--languageserver` flag (and picks the `OmniSharp`
	-- binary that nixpkgs ships). Overriding cmd with a bare { "OmniSharp" }
	-- launches it without --languageserver, so it never attaches.
	vim.lsp.config("omnisharp", {
		settings = {
			FormattingOptions = {
				EnableEditorConfigSupport = true,
			},
			RoslynExtensionsOptions = {
				EnableAnalyzersSupport = true,
				EnableImportCompletion = true,
			},
		},
	})
	vim.lsp.enable("omnisharp")
end

-- 4. Return the configured spec back to Lazy.nvim
return spec
