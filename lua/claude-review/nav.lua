-- Jumping from thread to thread, across files and repositories.
local core = require 'claude-review.core'
local threads = require 'claude-review.threads'
local view = require 'claude-review.view'
local M = {}

local last -- the last jump: { id, buf, line }

local function less(a, b)
  for i = 1, #a do
    if a[i] ~= b[i] then
      return a[i] < b[i]
    end
  end
  return false
end

---Where a file comes in the review: repository, then place in its file list.
local function place(roots, root, file)
  for r, entry in ipairs(roots) do
    if entry.path == root then
      local files = view.repos[root] and view.repos[root].files or {}
      for f, item in ipairs(files) do
        if item.path == file then
          return r, f
        end
      end
      return r, #files + 1
    end
  end
  return #roots + 1, 1 -- the plan comes last
end

local function cursor_key(roots, step)
  local root, file, side = view.locate(vim.api.nvim_get_current_buf())
  if not root then
    return step > 0 and { 0, 0, '', 0 } or { math.huge, 0, '', 0 }
  end
  local r, f = place(roots, root, file)
  return { r, f, side == 'old' and 'a' or 'b', vim.fn.line '.' }
end

local function land(win, thread)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return
  end
  vim.api.nvim_set_current_win(win)
  local buf = vim.api.nvim_win_get_buf(win)
  local line = threads.line(buf, thread)
  vim.api.nvim_win_set_cursor(win, { line, 0 })
  vim.cmd 'normal! zvzz'
  last = { id = thread.id, buf = buf, line = line }
end

---A window showing `buf` in this tab, or else in a diff's tab. A window in any other tab would leave the review.
local function window(buf)
  local tabs = { vim.api.nvim_get_current_tabpage() }
  for _, repo in pairs(view.repos) do
    if view.is_repo_open(repo) then
      tabs[#tabs + 1] = repo.view.tabpage
    end
  end
  for _, tab in ipairs(tabs) do
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      if vim.api.nvim_win_get_buf(win) == buf then
        return win
      end
    end
  end
end

local function show(thread)
  local repo = view.repos[thread.root]
  local diff = repo and view.is_repo_open(repo) and repo.view
  if diff then
    for _, entry in diff.files:iter() do
      if entry.path == thread.file then
        vim.api.nvim_set_current_tabpage(diff.tabpage)
        local async = require 'diffview.async'
        async.void(function()
          if diff.cur_entry ~= entry then
            async.await(diff:set_file(entry, false, true))
          end
          vim.schedule(function()
            local side = thread.side == 'old' and diff.cur_layout.a or diff.cur_layout.b
            land(side and side.id, thread)
          end)
        end)()
        return
      end
    end
  end
  -- The plan, or a file that is no longer in the diff
  local path = core.path(thread)
  local buf = vim.fn.bufadd(path)
  local win = window(buf)
  if not win and thread.root == '' then
    win = view.split_plan(path)
  elseif not win then
    vim.cmd.split(vim.fn.fnameescape(path))
    win = vim.api.nvim_get_current_win()
    vim.wo[win].diff = false
  end
  land(win, thread)
end

---Goes to the next open thread (`step` 1) or the previous one (-1), wrapping around.
function M.step(state, roots, step)
  local list = {}
  for _, id in ipairs(state.order) do
    local thread = state.threads[id]
    if not thread.resolved then
      local r, f = place(roots, thread.root, thread.file)
      local key = { r, f, thread.side == 'old' and 'a' or 'b', thread.l1, tonumber(id:match '%d+') }
      list[#list + 1] = { thread = thread, key = key }
    end
  end
  if #list == 0 then
    return false
  end
  table.sort(list, function(a, b)
    return less(a.key, b.key)
  end)
  -- Still where the last jump landed: go by the list, which also gets past threads sharing a line.
  if last and last.buf == vim.api.nvim_get_current_buf() and last.line == vim.fn.line '.' then
    for i, item in ipairs(list) do
      if item.thread.id == last.id then
        show(list[(i - 1 + step) % #list + 1].thread)
        return true
      end
    end
  end
  local here = cursor_key(roots, step)
  here[5] = step > 0 and math.huge or 0
  local found
  for i = step > 0 and 1 or #list, step > 0 and #list or 1, step do
    local past = step > 0 and less(here, list[i].key) or step < 0 and less(list[i].key, here)
    if past then
      found = list[i]
      break
    end
  end
  show((found or list[step > 0 and 1 or #list]).thread)
  return true
end

return M
