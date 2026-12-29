-- Comment threads: signs in the diff, floats for reading and writing.
local core = require 'claude-review.core'
local config = require 'claude-review.config'
local view = require 'claude-review.view'
local M = {}

local ns = vim.api.nvim_create_namespace 'claude-review'
local marks = {} -- buf -> thread id -> extmark id
local float -- the open thread float: { id, buf, win }

function M.highlights()
  for name, link in pairs {
    ClaudeReviewOpen = 'DiagnosticInfo',
    ClaudeReviewReply = 'DiagnosticWarn',
    ClaudeReviewResolved = 'Comment',
  } do
    vim.api.nvim_set_hl(0, name, { link = link, default = true })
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

---Forgets where marks sat, so the next draw finds each thread by its text.
function M.forget(buf)
  marks[buf] = nil
end

function M.draw(buf, state)
  if not vim.api.nvim_buf_is_loaded(buf) then
    return
  end
  local root, file, side = view.locate(buf)
  local placed = {}
  for _, id in ipairs(root and state.order or {}) do
    local thread = state.threads[id]
    if thread.root == root and thread.file == file and thread.side == side then
      local l1, l2 = live(buf, id)
      if not l1 then
        l1, l2 = core.relocate(vim.api.nvim_buf_get_lines(buf, 0, -1, false), thread)
      end
      placed[#placed + 1] = { thread = thread, l1 = l1, l2 = l2 }
    end
  end
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  marks[buf] = {}
  for _, place in ipairs(placed) do
    local kind = core.kind(place.thread)
    marks[buf][place.thread.id] = vim.api.nvim_buf_set_extmark(buf, ns, place.l1 - 1, 0, {
      end_row = place.l2 - 1,
      sign_text = config.options.signs[kind],
      sign_hl_group = highlight[kind],
      virt_text = { { '  ' .. core.summary(place.thread), highlight[kind] } },
      priority = 200,
    })
  end
end

function M.draw_visible(state)
  local seen = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local buf = vim.api.nvim_win_get_buf(win)
    if not seen[buf] then
      seen[buf] = true
      M.draw(buf, state)
    end
  end
  if float and vim.api.nvim_win_is_valid(float.win) and state.threads[float.id] then
    M.fill(state.threads[float.id])
  end
end

function M.clear()
  for buf in pairs(marks) do
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    end
  end
  marks = {}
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

local function open_float(buf, title, footer, height, relative)
  local width = math.min(90, vim.o.columns - 8)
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
  local function submit()
    local text = core.clean(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n'))
    vim.bo[buf].modified = false
    close()
    if text then
      send(text)
    end
  end
  vim.api.nvim_create_autocmd('BufWriteCmd', {
    buffer = buf,
    callback = function()
      vim.schedule(submit) -- the window cannot close while the write runs
      vim.bo[buf].modified = false
    end,
  })
  vim.keymap.set({ 'n', 'i' }, '<C-s>', submit, { buffer = buf })
  vim.keymap.set('n', 'q', close, { buffer = buf })
  vim.cmd.startinsert()
end

function M.fill(thread)
  local lines = core.transcript(thread)
  vim.bo[float.buf].modifiable = true
  vim.api.nvim_buf_set_lines(float.buf, 0, -1, false, lines)
  vim.bo[float.buf].modifiable = false
  return #lines
end

---@param on { reply: fun(thread), resolve: fun(thread) }
function M.show(thread, on)
  if float and vim.api.nvim_win_is_valid(float.win) then
    vim.api.nvim_win_close(float.win, true)
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].filetype = 'markdown'
  float = { id = thread.id, buf = buf }
  local count = M.fill(thread)
  local title = ('%s  %s%s'):format(thread.id, thread.file, thread.resolved and '  resolved' or '')
  local height = math.max(3, math.min(count + 2, math.floor(vim.o.lines * 0.6)))
  float.win = open_float(buf, title, 'r reply   x resolve/reopen   q close', height)
  local function map(key, fn)
    vim.keymap.set('n', key, fn, { buffer = buf, nowait = true })
  end
  map('q', '<cmd>close<cr>')
  map('r', function()
    vim.api.nvim_win_close(float.win, true)
    on.reply(thread)
  end)
  map('x', function()
    vim.api.nvim_win_close(float.win, true)
    on.resolve(thread)
  end)
end

return M
