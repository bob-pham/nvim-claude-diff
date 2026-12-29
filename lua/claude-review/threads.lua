-- Comment threads: signs in the diff, floats for reading and writing.
local core = require 'claude-review.core'
local config = require 'claude-review.config'
local scroll = require 'claude-review.scroll'
local view = require 'claude-review.view'
local M = {}

local ns = vim.api.nvim_create_namespace 'claude-review'
local blocks = vim.api.nvim_create_namespace 'claude-review-blocks'
local open = {} -- thread id -> whether its block is expanded, when the user has chosen
local marks = {} -- buf -> thread id -> extmark id
local float -- the open thread float: { id, buf, win }

function M.highlights()
  view.highlights()
  for name, link in pairs {
    ClaudeReviewOpen = 'DiagnosticInfo',
    ClaudeReviewReply = 'DiagnosticWarn',
    ClaudeReviewResolved = 'Comment',
  } do
    vim.api.nvim_set_hl(0, name, { link = link, default = true })
  end
  local light = vim.o.background == 'light'
  local bg, cbg = light and '#e4e8f4' or '#2b3045', light and 254 or 236
  for name, color in pairs {
    ClaudeReviewBlock = { fg = light and '#1c1c1c' or '#e4e4e4', ctermfg = light and 234 or 254 },
    ClaudeReviewBlockBorder = { fg = light and '#3d59a1' or '#7aa2f7', ctermfg = light and 25 or 111, bold = true },
    ClaudeReviewBlockUser = { fg = light and '#1d6f42' or '#9ece6a', ctermfg = light and 22 or 149, bold = true },
    ClaudeReviewBlockClaude = { fg = light and '#8a4b08' or '#ff9e64', ctermfg = light and 94 or 215, bold = true },
  } do
    color.bg, color.ctermbg, color.default = bg, cbg, true
    vim.api.nvim_set_hl(0, name, color)
  end
end

local highlight = { resolved = 'ClaudeReviewResolved', reply = 'ClaudeReviewReply', open = 'ClaudeReviewOpen' }

local function live(buf, id)
  local mark = marks[buf] and marks[buf][id]
  local at = mark
    and vim.api.nvim_buf_is_loaded(buf)
    and vim.api.nvim_buf_get_extmark_by_id(buf, ns, mark, { details = true })
  if at and at[1] then
    return at[1] + 1, math.max((at[3].end_row or at[1]) + 1, at[1] + 1)
  end
end

---A thread's first and last line in this buffer: where its mark is now, or else found by its text.
local function span(buf, thread)
  local l1, l2 = live(buf, thread.id)
  if l1 then
    return l1, l2
  end
  return core.relocate(vim.api.nvim_buf_get_lines(buf, 0, -1, false), thread)
end

---The line a thread starts on in this buffer.
function M.line(buf, thread)
  return (span(buf, thread))
end

---Forgets where marks sat, so the next draw finds each thread by its text.
function M.forget(buf)
  marks[buf] = nil
end

