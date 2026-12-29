if vim.g.loaded_claude_review then
  return
end
vim.g.loaded_claude_review = true

local function review()
  return require 'claude-review'
end
local command = vim.api.nvim_create_user_command

command('ClaudeReview', function(cmd)
  review().open { base = cmd.args ~= '' and cmd.args or nil, now = cmd.bang }
end, {
  nargs = '?',
  bang = true,
  complete = function(lead)
    return vim.tbl_filter(function(base)
      return vim.startswith(base, lead)
    end, { 'HEAD', 'merge-base', 'last-turn' })
  end,
  desc = "Review Claude's changes (! starts even while Claude is busy)",
})
command('ClaudeReviewComment', function(cmd)
  review().comment(cmd.line1, cmd.line2, cmd.args ~= '' and cmd.args or nil)
end, { range = true, nargs = '*', desc = 'Comment on lines for Claude' })
command('ClaudeReviewThread', function(cmd)
  review().thread(cmd.args ~= '' and cmd.args or nil)
end, { nargs = '?', desc = 'Open a review thread' })
command('ClaudeReviewThreads', function()
  review().threads()
end, { desc = 'List review threads' })
command('ClaudeReviewResolve', function(cmd)
  review().toggle_resolved(cmd.args ~= '' and cmd.args or nil)
end, { nargs = '?', desc = 'Resolve or reopen a review thread' })
command('ClaudeReviewDelete', function(cmd)
  review().delete(cmd.args ~= '' and cmd.args or nil)
end, { nargs = '?', desc = 'Delete a review thread' })
command('ClaudeReviewExpand', function(cmd)
  review().expand(cmd.args ~= '' and cmd.args or nil)
end, { nargs = '?', desc = "Expand or collapse a thread's block" })
command('ClaudeReviewNext', function()
  review().jump(1)
end, { desc = 'Go to the next review thread' })
command('ClaudeReviewPrev', function()
  review().jump(-1)
end, { desc = 'Go to the previous review thread' })
command('ClaudeReviewFiles', function(cmd)
  review().files(cmd.bang)
end, { bang = true, desc = 'Add an unchanged file to the review (! toggles all files)' })
command('ClaudeReviewDone', function()
  review().done()
end, { desc = "End your turn and start Claude's" })
command('ClaudeReviewTake', function()
  review().take()
end, { desc = "Take the turn back during Claude's turn" })
command('ClaudeReviewClose', function()
  review().close()
end, { desc = 'Close the review and let Claude edit' })

-- Tells Claude's side which Neovim to open a review in when it starts there.
local entry
vim.api.nvim_create_autocmd({ 'VimEnter', 'DirChanged' }, {
  callback = vim.schedule_wrap(function()
    if vim.v.servername == '' or #vim.api.nvim_list_uis() == 0 then
      return
    end
    local store = require 'claude-review.store'
    entry = ('%s/nvim/%d.json'):format(store.dir(), vim.uv.os_getpid())
    local cwd = vim.fn.getcwd()
    vim.fn.mkdir(vim.fs.dirname(entry), 'p')
    store.write_json(entry, { server = vim.v.servername, cwd = vim.uv.fs_realpath(cwd) or cwd })
  end),
})
vim.api.nvim_create_autocmd('VimLeavePre', {
  callback = function()
    if entry then
      vim.uv.fs_unlink(entry)
    end
  end,
})
