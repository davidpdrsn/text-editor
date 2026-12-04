/// The Lua that `VimSession` runs in Neovim at start. It loads the text,
/// reports the mode and cursor, and hands what depends on the window back
/// to the app: moving by display line, scrolling, the find bar and the
/// clipboard.
///
/// Called through RPC with the buffer's lines.
let nvimSetup = #"""
local lines = ...
local api = vim.api
-- The app talks to Neovim over stdio, since it starts it with --embed.
local chan
for _, info in ipairs(api.nvim_list_chans()) do
  if info.stream == 'stdio' then chan = info.id end
end
TextEditor = { chan = chan }

-- Load the text without making the load undoable.
vim.bo.undolevels = -1
api.nvim_buf_set_lines(0, 0, -1, false, lines)
vim.bo.undolevels = 10000
vim.bo.modified = false

vim.o.swapfile = false
vim.o.more = false
vim.o.shortmess = 'aoOstTWIcCFS'
vim.o.backspace = 'indent,eol,start'
vim.o.autoindent = true
vim.o.copyindent = true
vim.o.startofline = false
vim.o.tabstop = 4
vim.o.shiftwidth = 4
vim.o.textwidth = 0
vim.o.timeout = false

-- The system clipboard, through the app, as the + and * registers. Other
-- yanks and deletes stay in Neovim's registers.
local function copy(lines, regtype)
  vim.rpcnotify(chan, 'clipboard_set', lines, regtype)
end
local function paste()
  return vim.rpcrequest(chan, 'clipboard_get')
end
vim.g.clipboard = {
  name = 'TextEditor',
  copy = { ['+'] = copy, ['*'] = copy },
  paste = { ['+'] = paste, ['*'] = paste },
  cache_enabled = 0,
}

-- The changes to the buffer since the last state, each as the lines
-- first..<last that became new lines. Neovim makes them in the middle of
-- a command, before it moves the cursor, so they go to the app with the
-- state after the command. Then the app never draws the new text with the
-- old cursor.
local changes = {}

-- The changes, mode and cursor. getpos('v') is the other end of a visual
-- selection. curswant is huge after $ in visual block mode.
function TextEditor.state()
  local cursor = api.nvim_win_get_cursor(0)
  local v = vim.fn.getpos('v')
  local toEnd = vim.fn.winsaveview().curswant >= 2147483647
  local sent = changes
  changes = {}
  vim.rpcnotify(chan, 'state', sent, api.nvim_get_mode().mode, cursor[1] - 1, cursor[2], v[2] - 1, v[3] - 1, toEnd)
end

-- Sends the changes the app doesn't have yet, before a notification
-- about the text after them.
function TextEditor.sendChanges()
  if #changes > 0 then TextEditor.state() end
end

-- Sends the state once the command that changed it is done, or waits for
-- a key, such as after an operator. TextChanged and CursorMoved come
-- then too, once no keys are left, but not while a mapping waits for a
-- key, and not for a change of mode alone. A state sent at once from the
-- middle of a command would show the app where the command passed
-- through, such as the start of the text in yae, and scroll there.
local stateScheduled = false
local function scheduleState()
  if stateScheduled then return end
  stateScheduled = true
  vim.schedule(function()
    stateScheduled = false
    TextEditor.state()
  end)
end
api.nvim_create_autocmd(
  { 'CursorMoved', 'CursorMovedI', 'TextChanged', 'TextChangedI', 'TextChangedP' },
  { callback = TextEditor.state }
)
api.nvim_create_autocmd('ModeChanged', { callback = scheduleState })

local function map(modes, lhs, rhs)
  vim.keymap.set(modes, lhs, rhs, { silent = true })
end

-- Only the app knows where lines wrap, so it moves the cursor by display
-- line and answers with the new position.
function TextEditor.displayLine(direction)
  local cursor = api.nvim_win_get_cursor(0)
  local target = vim.rpcrequest(chan, 'display_line', cursor[1] - 1, cursor[2], direction * vim.v.count1)
  if target ~= vim.NIL then
    api.nvim_win_set_cursor(0, { target[1] + 1, target[2] })
  end
end
local function displayLine(direction)
  return function() TextEditor.displayLine(direction) end
end
map({ 'n', 'x' }, 'j', displayLine(1))
map({ 'n', 'x' }, 'k', displayLine(-1))
map({ 'n', 'x' }, '<Down>', displayLine(1))
map({ 'n', 'x' }, '<Up>', displayLine(-1))
map({ 'n', 'x' }, 'gj', 'j')
map({ 'n', 'x' }, 'gk', 'k')
-- In insert mode the arrows, and Ctrl-N and Ctrl-P as in Emacs, move
-- through the completion menu while it's open, and by display line when
-- it isn't.
for lhs, direction in pairs({ ['<Down>'] = 1, ['<Up>'] = -1, ['<C-n>'] = 1, ['<C-p>'] = -1 }) do
  vim.keymap.set('i', lhs, function()
    if vim.fn.pumvisible() == 1 then return lhs end
    return '<Cmd>lua TextEditor.displayLine(' .. direction .. ')<CR>'
  end, { expr = true, silent = true })
