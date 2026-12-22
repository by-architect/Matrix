return {
    {
        "nvim-treesitter/nvim-treesitter",
        -- master is explicitly unsupported on Neovim 0.12 (the version this
        -- config runs), which is why every markdown buffer crashed the
        -- highlighter: master's query_predicates.lua still assumes query
        -- captures are single nodes, but 0.12 made them lists, so
        -- `#set-lang-from-info-string!` handed a list to `node:range()` and
        -- blew up. main is the maintained branch for 0.11+/0.12.
        branch = "main",
        -- main does not support lazy-loading.
        lazy = false,
        build = ":TSUpdate",
        config = function()
            -- ensure these language parsers are installed
            require("nvim-treesitter").install({
                "json",
                "javascript",
                "typescript",
                "tsx",
                "go",
                "yaml",
                "html",
                "css",
                "python",
                "http",
                "prisma",
                "markdown",
                "markdown_inline",
                "svelte",
                "graphql",
                "bash",
                "lua",
                "vim",
                "dockerfile",
                "gitignore",
                "query",
                "vimdoc",
                "kotlin",
                "c",
                "qmljs",
                "qmldir",
                "java",
                "rust",
                "ron",
                "regex",
                "scss",
                "vue",
                -- No "norg": nvim-treesitter's main branch ships no such
                -- parser (its grammar lives with neorg, which this config
                -- does not install), so asking for it only printed
                -- "skipping unsupported language: norg" on every start.
                "typst",
                -- NOTE: latex requires `tree-sitter generate` at install time,
                -- which is broken by a CLI flag removed in tree-sitter-cli 0.26.x
                -- (nvim-treesitter still passes --no-bindings). Left out until
                -- either side updates.
            })

            -- main branch no longer bundles a `configs` module: highlighting,
            -- indentation and incremental selection are wired up by hand.
            vim.api.nvim_create_autocmd("FileType", {
                group = vim.api.nvim_create_augroup("UserTreesitterStart", { clear = true }),
                callback = function(args)
                    if pcall(vim.treesitter.start, args.buf) then
                        vim.bo[args.buf].indentexpr = "v:lua.require'nvim-treesitter'.indentexpr()"
                    end
                end,
            })

            -- Incremental selection (<C-space> to grow the selection to the
            -- enclosing node), reimplemented since main dropped that module.
            local function init_selection()
                local node = vim.treesitter.get_node()
                if not node then
                    return
                end
                vim.cmd("normal! m`")
                local start_row, start_col, end_row, end_col = node:range()
                vim.api.nvim_win_set_cursor(0, { start_row + 1, start_col })
                vim.cmd("normal! v")
                vim.api.nvim_win_set_cursor(0, { end_row + 1, math.max(end_col - 1, 0) })
            end

            local function node_incremental()
                local node = vim.treesitter.get_node()
                if not node then
                    return
                end
                local parent = node:parent()
                if not parent then
                    return
                end
                local start_row, start_col, end_row, end_col = parent:range()
                vim.api.nvim_win_set_cursor(0, { start_row + 1, start_col })
                vim.cmd("normal! v")
                vim.api.nvim_win_set_cursor(0, { end_row + 1, math.max(end_col - 1, 0) })
            end

            vim.keymap.set("n", "<C-space>", init_selection)
            vim.keymap.set("v", "<C-space>", node_incremental)
        end,
    },
    -- NOTE: js,ts,jsx,tsx Auto Close Tags
    {
        "windwp/nvim-ts-autotag",
        enabled = true,
        ft = { "html", "xml", "javascript", "typescript", "javascriptreact", "typescriptreact", "svelte" },
        config = function()
            -- Independent nvim-ts-autotag setup
            require("nvim-ts-autotag").setup({
                opts = {
                    enable_close = true,           -- Auto-close tags
                    enable_rename = true,          -- Auto-rename pairs
                    enable_close_on_slash = false, -- Disable auto-close on trailing `</`
                },
                per_filetype = {
                    ["html"] = {
                        enable_close = true, -- Disable auto-closing for HTML
                    },
                    ["typescriptreact"] = {
                        enable_close = true, -- Explicitly enable auto-closing (optional, defaults to `true`)
                    },
                },
            })
        end,
    },
}
