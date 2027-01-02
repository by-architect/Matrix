-- Open each file in its own buffer. Hidden buffers keep unsaved edits when
-- switching sections. Only files written by Neovim are candidates for upload.
local api = vim.api
local index = api.nvim_get_current_buf()
local buffers = {}
vim.cmd("syntax on")
vim.o.laststatus = 2
local function show_index()
  api.nvim_set_current_buf(index)
end
api.nvim_create_autocmd("BufRead", {
  pattern = { "*.jsonc", "*.nix" },
  callback = function(event)
    vim.bo[event.buf].filetype = vim.fn.fnamemodify(event.file, ":e")
    for _, key in ipairs({ "<BS>", "-" }) do
      vim.keymap.set("n", key, show_index, { buffer = event.buf, desc = "Show all Matrix configs" })
    end
  end,
})
api.nvim_create_autocmd("BufWinEnter", {
  pattern = { "Matrix", "*.jsonc", "*.nix" },
  callback = function(event)
    vim.wo.statusline = event.buf == index and "" or "%<%f %m%=  Backspace or - for all configs  %l:%c "
  end,
})
for row, line in ipairs(api.nvim_buf_get_lines(index, 0, -1, false)) do
  local path = line:match("^%[%w+%]%s+(.+)$")
  if path then
    buffers[row] = vim.fn.bufadd(path)
    vim.bo[buffers[row]].buflisted = true
  end
end

vim.bo[index].modifiable = false
vim.bo[index].buftype = "nofile"
vim.wo.cursorline = true
vim.cmd([[
  syntax match MatrixTitle /^Matrix .*/
  syntax match MatrixEnabled /^\[on\]/
  syntax match MatrixDisabled /^\[off\]/
  syntax match MatrixNew /^\[new\]/
  highlight default link MatrixTitle Title
  highlight default link MatrixEnabled String
  highlight default link MatrixDisabled Comment
  highlight default link MatrixNew Identifier
]])
vim.keymap.set("n", "<CR>", function()
  local buffer = buffers[api.nvim_win_get_cursor(0)[1]]
  if buffer then
    api.nvim_set_current_buf(buffer)
  end
end, { buffer = index })
vim.fn.search("^\\[main\\]")
