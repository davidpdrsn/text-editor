/// The Lua for the commands the app adds to Neovim's: copying to and
/// pasting from the system clipboard, and the whole text as a text object.
/// `VimSession` runs it after `nvimSetup`.
let nvimCommands = #"""
local api = vim.api

local function map(modes, lhs, rhs, opts)
  vim.keymap.set(modes, lhs, rhs, vim.tbl_extend('force', { silent = true }, opts or {}))
end

-- An operator: the keys that make Neovim call fn with the motion's type,
-- 'char', 'line' or 'block', and the '[ and '] marks around the text. In
-- visual mode the selection is the text. `.` repeats it.
local function operator(fn)
  return function()
    TextEditor.operatorfunc = fn
    vim.o.operatorfunc = 'v:lua.TextEditor.operatorfunc'
    return 'g@'
  end
end

local regionTypes = { char = 'v', line = 'V', block = '\22' }

-- Each line's part of the text between the '[ and '] marks, as 0-based
-- rows and byte columns, end exclusive.
local function regionParts(type)
  local parts = {}
  for _, part in ipairs(vim.fn.getregionpos(vim.fn.getpos("'["), vim.fn.getpos("']"), { type = regionTypes[type] })) do
    local start, finish = part[1], part[2]
    local line = api.nvim_buf_get_lines(0, start[2] - 1, start[2], true)[1]
    parts[#parts + 1] = { row = start[2] - 1, from = start[3] - 1, to = math.min(finish[3], #line) }
  end
  return parts
end

-- cp{motion} and cp in visual mode copy to the system clipboard, and cP
-- copies lines. They leave the unnamed register as it was, so p still
-- puts what was yanked last. Copying changes nothing, so `.` still
-- repeats the last change.
local unnamed
local function copy()
  unnamed = { vim.fn.getreg('"', 1, true), vim.fn.getregtype('"') }
  return '"+y'
end
api.nvim_create_autocmd('TextYankPost', {
  callback = function()
    if unnamed and vim.v.event.regname == '+' then
      vim.fn.setreg('"', unnamed[1], unnamed[2])
      unnamed = nil
    end
  end,
})
map({ 'n', 'x' }, 'cp', copy, { expr = true })
map('n', 'cP', function() return copy() .. 'y' end, { expr = true })

-- cv{motion} and cv in visual mode replace the text with the system
-- clipboard, and cV puts it on a new line below.
-- The clipboard's lines. Text that ends with a newline ends with an empty
-- line, which lines pasted as whole lines leave out.
local function clipboard()
  return vim.fn.getreg('+', 1, true)
end
local function clipboardLines()
  local lines = clipboard()
  if #lines > 1 and lines[#lines] == '' then
    table.remove(lines)
  end
  return lines
end
map({ 'n', 'x' }, 'cv', operator(function(type)
  local lines = clipboard()
  local parts = regionParts(type)
  if type == 'line' then
    api.nvim_buf_set_lines(0, parts[1].row, parts[#parts].row + 1, true, clipboardLines())
    api.nvim_win_set_cursor(0, { parts[1].row + 1, 0 })
  elseif type == 'char' then
    local first, last = parts[1], parts[#parts]
    api.nvim_buf_set_text(0, first.row, first.from, last.row, last.to, lines)
    api.nvim_win_set_cursor(0, { first.row + 1, first.from })
  else
    -- Each line of the block gets the clipboard's text, as c does in
    -- visual block mode.
    local text = { table.concat(lines, ' ') }
    for i = #parts, 1, -1 do
      api.nvim_buf_set_text(0, parts[i].row, parts[i].from, parts[i].row, parts[i].to, text)
    end
    api.nvim_win_set_cursor(0, { parts[1].row + 1, parts[1].from })
  end
end), { expr = true })
map('n', 'cV', function()
  api.nvim_put(clipboardLines(), 'l', true, true)
end)

-- ae is the whole text, and ie the same without blank lines at the start
-- and end. Both are linewise.
local function selectLines(first, last)
  vim.cmd("normal! m'")
  if api.nvim_get_mode().mode:match('^[vV\22]') then
    vim.cmd('normal! \27')
  end
  api.nvim_win_set_cursor(0, { first, 0 })
  vim.cmd('normal! V')
  api.nvim_win_set_cursor(0, { last, 0 })
end
map({ 'o', 'x' }, 'ae', function()
  selectLines(1, api.nvim_buf_line_count(0))
end)
map({ 'o', 'x' }, 'ie', function()
  local lines = api.nvim_buf_get_lines(0, 0, -1, true)
  local first, last = 1, #lines
  while first < last and lines[first] == '' do first = first + 1 end
  while last > first and lines[last] == '' do last = last - 1 end
  selectLines(first, last)
end)
"""#
