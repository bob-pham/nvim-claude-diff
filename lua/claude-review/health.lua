-- :checkhealth claude-review
local session = require 'claude-review.session'
local store = require 'claude-review.store'
local health = vim.health
local M = {}

local CLAUDE_MIN = '2.1.287'
local GIT_MIN = '2.31.0'
local INSTALL = {
  'In Claude Code, run:',
  '/plugin marketplace add bob-pham/nvim-claude-diff',
  '/plugin install nvim-review@nvim-claude-diff',
  'Then run /reload-plugins or restart the session.',
}

---Runs a command and returns its exit code and output. A command that cannot start gives nil.
local function run(argv)
  local ok, job = pcall(vim.system, argv, { text = true, timeout = 5000 })
  if not ok then
    return nil, ''
  end
  local out = job:wait()
  return out.code, out.stdout or ''
end

local function check_version(name, argv, min, advice)
  if vim.fn.executable(argv[1]) == 0 then
    return health.error(('`%s` is not on your PATH'):format(argv[1]), advice)
  end
  local code, out = run(argv)
  local version = code == 0 and out:match '%d+%.%d+%.%d+'
  if not version then
    health.warn(('could not read the %s version'):format(name), advice)
  elseif vim.version.lt(version, min) then
    health.error(('%s %s is too old, %s or newer is needed'):format(name, version, min), advice)
  else
    health.ok(('%s %s'):format(name, version))
  end
end

local function check_requirements()
  health.start 'claude-review: requirements'
  if vim.fn.has 'nvim-0.10' == 1 then
    health.ok('Neovim ' .. tostring(vim.version()))
  else
    health.error 'Neovim 0.10 or newer is needed'
  end
  check_version('git', { 'git', '--version' }, GIT_MIN, 'Install git 2.31 or newer')
  if pcall(require, 'diffview') then
    health.ok 'diffview.nvim is installed'
  else
    health.error('diffview.nvim was not found', 'Install sindrets/diffview.nvim')
  end
  check_version('Claude Code', { 'claude', '--version' }, CLAUDE_MIN, 'Install or update Claude Code')
end

local function check_sandbox()
  health.start 'claude-review: shell lock'
  local os = vim.uv.os_uname().sysname
  local name, argv
  if os == 'Darwin' then
    name, argv = 'sandbox-exec', { '/usr/bin/sandbox-exec', '-p', '(version 1)(allow default)', '/usr/bin/true' }
  elseif os == 'Linux' then
    name, argv = 'bwrap', { 'bwrap', '--dev-bind', '/', '/', 'true' }
  end
  local fallback = 'During your turn, Claude can then only run a small list of read-only shell commands.'
  if not name then
    health.warn(('no sandbox tool is supported on %s'):format(os), fallback)
  elseif run(argv) == 0 then
    health.ok(name .. ' works')
    health.info "With Claude Code's own sandbox turned on, the read-only command list is used instead."
  else
    local advice = os == 'Linux' and { 'Install bubblewrap.', fallback } or fallback
    health.warn(name .. ' is missing or does not work', advice)
  end
end

local function check_state()
  health.start 'claude-review: state'
  local dir = store.dir()
  local probe = ('%s/.health-%d'):format(dir, vim.uv.os_getpid())
  local ok, err = pcall(function()
    vim.fn.mkdir(dir, 'p')
    local file = assert(io.open(probe, 'wb'))
    file:close()
    assert(vim.uv.fs_unlink(probe))
  end)
  if ok then
    health.ok('state directory is writable: ' .. dir)
  else
    health.error(
      ('state directory is not writable: %s (%s)'):format(dir, err),
      'Set CLAUDE_REVIEW_STATE or XDG_STATE_HOME, for both Neovim and Claude Code'
    )
  end
end

local function check_sessions(cwd)
  health.start 'claude-review: Claude sessions'
  local found = session.find(cwd)
  for _, s in ipairs(found) do
    health.ok(('session with the plugin loaded: %s (pid %d)'):format(vim.fn.fnamemodify(s.cwd, ':~'), s.pid))
  end
  if #found > 0 then
    return
  end
  local why
  session.explain(cwd, function(text)
    why = text
  end)
  vim.wait(6000, function()
    return why ~= nil
  end, 20)
  health.warn(why or 'No Claude session with the plugin was found for this directory.', INSTALL)
end

local function check_review(cwd)
  health.start 'claude-review: open review'
  local found = false
  for name in vim.fs.dir(store.dir() .. '/active') do
    local meta, state = store.load(name)
    if meta and not state.closed then
      for _, root in ipairs(meta.roots) do
        if session.is_related(root.path, cwd) then
          local turn = state.turn == 'user' and 'your turn' or "Claude's turn"
          local attached = state.attached and session.is_alive(state.attached.pid)
          health.info(
            ('review %s is open: %s, %s'):format(name, turn, attached and 'session running' or 'no running session')
          )
          found = true
          break
        end
      end
    end
  end
  if not found then
    health.info 'no open review for this directory'
  end
end

function M.check()
  local cwd = vim.fn.getcwd()
  cwd = vim.uv.fs_realpath(cwd) or cwd
  check_requirements()
  check_sandbox()
  check_state()
  check_sessions(cwd)
  check_review(cwd)
end

return M