---Splits text into lines no wider than `width`, at spaces where it can.
local function wrap(text, width)
  local lines = {}
  for _, raw in ipairs(vim.split((text:gsub('\t', '  ')), '\n', { plain = true })) do
    local line = ''
    for space, word in raw:gmatch '( *)([^ ]*)' do
      if vim.fn.strdisplaywidth(line .. space .. word) <= width then
        line = line .. space .. word
      else
        if line ~= '' then
          lines[#lines + 1] = line
        end
        line = word
        while vim.fn.strdisplaywidth(line) > width do
          local take = vim.fn.strcharpart(line, 0, width)
          while vim.fn.strdisplaywidth(take) > width do
            take = vim.fn.strcharpart(take, 0, vim.fn.strchars(take) - 1)
          end
          lines[#lines + 1] = take
          line = line:sub(#take + 1)
        end
      end
    end
    lines[#lines + 1] = line
  end
  return lines
end

local status = { open = 'open', reply = 'Claude replied', resolved = 'resolved' }

local function is_open(thread)
  if open[thread.id] == nil then
    return not thread.resolved
  end
  return open[thread.id]
end

---The virtual lines of a thread's block, `width` cells wide.
local function block(thread, width)
  local kind = core.kind(thread)
  local function fill(text, with)
    return text .. (with or ' '):rep(math.max(0, width - vim.fn.strdisplaywidth(text)))
  end
  if not is_open(thread) then
    local text = ('▸ %s %s · %s'):format(config.options.signs[kind], thread.id, core.summary(thread))
    return { { { fill(wrap(text, width)[1]), 'ClaudeReviewBlockBorder' } } }
  end
  local title = ('╭─ %s · %s '):format(thread.id, status[kind])
  local lines = { { { fill(title, '─'), 'ClaudeReviewBlockBorder' } } }
  local function add(text, group)
    local pad = (' '):rep(math.max(0, width - 2 - vim.fn.strdisplaywidth(text)))
    lines[#lines + 1] = { { '│ ', 'ClaudeReviewBlockBorder' }, { text .. pad, group } }
  end
  for i, message in ipairs(thread.messages) do
    if i > 1 then
      add('', 'ClaudeReviewBlock')
    end
    add(core.speaker(message), message.by == 'claude' and 'ClaudeReviewBlockClaude' or 'ClaudeReviewBlockUser')
    for _, line in ipairs(wrap(message.body, width - 4)) do
      add('  ' .. line, 'ClaudeReviewBlock')
    end
  end
  lines[#lines + 1] = { { fill('╰', '─'), 'ClaudeReviewBlockBorder' } }
  return lines
end

---The text width of the narrowest window showing the buffer in this tab, or in any tab if this one has none.
---Virtual lines are the same in every window and are not wrapped, so a wider block would be cut off.
local function text_width(buf)
  local tab, here, anywhere = vim.api.nvim_get_current_tabpage(), nil, nil
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    vim.api.nvim__redraw { win = win, valid = false } -- or `textoff` misses a sign column that was just added
    local width = vim.api.nvim_win_get_width(win) - vim.fn.getwininfo(win)[1].textoff
    anywhere = math.min(width, anywhere or width)
    if vim.api.nvim_win_get_tabpage(win) == tab then
      here = math.min(width, here or width)
    end
  end
  return math.max(24, math.min(here or anywhere or 80, 100))
end

---Puts the signs in one buffer and returns where its threads are.
local function mark(buf, state)
  local root, file, side = view.locate(buf)
  local placed = {}
  for _, id in ipairs(root and state.order or {}) do
    local thread = state.threads[id]
    if thread.root == root and thread.file == file and thread.side == side then
      local l1, l2 = span(buf, thread)
      placed[#placed + 1] = { thread = thread, l1 = l1, l2 = l2 }
    end
  end
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  vim.api.nvim_buf_clear_namespace(buf, blocks, 0, -1)
  marks[buf] = {}
  for _, place in ipairs(placed) do
    local kind = core.kind(place.thread)
    marks[buf][place.thread.id] = vim.api.nvim_buf_set_extmark(buf, ns, place.l1 - 1, 0, {
      end_row = place.l2 - 1,
      sign_text = config.options.signs[kind],
      sign_hl_group = highlight[kind],
      number_hl_group = highlight[kind],
      priority = 200,
    })
  end
  return placed
end

---Virtual lines under line `line`, or above the first line when `line` is 0.
local function hang(buf, line, lines)
  local count = vim.api.nvim_buf_line_count(buf)
  vim.api.nvim_buf_set_extmark(buf, blocks, math.max(0, math.min(line, count) - 1), 0, {
    virt_lines = lines,
    virt_lines_above = line == 0,
  })
end

---Draws a buffer's threads. In a diff the other side is drawn too, with blank lines facing each block,
---so that the two sides stay level.
function M.draw(buf, state)
  if not vim.api.nvim_buf_is_loaded(buf) then
    return
  end
  local other, side = view.partner(buf)
  local placed = mark(buf, state)
  local theirs = other and mark(other, state) or {}
  local hunks = {}
  if other and #placed + #theirs > 0 then -- only blocks need it, and it reads both files
    local function text(b)
      return table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), '\n') .. '\n'
    end
    local old, new = buf, other
    if side == 'new' then
      old, new = other, buf
    end
    hunks = (vim.text.diff or vim.diff)(text(old), text(new), { result_type = 'indices' })
  end
  local function add(from, from_side, to, list)
    local width = text_width(from)
    for _, place in ipairs(list) do
      local lines = block(place.thread, width)
      hang(from, place.l2, lines)
      if to then
        local blank = {}
        for i = 1, #lines do
          blank[i] = { { '' } }
        end
        hang(to, core.facing(hunks, place.l2, from_side), blank)
      end
    end
  end
  add(buf, side, other, placed)
  if other then
    add(other, side == 'old' and 'new' or 'old', buf, theirs)
  end
  local old, new = view.windows(buf)
  if not old then
    return
  elseif #placed + #theirs > 0 then
    scroll.bind(old, new, hunks)
  else
    scroll.unbind(old, new) -- turns folding back on
    view.unfold_unchanged(old)
    view.unfold_unchanged(new)
  end
end

---Expands or collapses a thread's block.
function M.toggle(thread)
  open[thread.id] = not is_open(thread)
end

function M.draw_visible(state)
  local seen = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local buf = vim.api.nvim_win_get_buf(win)
    if not seen[buf] then
      seen[buf] = true
      local other = view.partner(buf) -- drawing one side of a diff draws both
      if other then
        seen[other] = true
      end
      M.draw(buf, state)
    end
  end
  if float and vim.api.nvim_win_is_valid(float.win) then
    if state.threads[float.id] then
      M.fill(state.threads[float.id])
    else
      vim.api.nvim_win_close(float.win, true)
    end
  end
end

function M.clear()
  scroll.clear()
  for buf in pairs(marks) do
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
      vim.api.nvim_buf_clear_namespace(buf, blocks, 0, -1)
    end
  end
  marks, open = {}, {}
  if float and vim.api.nvim_win_is_valid(float.win) then
    vim.api.nvim_win_close(float.win, true)
  end
  float = nil
end

---Threads whose lines moved or changed since they were last saved, in the shape both logs use.
function M.moved(state)
  local anchors = {}
  for buf, ids in pairs(marks) do
    for id in pairs(ids) do
      local thread, l1, l2 = state.threads[id], live(buf, id)
      if thread and l1 then
        local text = vim.api.nvim_buf_get_lines(buf, l1 - 1, l1, false)[1]
        if l1 ~= thread.l1 or l2 ~= thread.l2 or text ~= thread.text then
          anchors[id] = { l1, l2, text }
        end
      end
    end
  end
  return next(anchors) and anchors or nil
end

function M.at(buf, line, state)
  for id in pairs(marks[buf] or {}) do
    local l1, l2 = live(buf, id)
    if l1 and line >= l1 and line <= l2 and state.threads[id] then
      return state.threads[id]
    end
  end
end

local function float_width()
  return math.min(90, vim.o.columns - 8)
end

local function open_float(buf, title, footer, height, relative)
  local width = float_width()
  local opts = { width = width, height = height, border = 'rounded', style = 'minimal' }
  opts.title, opts.footer = ' ' .. title .. ' ', ' ' .. footer .. ' '
  if relative == 'cursor' then
    opts.relative, opts.row, opts.col = 'cursor', 1, 0
  else
    opts.relative = 'editor'
    opts.row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1)
    opts.col = math.floor((vim.o.columns - width) / 2)
  end
  local win = vim.api.nvim_open_win(buf, true, opts)
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  return win
end

---Asks for text. `:w` or <C-s> sends it, `q` cancels.
function M.input(title, send)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = 'acwrite'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].filetype = 'markdown'
  vim.api.nvim_buf_set_name(buf, ('claude-review://input/%d'):format(buf))
  local win = open_float(buf, title, ':w or <C-s> send   q cancel', 6, 'cursor')
  local function close()
    vim.cmd.stopinsert()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
  -- Reads the text at once: `:wq` wipes the buffer before anything scheduled runs.
  local function submit()
    local text = core.clean(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n'))
    vim.bo[buf].modified = false
    vim.schedule(function() -- the window cannot close while a write runs
      close()
      if text then
        send(text)
      end
    end)
  end
  vim.api.nvim_create_autocmd('BufWriteCmd', { buffer = buf, callback = submit })
  vim.keymap.set({ 'n', 'i' }, '<C-s>', submit, { buffer = buf })
  vim.keymap.set('n', 'q', close, { buffer = buf })
  vim.cmd.startinsert()
end

---As tall as the float's text is once wrapped, up to most of the screen. Returns the row that centers it.
local function fit(win)
  local needed = vim.api.nvim_win_text_height(win, {}).all
  local height = math.max(3, math.min(needed, math.floor(vim.o.lines * 0.6)))
  local config = vim.api.nvim_win_get_config(win)
  config.height, config.row = height, math.max(0, math.floor((vim.o.lines - height) / 2) - 1)
  vim.api.nvim_win_set_config(win, config)
end

---The thread's id and file, with the start of the path cut so that the id is never pushed off.
local function heading(thread, room)
  local tail = thread.resolved and '  resolved' or ''
  local file, cut = thread.file, ''
  local function title()
    return ('%s  %s%s%s'):format(thread.id, cut, file, tail)
  end
  while file ~= '' and vim.fn.strdisplaywidth(title()) > room do
    file, cut = vim.fn.strcharpart(file, 1), '…'
  end
  return title()
end

function M.fill(thread)
  local lines = core.transcript(thread)
  vim.bo[float.buf].modifiable = true
  vim.api.nvim_buf_set_lines(float.buf, 0, -1, false, lines)
  vim.bo[float.buf].modifiable = false
  if float.win and vim.api.nvim_win_is_valid(float.win) then
    fit(float.win)
  end
end

---@param on { reply: fun(thread), resolve: fun(thread), delete: fun(thread) }
function M.show(thread, on)
  if float and vim.api.nvim_win_is_valid(float.win) then
    vim.api.nvim_win_close(float.win, true)
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].filetype = 'markdown'
  float = { id = thread.id, buf = buf }
  M.fill(thread)
  local title = heading(thread, float_width() - 2) -- less the spaces around it
  float.win = open_float(buf, title, 'r reply   x resolve/reopen   d delete   q close', 3)
  fit(float.win)
  local function map(key, fn)
    vim.keymap.set('n', key, fn, { buffer = buf, nowait = true })
  end
  map('q', '<cmd>close<cr>')
  for key, fn in pairs { r = on.reply, x = on.resolve, d = on.delete } do
    map(key, function()
      vim.api.nvim_win_close(float.win, true)
      fn(thread)
    end)
  end
end

return M
