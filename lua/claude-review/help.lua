-- The list of keys under Diffview's file list.
local config = require 'claude-review.config'
local M = {}

local ns = vim.api.nvim_create_namespace 'claude-review-help'

local function label(lhs)
  local leader = vim.g.mapleader or '\\'
  leader = leader == ' ' and 'Space ' or leader
  return (lhs:gsub('<[Ll]eader>', function()
    return leader
  end))
end

local prefix = '<leader>v'

---The legend: a few lines of two entries each. Unmapped keys are left out.
function M.lines()
  local keys = config.options.keys
  local entries, shared = {}, false
  local function add(actions, word)
    local shown = {}
    for _, action in ipairs(actions) do
      local lhs = keys[action]
      if lhs and vim.startswith(lhs, prefix) then
        shared = true
        shown[#shown + 1] = lhs:sub(#prefix + 1)
      elseif lhs then
        shown[#shown + 1] = label(lhs)
      end
    end
    if #shown > 0 then
      entries[#entries + 1] = table.concat(shown, ' ') .. ' ' .. word
    end
  end
  add({ 'comment' }, 'comment')
  add({ 'thread' }, 'open')
  add({ 'resolve' }, 'resolve')
  add({ 'delete' }, 'delete')
  add({ 'expand' }, 'fold')
  add({ 'threads' }, 'list')
  add({ 'files' }, 'add file')
  add({ 'done' }, 'done')
  add({ 'close' }, 'quit')
  add({ 'next', 'prev' }, 'thread')
  entries[#entries + 1] = ']c [c change'
  entries[#entries + 1] = 'Tab file'
  local lines = { shared and label '<leader>' .. 'v +' or 'Keys' }
  for i = 1, #entries, 2 do
    local line = (' %-14s%s'):format(entries[i], entries[i + 1] or ''):gsub('%s+$', '')
    lines[#lines + 1] = line
  end
  return lines
end

---Appends the legend to a panel buffer that has just been rendered.
function M.draw(buf)
  if not (buf and vim.api.nvim_buf_is_loaded(buf)) then
    return
  end
  local lines = M.lines()
  table.insert(lines, 1, '')
  local start = vim.api.nvim_buf_line_count(buf)
  local modifiable = vim.bo[buf].modifiable
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, start, start, false, lines)
  vim.bo[buf].modifiable = modifiable
  vim.bo[buf].modified = false
  vim.api.nvim_buf_set_extmark(buf, ns, start + 1, 0, { end_col = #lines[2], hl_group = 'DiffviewFilePanelTitle' })
end

return M
