/// The Lua for the commands the app adds to Neovim's: yanked and put text
/// that flashes, copying to and pasting from the system clipboard, the
/// whole text as a text object, surroundings, repeating a change on each
/// line, leap's jumps, and completion as you type.
/// `VimSession` runs it after `nvimSetup`.
let nvimCommands = #"""
local api = vim.api
local chan = TextEditor.chan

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

-- Each line's part of the text, as { row, from, to }, flashes for a
-- moment, as yanked and put text does with yanky.nvim. The changes go to
-- the app first, so it has the text that flashes.
local function flashParts(parts)
  local items = {}
  for _, part in ipairs(parts) do
    if part.to > part.from then items[#items + 1] = { part.row, part.from, part.to } end
  end
  TextEditor.sendChanges()
  vim.rpcnotify(chan, 'flash', items)
end

-- The text between the '[ and '] marks flashes, by the type of register
-- that was yanked or put.
function TextEditor.flash(regtype)
  local type = regtype:byte(1) == 22 and 'block' or regtype == 'V' and 'line' or 'char'
  flashParts(regionParts(type))
end

-- A yank, from the key that starts it until the mode is normal again,
-- also when Esc ends it before a motion. After it the cursor goes back
-- to where it was, as with yanky.nvim, unless `after` takes over: it
-- gets the first and last line of the yanked text. A yank into a
-- register of the command's own puts the unnamed register back, and the
-- register too unless it keeps what was yanked. A yank doesn't change
-- what . repeats, so commands that take a motion without being a change
-- yank it.
local yank
local function startYank(register, keep, after)
  yank = { cursor = api.nvim_win_get_cursor(0), after = after }
  if not register then return 'y' end
  yank.register = register
  yank.saved = not keep and vim.fn.getreginfo(register) or nil
  yank.unnamed = vim.fn.getreginfo('"').points_to
  return '"' .. register .. 'y'
end
api.nvim_create_autocmd('TextYankPost', {
  callback = function()
    local event = vim.v.event
    if yank and (not yank.register or event.regname == yank.register) then
      yank.lines = { vim.fn.line("'["), vim.fn.line("']") }
    end
    -- Deletes and changes are yanks too, which don't flash.
    if event.operator == 'y' and not (yank and yank.after) then
      TextEditor.flash(event.regtype)
    end
  end,
})
local function endYank()
  local done = yank
  yank = nil
  if done.register then
    if done.saved then vim.fn.setreg(done.register, done.saved) end
    vim.fn.setreg('"', { points_to = done.unnamed })
  end
  if not done.lines then return end
  if done.after then
    done.after(done.lines[1], done.lines[2])
  else
    api.nvim_win_set_cursor(0, done.cursor)
  end
end
-- The yank is over at the first return to normal mode after the text was
-- yanked. Unlike TextYankPost, this may change the text and move the
-- cursor. Text objects such as ae run normal! before the yank, which
-- returns to normal mode for a moment.
api.nvim_create_autocmd('ModeChanged', {
  callback = function()
    if yank and yank.lines and vim.v.event.new_mode == 'n' and vim.v.event.old_mode ~= 'n' then endYank() end
  end,
})
-- A yank that Esc ended before a motion is over once Neovim waits for a
-- key.
api.nvim_create_autocmd('SafeState', {
  callback = function()
    if yank then endYank() end
  end,
})
map({ 'n', 'x' }, 'y', function() return startYank() end, { expr = true })

-- p, P, gp and gP flash what they put. The put itself is Neovim's, so
-- . repeats it.
local putRegister
function TextEditor.flashPut()
  TextEditor.flash(vim.fn.getregtype(putRegister))
end
for _, key in ipairs({ 'p', 'P', 'gp', 'gP' }) do
  map({ 'n', 'x' }, key, function()
    putRegister = vim.v.register
    return key .. '<Cmd>lua TextEditor.flashPut()<CR>'
  end, { expr = true })
end

-- cp{motion} and cp in visual mode copy to the system clipboard, and cP
-- copies lines. p still puts what was yanked last, and . repeats the last
-- change.
local function copy()
  return startYank('+', true)
