return {
    -- Setup Folding with nvim-ufo
    {
        "kevinhwang91/nvim-ufo",
        dependencies = {
            "kevinhwang91/promise-async",
        },
        config = function()
            require("ufo").setup({
                -- treesitter not required 
                -- ufo uses the same query files for folding (queries/<lang>/folds.scm)
                -- performance and stability are better than `foldmethod=nvim_treesitter#foldexpr()`-
                provider_selector = function(_, _, _)
                    return { "treesitter", "indent" }
                end,
                open_fold_hl_timeout = 0, -- Disable highlight timeout after opening
            })

            vim.o.foldenable = true
            vim.o.foldcolumn = '0' -- '0' is not bad
            -- foldlevel/foldlevelstart must both stay high. ufo needs a large
            -- foldlevel, and foldlevelstart=99 makes every newly opened window
            -- start fully unfolded instead of inheriting a clamped value.
            vim.o.foldlevel = 99
            vim.o.foldlevelstart = 99

            -- za to fold at cursor location is already enabled
            -- vim.keymap.set('n', 'zz', require('ufo').openAllFolds)
            -- vim.keymap.set('n', 'zc', require('ufo').closeAllFolds)

            -- ufo recomputes folds after writes, LSP attach and treesitter
            -- reparses. Those recomputes run against the *window's* foldlevel,
            -- so if anything left it at 0 the whole buffer collapses on :w.
            -- Re-assert the window-local value on the events that trigger a
            -- recompute; this keeps folds you opened manually open.
            local fold_group = vim.api.nvim_create_augroup("UfoKeepFoldsOpen", { clear = true })

            vim.api.nvim_create_autocmd({ "BufWinEnter", "BufWritePost", "LspAttach" }, {
                group = fold_group,
                pattern = "*",
                callback = function(args)
                    local win = vim.fn.bufwinid(args.buf)
                    if win == -1 then
                        return
                    end
                    -- Only raise a clamped foldlevel; never stomp on a level the
                    -- user lowered themselves with zm/zM during this session.
                    if vim.wo[win].foldlevel < 99 then
                        vim.wo[win].foldlevel = 99
                    end
                end,
            })
        end,
    }
}
