local M = {}

---@class ClaudeReview.Config
M.defaults = {
  -- What to compare with: any revision, 'merge-base' or 'last-turn'
  base = 'HEAD',
  -- Show the session's plan in a split the first time a review opens
  plan = { enabled = true, height = 12 },
  signs = { open = '●', reply = '◆', resolved = '✓' },
  -- Set a key to false to leave it unmapped. `start` is global; the rest exist only in review buffers.
  keys = {
    start = '<leader>vv',
    comment = '<leader>vc',
    thread = '<leader>vt',
    threads = '<leader>vl',
    files = '<leader>vf',
    done = '<leader>vd',
    close = '<leader>vq',
    next = ']t',
    prev = '[t',
    resolve = '<leader>vx',
    delete = '<leader>vX',
    expand = '<leader>vz',
  },
  -- Choose between several matching Claude sessions: function(sessions, done), done(session or nil)
  pick_session = nil,
}

M.options = vim.deepcopy(M.defaults)

function M.setup(opts)
  M.options = vim.tbl_deep_extend('force', vim.deepcopy(M.defaults), opts or {})
end

return M