end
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
  local put = {}
  if type == 'line' then
    lines = clipboardLines()
    api.nvim_buf_set_lines(0, parts[1].row, parts[#parts].row + 1, true, lines)
    api.nvim_win_set_cursor(0, { parts[1].row + 1, 0 })
    for i, line in ipairs(lines) do
      put[i] = { row = parts[1].row + i - 1, from = 0, to = #line }
    end
  elseif type == 'char' then
    local first, last = parts[1], parts[#parts]
    api.nvim_buf_set_text(0, first.row, first.from, last.row, last.to, lines)
    api.nvim_win_set_cursor(0, { first.row + 1, first.from })
    for i, line in ipairs(lines) do
      local from = i == 1 and first.from or 0
      put[i] = { row = first.row + i - 1, from = from, to = from + #line }
    end
  else
    -- Each line of the block gets the clipboard's text, as c does in
    -- visual block mode.
    local text = table.concat(lines, ' ')
    for i = #parts, 1, -1 do
      api.nvim_buf_set_text(0, parts[i].row, parts[i].from, parts[i].row, parts[i].to, { text })
      put[i] = { row = parts[i].row, from = parts[i].from, to = parts[i].from + #text }
    end
    api.nvim_win_set_cursor(0, { parts[1].row + 1, parts[1].from })
  end
  flashParts(put)
end), { expr = true })
map('n', 'cV', function()
  local lines = clipboardLines()
  local row = api.nvim_win_get_cursor(0)[1]
  api.nvim_put(lines, 'l', true, true)
  local put = {}
  for i, line in ipairs(lines) do
    put[i] = { row = row + i - 1, from = 0, to = #line }
  end
  flashParts(put)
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

-- Surroundings, as in vim-surround: ys{motion}{char}, yss{char} for the
-- line and S{char} in visual mode add them, ds{char} deletes them and
-- cs{old}{new} changes them. Tags and functions, which need a prompt,
-- aren't there.

-- Reads a character the user types, or nil for Esc or a special key.
local function readChar()
  local c = vim.fn.getcharstr()
  if c == '\27' or c:byte(1) == 0x80 or vim.fn.strchars(c) ~= 1 then
    return nil
  end
  return c
end

-- An operator that reads characters after its motion, the first time it
-- runs. `.` repeats it with the same characters.
local function operatorReading(count, fn)
  return function()
    local chars
    return operator(function(type)
      if not chars then
        local read = {}
        for i = 1, count do
          read[i] = readChar()
          if not read[i] then return end
        end
        chars = read
      end
      fn(type, unpack(chars))
    end)()
  end
end

local closing = { b = ')', ['('] = ')', B = '}', ['{'] = '}', r = ']', ['['] = ']', a = '>', ['<'] = '>' }
local opening = { [')'] = '(', ['}'] = '{', [']'] = '[', ['>'] = '<' }

-- The text a replacement character puts before and after.
local function surrounding(c)
  if c == 's' then return ' ', '' end
  local close = closing[c] or c
  if opening[close] then
    if c == '(' or c == '{' or c == '[' then
      return c .. ' ', ' ' .. close
    end
    return opening[close], close
  end
  if c:match('%a') or c == '<' then return nil end
  return c, c
end

local function setText(range, text)
  api.nvim_buf_set_text(0, range.row, range.from, range.row, range.to, { text })
end

-- The positions of a selection Neovim's own text object makes, such as
-- a( or at, from the cursor. The '< and '> marks stay as they were.
local function textObject(object, count)
  local cursor = api.nvim_win_get_cursor(0)
  local marks = { vim.fn.getpos("'<"), vim.fn.getpos("'>") }
  vim.cmd('normal! v' .. count .. object .. '\27')
  local first, last = vim.fn.getpos("'<"), vim.fn.getpos("'>")
  vim.fn.setpos("'<", marks[1])
  vim.fn.setpos("'>", marks[2])
  api.nvim_win_set_cursor(0, cursor)
  return { row = first[2] - 1, col = first[3] - 1 }, { row = last[2] - 1, col = last[3] - 1 }
end

local function charAt(position)
  local line = api.nvim_buf_get_lines(0, position.row, position.row + 1, true)[1]
  return line:sub(position.col + 1, position.col + 1)
end

-- The surroundings a target character names around the cursor, as the
-- range of the opening and of the closing text, or nil.
local function findSurrounding(target, count)
  local close = closing[target] or target
  if opening[close] then
    local first, last = textObject('a' .. close, count)
    if (first.row == last.row and first.col == last.col)
      or charAt(first) ~= opening[close] or charAt(last) ~= close then
      return nil
    end
    local open = { row = first.row, from = first.col, to = first.col + 1 }
    local shut = { row = last.row, from = last.col, to = last.col + 1 }
    if target == '(' or target == '{' or target == '[' or target == '<' then
      -- The opening character also takes the whitespace inside.
      local openLine = api.nvim_buf_get_lines(0, open.row, open.row + 1, true)[1]
      local shutLine = api.nvim_buf_get_lines(0, shut.row, shut.row + 1, true)[1]
      local limit = open.row == shut.row and shut.from or #openLine
      while open.to < limit and openLine:sub(open.to + 1, open.to + 1):match('%s') do
        open.to = open.to + 1
      end
      local floor = open.row == shut.row and open.to or 0
      while shut.from > floor and shutLine:sub(shut.from, shut.from):match('%s') do
        shut.from = shut.from - 1
      end
    end
    return open, shut
  end
  if target == 't' then
    local first, last = textObject('at', count)
    if first.row == last.row and first.col == last.col then return nil end
    if charAt(first) ~= '<' or charAt(last) ~= '>' then return nil end
    local openLine = api.nvim_buf_get_lines(0, first.row, first.row + 1, true)[1]
    local shutLine = api.nvim_buf_get_lines(0, last.row, last.row + 1, true)[1]
    local openEnd = openLine:find('>', first.col + 1, true)
    local shutStart = shutLine:sub(1, last.col + 1):match('.*()<')
    if not openEnd or not shutStart then return nil end
    return { row = first.row, from = first.col, to = openEnd },
      { row = last.row, from = shutStart - 1, to = last.col + 1 }
  end
  if target:match('[%w%s]') then return nil end
  -- Any other character, such as a quote or *, surrounds the cursor on
  -- its line. On one of them, which it is counts from the line's start.
  local row, col = unpack(api.nvim_win_get_cursor(0))
  local line = api.nvim_get_current_line()
  local positions = {}
  local from = 1
  while true do
    local at = line:find(target, from, true)
    if not at then break end
    positions[#positions + 1] = at - 1
    from = at + #target
  end
  local before, after
  for i, at in ipairs(positions) do
    if at == col then
      if i % 2 == 1 then before, after = at, positions[i + 1] else before, after = positions[i - 1], at end
      break
    elseif at < col then
      before = at
    elseif not after then
      after = at
    end
  end
  if not before or not after then return nil end
  return { row = row - 1, from = before, to = before + #target },
    { row = row - 1, from = after, to = after + #target }
end

map('n', 'ds', function()
  local count = vim.v.count1
  return operatorReading(1, function(_, target)
    local open, shut = findSurrounding(target, count)
    if not open then return end
    setText(shut, '')
    setText(open, '')
    api.nvim_win_set_cursor(0, { open.row + 1, open.from })
  end)() .. 'l'
end, { expr = true })

map('n', 'cs', function()
  local count = vim.v.count1
  return operatorReading(2, function(_, target, replacement)
    local before, after = surrounding(replacement)
    if not before then return end
    local open, shut = findSurrounding(target, count)
    if not open then return end
    setText(shut, after)
    setText(open, before)
    api.nvim_win_set_cursor(0, { open.row + 1, open.from })
  end)() .. 'l'
end, { expr = true })

local function surround(type, c)
  local before, after = surrounding(c)
  if not before then return end
  local parts = regionParts(type)
  if type == 'line' then
    -- Around whole lines, the surroundings go on lines of their own.
    local first, last = parts[1].row, parts[#parts].row
    local indent = api.nvim_buf_get_lines(0, first, first + 1, true)[1]:match('^%s*')
    api.nvim_buf_set_lines(0, last + 1, last + 1, true, { indent .. vim.trim(after) })
    api.nvim_buf_set_lines(0, first, first, true, { indent .. vim.trim(before) })
    api.nvim_win_set_cursor(0, { first + 1, #indent })
    return
  end
  if type == 'char' then
    parts = { { row = parts[1].row, from = parts[1].from, endRow = parts[#parts].row, to = parts[#parts].to } }
  end
  for i = #parts, 1, -1 do
    local part = parts[i]
    local endRow = part.endRow or part.row
    api.nvim_buf_set_text(0, endRow, part.to, endRow, part.to, { after })
    api.nvim_buf_set_text(0, part.row, part.from, part.row, part.from, { before })
  end
  api.nvim_win_set_cursor(0, { parts[1].row + 1, parts[1].from })
end

map('n', 'ys', operatorReading(1, surround), { expr = true })
map('n', 'yss', function()
  return '^' .. operatorReading(1, surround)() .. vim.v.count1 .. 'g_'
end, { expr = true })
map('x', 'S', operatorReading(1, surround), { expr = true })

-- g.{motion}, and . in visual mode, repeat the last change on each line,
-- as in Vim-g-dot. Each repeat starts at the line's start. g. can't be a
-- g@ operator: g@ becomes what . repeats before its function runs.
local function repeatOnLines(first, last)
  vim.cmd(first .. ',' .. last .. 'normal .')
end
map('n', 'g.', function()
  return startYank('z', false, repeatOnLines)
end, { expr = true })
map('x', '.', function()
  local first, last = vim.fn.line('v'), vim.fn.line('.')
  vim.cmd('normal! \27')
  repeatOnLines(math.min(first, last), math.max(first, last))
end)

-- Leap, as in leap.nvim: s{char}{char} jumps forward to a pair of
-- characters in view, S backward and gs both ways. The app draws the
-- labels, since only it knows what's in view.
local safeLabels = vim.split('sfnut/SFNLHMUGTZ?', '')
local allLabels = vim.split('sfnjklhodweimbuyvrgtaqpcxz/SFNJKLHODWEIMBUYVRGTAQPCXZ?', '')
-- Characters that match each other. End of line matches whitespace, so
-- {char}<Space> reaches a line's last character and <Space><Space> an
-- empty line.
local classes = { ' \t\r\n', '([{', ')]}', '\'"`' }

local function class(c)
  if c == '' then return '' end
  c = c:lower()
  for _, members in ipairs(classes) do
    if members:find(c, 1, true) then return members:sub(1, 1) end
  end
  return c
end

-- The first character follows 'smartcase': a capital letter matches only
-- itself. The second always ignores case.
local function matchesFirst(input, c)
  if input ~= input:lower() then return c == input end
  return class(c) == class(input)
end

-- Leap's default filter for labels shown after the first character: only
-- matches at word boundaries.
local function previewed(t)
  if t.ch1:match('%s') then return false end
  local delimiter = '[\1-\64\91-\96\123-\127]'
  local ch2 = t.ch2 == '\n' and '' or t.ch2
  return t.ch0 == '' or ch2 == '' or t.ch0:match(delimiter) or ch2:match(delimiter) or t.ch1:match(delimiter)
end

-- The pairs in view that start with c1, and when c2 is given end with it,
-- nearest first. A target is a pair's first character.
local function findTargets(direction, c1, c2)
  local lines = vim.rpcrequest(chan, 'visible_lines')
  local first, last = lines[1], lines[2]
  local cursor = api.nvim_win_get_cursor(0)
  local crow, ccol = cursor[1] - 1, cursor[2]
  local cchar = vim.fn.charidx(api.nvim_get_current_line(), ccol)
  local targets = {}
  for i, line in ipairs(api.nvim_buf_get_lines(0, first, last + 1, false)) do
    local row = first + i - 1
    local starts = vim.str_utf_pos(line)
    local chars = {}
    for k, start in ipairs(starts) do
      chars[k] = line:sub(start, (starts[k + 1] or #line + 1) - 1)
    end
    if #chars == 0 then chars = { '\n' } starts = { 1 } end
    for k, ch1 in ipairs(chars) do
      local ch0, ch2 = chars[k - 1] or '', chars[k + 1] or '\n'
      local after = row > crow or (row == crow and starts[k] - 1 > ccol)
      local before = row < crow or (row == crow and starts[k] - 1 < ccol)
      local inDirection = (direction == 'forward' and after) or (direction == 'backward' and before)
        or (direction == 'both' and (after or before))
      -- A run of the same character, such as ====, matches only at its start.
      local insideRun = class(ch0) == class(ch1) and class(ch1) == class(ch2)
      if inDirection and not insideRun and matchesFirst(c1, ch1) and (not c2 or class(ch2) == class(c2)) then
        targets[#targets + 1] = {
          row = row, col = starts[k] - 1, ch0 = ch0, ch1 = ch1, ch2 = ch2,
          drow = row - crow, dchar = (k - 1) - cchar,
        }
      end
    end
  end
  local function rank(t)
    if t.drow == 0 then return t.dchar > 0 and t.dchar or 1e6 - t.dchar end
    return 2e6 + math.sqrt(t.drow * t.drow * 4 + t.dchar * t.dchar)
  end
  table.sort(targets, function(a, b)
    if direction == 'forward' then return a.row < b.row or (a.row == b.row and a.col < b.col) end
    if direction == 'backward' then return a.row > b.row or (a.row == b.row and a.col > b.col) end
    return rank(a) < rank(b)
  end)
  return targets
end

-- Gives targets labels and groups. When the safe labels cover all but the
-- nearest, the cursor jumps to the nearest at once, and the others get safe
-- labels. Operator-pending mode never jumps before a label.
local function labelTargets(targets, operatorPending)
  local autojump = not operatorPending and #targets - 1 <= #safeLabels
  local labels = autojump and safeLabels or allLabels
  local start = autojump and 2 or 1
  for i, t in ipairs(targets) do
    if i >= start then
      local n = i - start
      t.label, t.group = labels[n % #labels + 1], math.floor(n / #labels) + 1
    else
      t.label, t.group = nil, nil
    end
  end
  return autojump
end

-- Sends the labels to the app: the current group's, and an empty label for
-- each target in another group.
local function showLabels(targets, group, filter)
  local items = {}
  for _, t in ipairs(targets) do
    if t.label and (not filter or filter(t)) then
      items[#items + 1] = { t.row, t.col, t.group == group and t.label or '' }
    end
  end
  vim.rpcnotify(chan, 'leap', items)
end

-- After the first character, the labels each second character would give.
local function preview(candidates, operatorPending)
  local buckets, order = {}, {}
  for _, t in ipairs(candidates) do
    local key = class(t.ch2)
    if not buckets[key] then buckets[key] = {} order[#order + 1] = key end
    table.insert(buckets[key], t)
  end
  for _, key in ipairs(order) do
    if #buckets[key] > 1 then labelTargets(buckets[key], operatorPending) end
  end
  showLabels(candidates, 1, previewed)
end

local function isChar(c)
  return c ~= '' and c ~= '\27' and c:byte(1) ~= 0x80 and vim.fn.strchars(c) == 1
end

local lastSearch
local backspace = vim.keycode('<BS>')

-- Reads the search and picks a target, moving the cursor through `move`
-- on the way where one is given. Returns the targets, the picked one's
-- index and the search, or nothing.
local function pick(direction, move)
  local count = vim.v.count
  local operatorPending = not move
  local c1 = vim.fn.getcharstr()
  local targets, c2
  local index, traversing
  if c1 == '\r' then
    -- Enter right away repeats the last search.
    if not lastSearch then return end
    c1, c2 = lastSearch[1], lastSearch[2]
    targets = findTargets(direction, c1, c2)
    traversing = true
  else
    if not isChar(c1) then return end
    targets = findTargets(direction, c1)
    if #targets == 0 then return end
    preview(targets, operatorPending)
    local input = vim.fn.getcharstr()
    if input == '\r' then
      -- {char}<Enter> takes the nearest match of the first character.
      traversing = true
    elseif isChar(input) then
      c2 = input
      local matching = {}
      for _, t in ipairs(targets) do
        if class(t.ch2) == class(c2) then matching[#matching + 1] = t end
      end
      targets = matching
    else
      vim.rpcnotify(chan, 'leap', {})
      return
    end
    lastSearch = { c1, c2 }
  end
  if #targets == 0 then
    vim.rpcnotify(chan, 'leap', {})
    return
  end
  if count > 0 then
    vim.rpcnotify(chan, 'leap', {})
    if not targets[count] then return end
    if move then move(targets[count]) end
    return targets, count, c1, c2
  end
  if #targets == 1 or (traversing and operatorPending) then
    vim.rpcnotify(chan, 'leap', {})
    if move then move(targets[1]) end
    return targets, 1, c1, c2
  end
  if traversing then
    index = 1
    move(targets[1])
  elseif labelTargets(targets, operatorPending) then
    index = 1
    move(targets[1])
  end
  local group, groups = 1, 1
  for _, t in ipairs(targets) do groups = math.max(groups, t.group or 1) end
  while true do
    showLabels(traversing and {} or targets, group)
    local key = vim.fn.getcharstr()
    if key == '\27' then
      break
    elseif key == '\r' and operatorPending then
      index = 1
      break
    elseif key == '\r' then
      -- Enter moves on to the next target, and Backspace back.
      traversing = true
      index = math.min((index or 0) + 1, #targets)
      move(targets[index])
    elseif key == backspace and traversing then
      index = math.max(index - 1, 1)
      move(targets[index])
    elseif key == backspace and group > 1 then
      group = group - 1
    elseif key == ' ' and not traversing and group < groups then
      group = group + 1
    else
      local picked
      for i, t in ipairs(targets) do
        if not traversing and t.group == group and t.label == key then picked = i end
      end
      if picked then
        index = picked
        if move then move(targets[picked]) end
      elseif index and move then
        -- After a jump, any other key is a command, such as a motion.
        api.nvim_feedkeys(key, 'it', false)
      elseif operatorPending then
        index = nil
      end
      break
    end
  end
  vim.rpcnotify(chan, 'leap', {})
  if operatorPending and not index then return end
  return targets, index, c1, c2
end

local function leapTo(direction)
  return function()
    local jumped = false
    pick(direction, function(t)
      if not jumped and api.nvim_get_mode().mode == 'n' then vim.cmd("normal! m'") end
      jumped = true
      api.nvim_win_set_cursor(0, { t.row + 1, t.col })
      TextEditor.state()
    end)
  end
end

-- In operator-pending mode the jump is a <Cmd> motion, so . repeats it as
-- the same search and the same nth target from wherever the cursor is.
local motions = {}
function TextEditor.leapMotion(id)
  local motion = motions[id]
  local t = findTargets(motion.direction, motion.c1, motion.c2)[motion.index]
  if not t then return end
  local cursor = api.nvim_win_get_cursor(0)
  local forward = t.row > cursor[1] - 1 or (t.row == cursor[1] - 1 and t.col > cursor[2])
  api.nvim_win_set_cursor(0, { t.row + 1, t.col })
  -- Setting the cursor is an exclusive motion. A forward leap includes its
  -- target, so the motion goes one character further.
  if forward and api.nvim_get_mode().mode == 'no' then
    if vim.fn.search('\\_.', 'W') == 0 then
      local saved = vim.o.virtualedit
      vim.o.virtualedit = 'onemore'
      vim.cmd('normal! l')
      api.nvim_create_autocmd('CursorMoved', { once = true, callback = function() vim.o.virtualedit = saved end })
    end
  end
end

local function leapMotion(direction)
  return function()
    local targets, index, c1, c2 = pick(direction, nil)
    if not targets then return '<Esc>' end
    motions[#motions + 1] = { direction = direction, c1 = c1, c2 = c2, index = index }
    return '<Cmd>lua TextEditor.leapMotion(' .. #motions .. ')<CR>'
  end
end

map({ 'n', 'x' }, 's', leapTo('forward'))
map('n', 'S', leapTo('backward'))
map({ 'n', 'x' }, 'gs', leapTo('both'))
map('o', 's', leapMotion('forward'), { expr = true })
map('o', 'S', leapMotion('backward'), { expr = true })
map('o', 'gs', leapMotion('both'), { expr = true })

-- Completion as you type, of the words in the text, matched fuzzily.
-- Neovim finds, sorts and inserts the words. The app draws the menu.
vim.o.autocomplete = true
vim.o.completeopt = 'menuone,noselect,fuzzy'
vim.o.complete = '.'

-- What was typed and where it starts. Selecting a word puts it in the
-- text in place of what was typed, so these are kept from when nothing
-- was selected.
local typed

-- Sends the menu: where the word starts, each word with the characters
-- that match what was typed, and the selected word's index, or -1.
api.nvim_create_autocmd('CompleteChanged', {
  callback = function()
    local info = vim.fn.complete_info({ 'matches', 'selected' })
    if info.selected == -1 or not typed then
      local cursor = api.nvim_win_get_cursor(0)
      local before = api.nvim_get_current_line():sub(1, cursor[2])
      local start = vim.fn.match(before, '\\k*$')
      typed = { row = cursor[1] - 1, col = start, text = before:sub(start + 1) }
    end
    local items = {}
    for i, match in ipairs(info.matches) do
      local positions = {}
      if typed.text ~= '' then
        positions = vim.fn.matchfuzzypos({ match.word }, typed.text)[2][1] or {}
      end
      items[i] = { match.word, positions }
    end
    -- Sent at once rather than scheduled, so a ping after the key that
    -- opened the menu comes after it.
    TextEditor.sendChanges()
    vim.rpcnotify(chan, 'completion', typed.row, typed.col, items, info.selected)
  end,
})
api.nvim_create_autocmd('CompleteDone', {
  callback = function()
    typed = nil
    vim.rpcnotify(chan, 'completion')
  end,
})
"""#