end

-- The app scrolls its own view. It answers with where the cursor goes, or
-- nil to leave it.
local function scroll(command)
  return function()
    local cursor = api.nvim_win_get_cursor(0)
    local target = vim.rpcrequest(chan, 'scroll', command, vim.v.count1, cursor[1] - 1, cursor[2])
    if target ~= vim.NIL then
      api.nvim_win_set_cursor(0, { target[1] + 1, target[2] })
    end
  end
end
for lhs, command in pairs({
  ['<C-d>'] = 'halfPageDown', ['<C-u>'] = 'halfPageUp', ['<C-f>'] = 'pageDown', ['<C-b>'] = 'pageUp',
  ['<PageDown>'] = 'pageDown', ['<PageUp>'] = 'pageUp', ['<C-e>'] = 'lineDown', ['<C-y>'] = 'lineUp',
  zz = 'center', ['z.'] = 'center', zt = 'top', ['z<CR>'] = 'top', zb = 'bottom', ['z-'] = 'bottom',
  H = 'screenTop', M = 'screenMiddle', L = 'screenBottom',
}) do
  map({ 'n', 'x' }, lhs, scroll(command))
end

-- / and ? open the find bar. Its search string comes back through
-- TextEditor.search, so n, N, * and # work on it.
map({ 'n', 'x' }, '/', function() vim.rpcnotify(chan, 'find', false) end)
map({ 'n', 'x' }, '?', function() vim.rpcnotify(chan, 'find', true) end)
-- CursorMoved and friends wait until no keys are left, so a ping that
-- comes right after keys sends the state first.
function TextEditor.ping(id)
  TextEditor.state()
  vim.rpcnotify(chan, 'ping', id)
end

function TextEditor.search(pattern, forward)
  vim.fn.setreg('/', pattern)
  vim.v.searchforward = forward and 1 or 0
end

-- No command line, other windows, buffers or quitting: the app has one
-- buffer in one window and no UI for the rest.
for _, lhs in ipairs({
  ':', 'Q', 'gQ', 'q:', 'q/', 'q?', 'ZZ', 'ZQ', 'K', 'gf', 'gF', 'gx', '<C-z>', '<C-^>', '<C-w>', '<C-]>',
}) do
  map({ 'n', 'x' }, lhs, '<Nop>')
end

-- Enter continues a markdown list or quote, and ends the list on an empty
-- item. The app decides, with the same rules live preview uses.
map('i', '<CR>', function()
  local cursor = api.nvim_win_get_cursor(0)
  local next = vim.rpcrequest(chan, 'list_continuation', api.nvim_get_current_line(), cursor[2])
  -- 'i' puts the keys before what the user typed after Enter.
  if next == vim.NIL then
    api.nvim_feedkeys(api.nvim_replace_termcodes('<CR>', true, false, true), 'ni', false)
  elseif next.empty then
    api.nvim_set_current_line(api.nvim_get_current_line():sub(next.prefix + 1))
    api.nvim_win_set_cursor(0, { cursor[1], 0 })
  else
    -- Autoindent copies the line's indent, so the continuation goes after it.
    local text = next.text:gsub('^%s+', '')
    api.nvim_feedkeys(api.nvim_replace_termcodes('<CR>', true, false, true) .. text, 'ni', false)
  end
end)

-- Puts the cursor at a position, or selects from one position to another
-- in visual mode, for clicks and selections made with the mouse.
function TextEditor.select(row, col, toRow, toCol)
  local mode = api.nvim_get_mode().mode
  local keys = ''
  -- A click ends completion, keeping the text as it is.
  if vim.fn.pumvisible() == 1 then
    keys = '<C-y>'
  end
  if mode:match('^[vVsS\22\19]') or (toRow and mode:match('^[iR]')) then
    keys = keys .. '<Esc>'
  end
  keys = keys .. string.format('<Cmd>call nvim_win_set_cursor(0, [%d, %d])<CR>', row + 1, col)
  if toRow then
    keys = keys .. string.format('v<Cmd>call nvim_win_set_cursor(0, [%d, %d])<CR>', toRow + 1, toCol)
  end
  api.nvim_feedkeys(api.nvim_replace_termcodes(keys, true, false, true), 'n', false)
end

api.nvim_buf_attach(0, false, {
  on_lines = function(_, buf, _, first, last, lastNew)
    changes[#changes + 1] = { first, last, api.nvim_buf_get_lines(buf, first, lastNew, true) }
    scheduleState()
  end,
})

TextEditor.state()
"""#
