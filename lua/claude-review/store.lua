-- Review state on disk. The event format is shared with claude/hooks/core.ts.
-- Neovim appends only to user.jsonl and Claude only to claude.jsonl, so neither needs a lock.
local core = require 'claude-review.core'
local uv = vim.uv
local M = {}

function M.dir()
  local own = vim.env.CLAUDE_REVIEW_STATE
  if own and own ~= '' then
    return own
  end
  local xdg = vim.env.XDG_STATE_HOME
  return (xdg and xdg ~= '' and xdg or vim.fs.normalize '~/.local/state') .. '/claude-review'
end

function M.review_dir(id)
  return ('%s/reviews/%s'):format(M.dir(), id)
end

function M.read(path)
  local file = io.open(path, 'rb')
  if not file then
    return nil
  end
  local text = file:read '*a'
  file:close()
  return text
end

local function write(path, text, mode)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  local file = assert(io.open(path, mode))
  assert(file:write(text))
  assert(file:close())
end

function M.read_json(path)
  local ok, value = pcall(vim.json.decode, M.read(path) or '')
  return ok and value or nil
end

function M.write_json(path, value)
  local tmp = ('%s.%d'):format(path, uv.os_getpid())
  write(tmp, vim.json.encode(value), 'wb')
  assert(uv.fs_rename(tmp, path))
end

---Parses complete lines only: a line still being written has no newline yet.
function M.parse(text)
  local events = {}
  for line in (text or ''):gmatch '([^\n]*)\n' do
    local ok, event = pcall(vim.json.decode, line)
    if ok and type(event) == 'table' then
      events[#events + 1] = event
    end
  end
  return events
end

function M.load(id)
  local dir = M.review_dir(id)
  local meta = M.read_json(dir .. '/meta.json')
  if not meta then
    return nil
  end
  return meta, core.fold(M.parse(M.read(dir .. '/user.jsonl')), M.parse(M.read(dir .. '/claude.jsonl')))
end

function M.append(id, event)
  write(M.review_dir(id) .. '/user.jsonl', vim.json.encode(event) .. '\n', 'ab')
end

---@param roots { path: string, gitdir: string, common: string }[]
function M.create(roots, base)
  local id = ('r%x%x%x'):format(os.time(), uv.os_getpid(), uv.hrtime() % 0xffffff)
  M.write_json(M.review_dir(id) .. '/meta.json', { id = id, roots = roots, base = base, created = os.time() })
  write(('%s/active/%s'):format(M.dir(), id), '', 'wb')
  return id
end

function M.set_base(id, base)
  local path = M.review_dir(id) .. '/meta.json'
  local meta = M.read_json(path)
  meta.base = base
  M.write_json(path, meta)
end

function M.close(id)
  M.append(id, { e = 'close' })
  uv.fs_unlink(('%s/active/%s'):format(M.dir(), id))
end

---The open review covering any of these paths.
function M.find_active(paths)
  for name in vim.fs.dir(M.dir() .. '/active') do
    local meta, state = M.load(name)
    if meta and not state.closed then
      for _, root in ipairs(meta.roots) do
        if vim.list_contains(paths, root.path) then
          return meta, state
        end
      end
    end
  end
end

---Tells the Claude session that something changed.
function M.ring(pid, bell)
  write(('%s/sessions/%d.inbox'):format(M.dir(), pid), vim.json.encode(bell) .. '\n', 'ab')
end

---Calls `on_change` when either log changes. Returns a function that stops watching.
function M.watch(id, on_change)
  local handle, timer = assert(uv.new_fs_event()), assert(uv.new_timer())
  handle:start(M.review_dir(id), {}, function()
    timer:start(50, 0, vim.schedule_wrap(on_change))
  end)
  return function()
    if not handle:is_closing() then
      handle:close()
      timer:close()
    end
  end
end

return M
