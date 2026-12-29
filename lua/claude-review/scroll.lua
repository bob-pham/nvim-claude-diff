-- Keeps the two sides of a diff level while they have thread blocks. Neovim's own 'scrollbind' does not
-- count virtual lines, so the sides would drift apart while scrolling past one.
local core = require 'claude-review.core'
local M = {}

local pairs_by_win = {} -- win -> { other = win, side = 'old' or 'new', hunks }
local placed = {} -- win -> the view we last gave it, so that our own scrolling is not copied back

local anchors = {} -- win -> { line, rows, tick } of the last count, so counting starts from there

---Screen rows above the text of `line`, counting filler and virtual lines.
local function row(win, line)
  local tick = vim.api.nvim_buf_get_changedtick(vim.api.nvim_win_get_buf(win))
  local from = anchors[win]
  local function height(first, last)
    return vim.api.nvim_win_text_height(win, { start_row = first, end_row = last }).all
  end
  local rows
  if not (from and from.tick == tick and math.abs(line - from.line) < line) then
    rows = height(0, line - 1) - 1
  elseif line > from.line then
    rows = from.rows + height(from.line, line - 1)
  elseif line < from.line then
    rows = from.rows - height(line, from.line - 1)
  else
    rows = from.rows
  end
  anchors[win] = { line = line, rows = rows, tick = tick }
  return rows
end

local function view_of(win)
  return vim.api.nvim_win_call(win, vim.fn.winsaveview)
end

---Gives the facing window the same screen rows as `from`, with its cursor on the level line.
function M.sync(from)
  local pair = pairs_by_win[from]
  if not (pair and vim.api.nvim_win_is_valid(from) and vim.api.nvim_win_is_valid(pair.other)) then
    return
  end
  local to = pair.other
  local source = view_of(from)
  -- Moving along a line changes nothing on the other side.
  local seen = table.concat({ source.topline, source.topfill, source.leftcol, source.lnum }, ',')
  if pair.seen == seen then
    return
  end
  pair.seen = seen
  pairs_by_win[to].seen = nil
  local top = row(from, source.topline) - source.topfill
  -- The first line whose text is at or below the top of the window: step out from the last one in
  -- growing strides until it is bracketed, then halve.
  local count = vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(to))
  local low, high = 1, count
  local at = math.max(1, math.min(anchors[to] and anchors[to].line or source.topline, count))
  local down = row(to, at) < top
  local stride = 1
  while true do
    local try = math.max(1, math.min(at + (down and stride or -stride), count))
    local below = row(to, try) < top
    if below ~= down or try == 1 or try == count then
      if down then
        low, high = at, try
      else
        low, high = try, at
      end
      break
    end
    at, stride = try, stride * 2
  end
  while low < high do
    local middle = math.floor((low + high) / 2)
    if row(to, middle) < top then
      low = middle + 1
    else
      high = middle
    end
  end
  local cursor = math.max(low, math.min(core.facing(pair.hunks, source.lnum, pair.side), count))
  vim.api.nvim_win_call(to, function()
    vim.fn.winrestview {
      topline = low,
      topfill = math.max(0, row(to, low) - top),
      lnum = math.max(1, cursor),
      leftcol = source.leftcol,
    }
  end)
  local now = view_of(to)
  placed[to] = { now.topline, now.topfill, now.leftcol }
end

---With `native`, Neovim's own binding and folding; without it, ours.
local function set(win, native)
  if vim.api.nvim_win_is_valid(win) then
    vim.wo[win][0].scrollbind = native
    vim.wo[win][0].cursorbind = native
    vim.wo[win][0].foldenable = native
    -- A margin would move the facing window off its level: its cursor is wherever ours is.
    vim.wo[win][0].scrolloff = native and -1 or 0
  end
end

---Takes over scrolling for the windows of a diff. Folds are opened, because a block in a closed fold
---would not show, and opening only some folds leaves the two sides unlike each other.
function M.bind(old, new, hunks)
  anchors[old], anchors[new] = nil, nil -- blocks may have changed
  pairs_by_win[old] = { other = new, side = 'old', hunks = hunks }
  pairs_by_win[new] = { other = old, side = 'new', hunks = hunks }
  set(old, false)
  set(new, false)
  local current = vim.api.nvim_get_current_win()
  M.sync(current == old and old or new)
end

---Hands the windows back to Neovim.
function M.unbind(old, new)
  for _, win in ipairs { old, new } do
    if pairs_by_win[win] then
      pairs_by_win[win], placed[win], anchors[win] = nil, nil, nil
      set(win, true)
    end
  end
end

function M.clear()
  for win in pairs(vim.deepcopy(pairs_by_win)) do
    M.unbind(win, win)
  end
end

local group = vim.api.nvim_create_augroup('claude-review-scroll', { clear = true })

vim.api.nvim_create_autocmd('WinScrolled', {
  group = group,
  callback = function()
    local function moved(win)
      if not (pairs_by_win[win] and vim.v.event[tostring(win)] and vim.api.nvim_win_is_valid(win)) then
        return false
      end
      local now, ours = view_of(win), placed[win]
      return not (ours and ours[1] == now.topline and ours[2] == now.topfill and ours[3] == now.leftcol)
    end
    local current = vim.api.nvim_get_current_win()
    if moved(current) then
      placed[current] = nil
      return M.sync(current)
    end
    -- The mouse wheel scrolls a window without entering it.
    for win in pairs(pairs_by_win) do
      if win ~= current and moved(win) then
        placed[win] = nil
        return M.sync(win)
      end
    end
  end,
})

vim.api.nvim_create_autocmd('CursorMoved', {
  group = group,
  callback = function()
    M.sync(vim.api.nvim_get_current_win())
  end,
})

return M
