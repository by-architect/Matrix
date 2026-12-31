-- Open each file in its own buffer. Hidden buffers keep unsaved edits when
-- switching sections. Only files written by Neovim are candidates for upload.
local api = vim.api
local index = api.nvim_get_current_buf()
local buffers = {}
vim.cmd("syntax on")
api.nvim_create_autocmd("BufRead", {
  pattern = { "*.jsonc", "*.nix" },
  callback = function(event)
    vim.bo[event.buf].filetype = vim.fn.fnamemodify(event.file, ":e")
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
vim.keymap.set("n", "-", function()
  api.nvim_set_current_buf(index)
end)
vim.fn.search("^\\[main\\]")
