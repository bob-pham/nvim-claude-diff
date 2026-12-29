-- The diff: one Diffview tab per repository, with our own file list.
local config = require 'claude-review.config'
local git = require 'claude-review.git'
local session = require 'claude-review.session'
local M = {}

-- root path -> { view, sha, files, extra = { path = true }, all = bool }
M.repos = {}

local function is_open(repo)
  return repo.view and repo.view.tabpage and vim.api.nvim_tabpage_is_valid(repo.view.tabpage)
end

function M.is_open()
  return vim.iter(vim.tbl_values(M.repos)):any(is_open)
end

local function listing(root)
  local repo = M.repos[root]
  local files, seen = vim.deepcopy(repo.changes), {}
  for _, file in ipairs(files) do
    seen[file.path] = true
  end
  local more = repo.all and git.tracked(root) or vim.tbl_keys(repo.extra)
  table.sort(more)
  for _, path in ipairs(more) do
    if not seen[path] then
      files[#files + 1] = { path = path, status = ' ' }
    end
  end
  return files
end

---Reads the changes again. Must run inside `git.async`.
local function reload(root)
  local repo = M.repos[root]
  repo.changes = git.changes(root, repo.sha)
  repo.files = listing(root)
end

local function open_repo(root, current)
  local repo = M.repos[root]
  local files, start = vim.deepcopy(repo.files), 1
  for i, file in ipairs(files) do
    if root .. '/' .. file.path == current then
      start = i
    end
  end
  files[start].selected = true
  local CDiffView = require('diffview.api.views.diff.diff_view').CDiffView
  local GitRev = require('diffview.vcs.adapters.git.rev').GitRev
  local RevType = require('diffview.vcs.rev').RevType
  local view = CDiffView {
    git_root = root,
    rev_arg = repo.label,
    left = GitRev(RevType.COMMIT, repo.sha),
    right = GitRev(RevType.LOCAL),
    files = { working = files },
    update_files = function()
      return { working = repo.files }
    end,
  }
  if not view.valid then
    return
  end
  require('diffview.lib').add_view(view)
  view:open()
  repo.view = view
end

---Opens the review's repositories. Returns whether the base was usable, and whether anything changed.
---Must run inside `git.async`.
function M.open(meta, snapshots)
  local base = meta.base
  local current = vim.uv.fs_realpath(vim.api.nvim_buf_get_name(0))
  local shas = {}
  for _, root in ipairs(meta.roots) do
    local sha, err = git.resolve(root.path, base, snapshots)
    shas[root.path] = sha
    if not sha then
      vim.notify(('claude-review: %s: %s'):format(vim.fs.basename(root.path), err), vim.log.levels.WARN)
    end
  end
  if not next(shas) then
    return false, false
  end
  M.close()
  M.repos = {}
  local changed = {}
  for _, root in ipairs(meta.roots) do
    if shas[root.path] then
      M.repos[root.path] = { sha = shas[root.path], extra = {}, all = false, label = base }
      reload(root.path)
      if #M.repos[root.path].files > 0 then
        changed[#changed + 1] = root.path
      end
    end
  end
  if #changed == 0 then
    vim.notify 'claude-review: no changes to show. Use :ClaudeReviewFiles to review any file.'
  end
  local first
  for _, root in ipairs(changed) do
    open_repo(root, current)
    first = first or vim.api.nvim_get_current_tabpage()
  end
  if first then
    vim.api.nvim_set_current_tabpage(first)
    M.wants_focus = true
  end
  return true, #changed > 0
end

function M.focus()
  for _, repo in pairs(M.repos) do
    if is_open(repo) then
      vim.api.nvim_set_current_tabpage(repo.view.tabpage)
      return
    end
  end
end

---Updates the file lists after files changed on disk. Must run inside `git.async`.
function M.refresh()
  for root, repo in pairs(M.repos) do
    if repo.sha then
      reload(root)
      if is_open(repo) then
        if repo.view.tabpage == vim.api.nvim_get_current_tabpage() then
          repo.view:update_files()
        else
          repo.stale = true -- Diffview only updates the current tab
        end
      elseif #repo.files > 0 and repo.wanted then
        repo.wanted = false
        open_repo(root)
      end
    end
  end
end

function M.on_enter()
  for _, repo in pairs(M.repos) do
    if repo.stale and is_open(repo) and repo.view.tabpage == vim.api.nvim_get_current_tabpage() then
      repo.stale = false
      repo.view:update_files()
    end
  end
end

function M.close()
  for _, repo in pairs(M.repos) do
    if is_open(repo) then
      repo.view:close()
      require('diffview.lib').dispose_view(repo.view)
    end
    repo.view = nil
  end
end

---Adds unchanged files to the list, or shows every tracked file. Must run inside `git.async`.
function M.add(root, paths)
  local repo = M.repos[root]
  if paths then
    for _, path in ipairs(paths) do
      repo.extra[path] = true
    end
  else
    repo.all = not repo.all
  end
  repo.wanted = true
  M.refresh()
end

---Which file a buffer shows: root, path and side ('new' or 'old'), or nil.
function M.locate(buf)
  local current = package.loaded['diffview.lib'] and require('diffview.lib').get_current_view()
  if current then
    for root, repo in pairs(M.repos) do
      local layout = repo.view == current and current.cur_layout
      if layout and layout.a and layout.a.file and layout.a.file.bufnr == buf then
        return root, current.cur_entry and current.cur_entry.path or layout.a.file.path, 'old'
      end
    end
  end
  if vim.bo[buf].buftype ~= '' then
    return nil
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name == '' then
    return nil
  end
  name = vim.uv.fs_realpath(name) or name
  for root in pairs(M.repos) do
    if session.is_inside(name, root) then
      return root, name:sub(#root + 2), 'new'
    end
  end
  if name == M.plan_path then
    return '', name, 'new'
  end
end

function M.is_unchanged(root, path)
  local repo = M.repos[root]
  return repo ~= nil and not vim.iter(repo.changes):any(function(file)
    return file.path == path
  end)
end

function M.open_plan(path)
  M.plan_path = vim.uv.fs_realpath(path) or path
  if not config.options.plan.enabled then
    return
  end
  local back = vim.api.nvim_get_current_win()
  vim.cmd(('botright %dsplit %s'):format(config.options.plan.height, vim.fn.fnameescape(M.plan_path)))
  vim.wo.winfixheight = true
  vim.wo.diff = false
  vim.api.nvim_set_current_win(back)
end

return M
