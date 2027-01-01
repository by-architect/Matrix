-- Keep this table alive for plugins that call require("theme") once.
local dir = (vim.env.XDG_CONFIG_HOME or (vim.env.HOME .. "/.config")) .. "/matrix/theme"
local file = dir .. "/current/nvim.json"
local function read(path)
  local stream = io.open(path, "r")
  if not stream then return end
  local text = stream:read("*a")
  stream:close()
  local ok, data = pcall(vim.json.decode, text)
  if ok and type(data) == "table" and data.ui and data.ansi then return data end
end

local theme = read(file) or read(dir .. "/nvim-default.json") or { ui = {}, ansi = {} }

-- Darcula supplies syntax colors. Keep surfaces, selections and accents in
-- sync with the terminal, including an already open editor.
local function highlight()
  local ui = theme.ui
  if not ui.bg then return end
  local groups = {
    Normal = { bg = ui.bg, fg = ui.fg },
    NormalFloat = { bg = ui.surface, fg = ui.fg },
    FloatBorder = { bg = ui.surface, fg = ui.border },
    CursorLine = { bg = ui.surface },
    CursorLineNr = { fg = ui.accent, bold = true },
    LineNr = { fg = ui.fgDim },
    Visual = { bg = ui.selectionBg, fg = ui.selectionFg },
    Pmenu = { bg = ui.surface, fg = ui.fg },
    PmenuSel = { bg = ui.selectionBg, fg = ui.selectionFg },
    WilderPopupMenu = { bg = ui.surface, fg = ui.fg },
    WilderAccent = { bg = ui.bgAlt, fg = theme.ansi.brightCyan },
    Search = { bg = ui.accent, fg = ui.bgAlt },
    DiagnosticError = { fg = ui.error },
    DiagnosticWarn = { fg = ui.warning },
    DiagnosticInfo = { fg = ui.info },
  }
  for name, style in pairs(groups) do vim.api.nvim_set_hl(0, name, style) end
end

function theme.setup()
  highlight()
  -- Watch the parent because every apply replaces the current symlink.
  local watcher = vim.uv.new_fs_event()
  if not watcher then return end
  watcher:start(dir, {}, vim.schedule_wrap(function(err, filename)
    if err or filename ~= "current" then return end
    local next_theme = read(file)
    if not next_theme then return end
    for key, value in pairs(next_theme) do theme[key] = value end
    highlight()
    vim.api.nvim_exec_autocmds("User", { pattern = "MatrixTheme" })
    vim.cmd.redraw()
  end))
  vim.api.nvim_create_autocmd("VimLeavePre", {
    once = true, callback = function() watcher:close() end,
  })
end

return theme
