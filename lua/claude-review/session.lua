-- Finds live Claude sessions that have the nvim-review plugin loaded.
local store = require 'claude-review.store'
local M = {}

function M.is_alive(pid)
  return pid ~= nil and vim.uv.kill(pid, 0) == 0
end

function M.is_inside(path, dir)
  return path == dir or vim.startswith(path, dir == '/' and dir or dir .. '/')
end

function M.is_related(a, b)
  return M.is_inside(a, b) or M.is_inside(b, a)
end

---Live sessions for a path, closest directory first.
function M.find(path)
  local found = {}
  local dir = store.dir() .. '/sessions'
  for name in vim.fs.dir(dir) do
    if vim.endswith(name, '.json') then
      local session = store.read_json(dir .. '/' .. name)
      if session and M.is_alive(session.pid) and M.is_related(session.cwd, path) then
        found[#found + 1] = session
      end
    end
  end
  table.sort(found, function(a, b)
    local da, db = math.abs(#a.cwd - #path), math.abs(#b.cwd - #path)
    if da ~= db then
      return da < db
    end
    return a.pid > b.pid
  end)
  return found
end

---Why no session was found: none is running, or one runs without the plugin.
function M.explain(path, done)
  local none = ('No Claude session for %s. Start `claude` there and retry.'):format(vim.fn.fnamemodify(path, ':~'))
  if vim.fn.executable 'claude' == 0 then
    return done(none)
  end
  vim.system({ 'claude', 'agents', '--json' }, { text = true, timeout = 5000 }, function(out)
    vim.schedule(function()
      local ok, sessions = pcall(vim.json.decode, out.stdout or '')
      for _, session in ipairs(ok and type(sessions) == 'table' and sessions or {}) do
        local cwd = session.cwd and vim.uv.fs_realpath(session.cwd)
        if cwd and session.kind == 'interactive' and M.is_related(cwd, path) then
          return done(
            'A Claude session is running here without the nvim-review plugin. '
              .. 'Install it, then run /reload-plugins there or restart it. See :checkhealth claude-review.'
          )
        end
      end
      done(none)
    end)
  end)
end

---@param done fun(session: table)
function M.pick(path, done)
  local found = M.find(path)
  if #found == 0 then
    return M.explain(path, function(why)
      vim.notify(why, vim.log.levels.ERROR)
    end)
  end
  if #found == 1 then
    return done(found[1])
  end
  local choose = require('claude-review.config').options.pick_session
    or function(sessions, picked)
      vim.ui.select(sessions, {
        prompt = 'Claude session',
        format_item = function(s)
          return ('%s (pid %d)'):format(vim.fn.fnamemodify(s.cwd, ':~'), s.pid)
        end,
      }, picked)
    end
  choose(found, function(session)
    if session then
      done(session)
    end
  end)
end

---The plan file of a session, or nil.
function M.plan(session)
  if session.plan and vim.uv.fs_stat(session.plan) then
    return session.plan
  end
  local config = vim.env.CLAUDE_CONFIG_DIR or vim.fs.normalize '~/.claude'
  return vim.fn.glob(('%s/plans/*-of-%s.md'):format(config, session.session), true, true)[1]
end

return M
