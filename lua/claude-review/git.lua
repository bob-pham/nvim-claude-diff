-- Async git. Everything except `async` must run inside `M.async`.
local M = {}

---Runs `fn` as a coroutine, reporting its errors.
function M.async(fn)
  local co = coroutine.create(fn)
  local function step(...)
    local ok, err = coroutine.resume(co, ...)
    if not ok then
      vim.notify('claude-review: ' .. tostring(err), vim.log.levels.ERROR)
    end
  end
  M._step = M._step or setmetatable({}, { __mode = 'k' })
  M._step[co] = step
  step()
end

---Output of a git command, or nil and the error.
function M.run(cwd, args, env)
  local step = M._step[coroutine.running()]
  vim.system(vim.list_extend({ 'git', '-C', cwd }, args), { env = env }, vim.schedule_wrap(step))
  local out = coroutine.yield()
  if out.code ~= 0 then
    return nil, vim.trim(out.stderr or '')
  end
  return out.stdout
end

local function line(cwd, ...)
  local out, err = M.run(cwd, { ... })
  return out and vim.trim(out), err
end

---Repositories for a directory: the one it is in, or those directly below it.
function M.roots(dir)
  local tops = { line(dir, 'rev-parse', '--show-toplevel') }
  if not tops[1] then
    tops = {}
    for name in vim.fs.dir(dir) do
      if vim.uv.fs_stat(('%s/%s/.git'):format(dir, name)) then
        tops[#tops + 1] = ('%s/%s'):format(dir, name)
      end
    end
  end
  local roots = {}
  for _, top in ipairs(tops) do
    local gitdir = line(top, 'rev-parse', '--absolute-git-dir')
    local common = line(top, 'rev-parse', '--path-format=absolute', '--git-common-dir')
    if gitdir and common then
      roots[#roots + 1] = {
        path = assert(vim.uv.fs_realpath(top)),
        gitdir = vim.uv.fs_realpath(gitdir) or gitdir,
        common = vim.uv.fs_realpath(common) or common,
      }
    end
  end
  return roots
end

---Turns a base into a commit.
function M.resolve(root, base, snapshots)
  if base == 'last-turn' then
    local sha = snapshots[root]
    return sha, 'there is no earlier turn to compare with yet'
  end
  if base == 'merge-base' then
    for _, main in ipairs { 'origin/HEAD', 'origin/main', 'origin/master', 'main', 'master' } do
      local sha = line(root, 'merge-base', 'HEAD', main)
      if sha then
        return sha
      end
    end
    return nil, 'no main branch found'
  end
  local sha, err = line(root, 'rev-parse', '--verify', '--quiet', base .. '^{commit}')
  if not sha and base == 'HEAD' then
    return line(root, 'hash-object', '-t', 'tree', '/dev/null') -- no commits yet
  end
  return sha, err ~= '' and err or ('unknown revision ' .. base)
end

local function split(out)
  return vim.split(out or '', '\0', { plain = true, trimempty = true })
end

---Changed and untracked files since `sha`, as Diffview file data.
function M.changes(root, sha)
  local files, stats = {}, {}
  local numbers = split(M.run(root, { 'diff', '--numstat', '-z', '-M', sha }))
  local i = 1
  while i <= #numbers do
    local add, del, path = numbers[i]:match '^(%S+)\t(%S+)\t(.*)$'
    if path == '' then -- a rename: the old and new names follow
      path, i = numbers[i + 2], i + 2
    end
    if path then
      stats[path] = { additions = tonumber(add) or 0, deletions = tonumber(del) or 0 }
    end
    i = i + 1
  end

  local names = split(M.run(root, { 'diff', '--name-status', '-z', '-M', sha }))
  i = 1
  while i <= #names do
    local status = names[i]:sub(1, 1)
    local path, oldpath = names[i + 1], nil
    if status == 'R' or status == 'C' then
      oldpath, path, i = path, names[i + 2], i + 1
    end
    files[#files + 1] = { path = path, oldpath = oldpath, status = status, stats = stats[path] }
    i = i + 2
  end
  local deleted = {}
  for _, file in ipairs(files) do
    deleted[file.path] = file.status == 'D' and file or nil
  end
  local same = {}
  for _, path in ipairs(split(M.run(root, { 'ls-files', '-z', '--others', '--exclude-standard' }))) do
    if deleted[path] then
      -- A snapshot holds untracked files too, and git calls those deleted. Compare them ourselves.
      local now, before = line(root, 'hash-object', '--', path), line(root, 'rev-parse', sha .. ':' .. path)
      same[path] = now == before
      deleted[path].status, deleted[path].stats = 'M', nil
    else
      files[#files + 1] = { path = path, status = '?' }
    end
  end
  return vim.tbl_filter(function(file)
    return not same[file.path]
  end, files)
end

function M.tracked(root)
  return split(M.run(root, { 'ls-files', '-z' }))
end

---Records the working tree as a commit without touching the index, the stash or any branch.
function M.snapshot(root, id)
  local index = vim.fn.tempname()
  local real = line(root, 'rev-parse', '--path-format=absolute', '--git-path', 'index')
  if real then
    vim.uv.fs_copyfile(real, index)
    -- A newer index would make git trust file times it should check, and miss a just-made edit.
    local stat = vim.uv.fs_stat(real)
    if stat then
      vim.uv.fs_utime(index, stat.mtime.sec, stat.mtime.sec)
    end
  end
  local env = {
    GIT_INDEX_FILE = index,
    GIT_AUTHOR_NAME = 'claude-review',
    GIT_AUTHOR_EMAIL = 'claude-review@localhost',
    GIT_COMMITTER_NAME = 'claude-review',
    GIT_COMMITTER_EMAIL = 'claude-review@localhost',
  }
  M.run(root, { 'add', '-A' }, env)
  local tree = M.run(root, { 'write-tree' }, env)
  local sha = tree and M.run(root, { 'commit-tree', vim.trim(tree), '-m', 'claude-review snapshot' }, env)
  vim.uv.fs_unlink(index)
  if not sha then
    return nil
  end
  sha = vim.trim(sha)
  M.run(root, { 'update-ref', 'refs/claude-review/' .. id, sha }) -- keeps it from being collected
  return sha
end

function M.drop_snapshot(root, id)
  M.run(root, { 'update-ref', '-d', 'refs/claude-review/' .. id })
end

return M
