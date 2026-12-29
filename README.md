# nvim-claude-diff

Review Claude's changes from Neovim, turn by turn.

You comment on lines in a [diffview.nvim](https://github.com/sindrets/diffview.nvim) diff. The comments go to the
Claude Code session you already have running. Claude replies in threads, but it cannot edit the code
until you end your turn.

![Commenting on a diff in Neovim, with the Claude Code session beside it receiving the comment, replying, then making the change](assets/demo.gif)

It comes in two halves: a Neovim plugin, and a Claude Code plugin named `nvim-review` (in `claude/`). You need both.

## Requirements

- Neovim 0.10+
- git 2.31+
- [sindrets/diffview.nvim](https://github.com/sindrets/diffview.nvim)
- Claude Code 2.1.287+
- On Linux, bubblewrap (`bwrap`) for the shell lock

## Install

### Neovim

With lazy.nvim:

```lua
{
  'bob-pham/nvim-claude-diff',
  dependencies = { 'sindrets/diffview.nvim' },
  lazy = false, -- needed so that Claude can find this Neovim
  config = function()
    require('claude-review').setup()
  end,
}
```

With `vim.pack` (Neovim 0.12):

```lua
vim.pack.add {
  'https://github.com/sindrets/diffview.nvim',
  'https://github.com/bob-pham/nvim-claude-diff',
}
require('claude-review').setup()
```

### Claude Code

```
/plugin marketplace add bob-pham/nvim-claude-diff
/plugin install nvim-review@nvim-claude-diff
```

Then run `/reload-plugins` or restart the session. Check both halves with `:checkhealth claude-review`.

## Quick start

1. Start `claude` in your project.
2. In Neovim, open a file in the same project and run `:ClaudeReview` (`<leader>vv`).
3. Select some lines, press `<leader>vc`, type a comment, then `:w` or `<C-s>` to send it.
   For several lines, select them with `V` and `j` first. `<C-s>` sends; `Esc`, `q` cancels.
4. Threads show under their lines. `<leader>vt` opens one: `r` replies, `x` resolves, `d` deletes, `q` closes.
5. Run `:ClaudeReviewDone` (`<leader>vd`). Claude makes the changes, then the turn comes back to you.
6. When you are happy, run `:ClaudeReviewClose` (`<leader>vq`).

You can also start from Claude: `/nvim-review:review [base]`, or ask it to review its diff in Neovim.

If there is a plan file for the session, it opens in a split the first time, and you can comment on it too.

## Commands and keys

Keys are also listed under the file list.

| Command | Key | What it does |
| --- | --- | --- |
| `:ClaudeReview[!] [base]` | `<leader>vv` | Start a review or return to it. `!` does not wait for a busy Claude |
| `:[range]ClaudeReviewComment [text]` | `<leader>vc` | Comment on the line or selection |
| `:ClaudeReviewThread [id]` | `<leader>vt` | Open a thread |
| `:ClaudeReviewThreads` | `<leader>vl` | List threads in the quickfix window |
| `:ClaudeReviewResolve [id]` | `<leader>vx` | Resolve a thread, or reopen it |
| `:ClaudeReviewDelete [id]` | `<leader>vX` | Delete a thread. Claude is told not to act on it |
| `:ClaudeReviewExpand [id]` | `<leader>vz` | Expand or collapse a thread |
| `:ClaudeReviewNext` | `]t` | Go to the next open thread, in any file |
| `:ClaudeReviewPrev` | `[t` | Go to the previous thread |
| `:ClaudeReviewFiles[!]` | `<leader>vf` | Add an unchanged file. `!` toggles all tracked files |
| `:ClaudeReviewDone` | `<leader>vd` | End your turn |
| `:ClaudeReviewTake` | none | Take the turn back |
| `:ClaudeReviewClose` | `<leader>vq` | Close the review. On your turn, offers to let Claude finish the work first |
| `/review-done` (in Claude) | none | End your turn without going to Neovim. Save your files first |
| `/unlock-review` (in Claude) | none | Close the review from Claude's side |

The `<leader>` keys are set by `setup()` and work in any buffer, unless you already use them for something else. `]t`
and `[t` exist only in the diff and the file list.

A file with threads is shown in full, with no folds, so that both sides of the diff stay level.

Signs in the diff: `●` open, `◆` Claude replied last, `✓` resolved.

The base is what the working tree is compared with. The default is `HEAD`. It can be any revision, `merge-base` (where
your branch left the main branch) or `last-turn` (the files as they were when you last ended your turn).

## Turns and the lock

**Your turn.** The lock starts once the Claude session has attached to the review. If Claude is busy, that happens when
it finishes. Comments are sent to the session, and ones written close together go as one message. You can keep editing,
and you can still type in the Claude chat.

**Claude's turn.** `:ClaudeReviewDone` offers to save unsaved files, records the working tree and hands over. Review
files are read-only in Neovim. Claude can edit once it starts its turn. The turn comes back when Claude
says it is finished, or when its reply ends with no background agents still running. If it was interrupted, use
`:ClaudeReviewTake`. That locks edits again but does not stop Claude.

The lock covers the reviewed repositories, their git directories and the review state directory. It applies to every
Claude Code session that has the plugin loaded, not only the attached one. A session working outside a reviewed
worktree can still commit in other worktrees of the same repository.

- `Edit`, `Write` and `NotebookEdit` are refused for locked paths.
- Shell commands run in a sandbox (`sandbox-exec` or `bwrap`) that cannot write to locked paths.
- MCP tools are refused when an argument is an absolute path inside a locked directory.

What it does not stop:

- Processes started before the review can still write.
- MCP servers that are not given a path.
- Claude Code sessions without the plugin, and any other program.

Without a sandbox tool, or with Claude Code's own sandbox turned on, shell commands are limited to a small read-only
list (such as `ls`, `cat`, `grep`, `git status`, `git diff`), joined only by pipes.

## Sessions and repositories

A session matches when its directory is the project, or is above or below it. If several match, you are asked to pick
one. With no matching session, the review does not start and you are told why.

A session started in a directory that holds several repositories reviews all of them, one diff tab each.

The review is saved on disk. After restarting Neovim, any review command or key picks it up again, such as
`<leader>vd` or `:ClaudeReview`. A running session is still needed.

## Configuration

These are the defaults. Pass only what you want to change.

```lua
require('claude-review').setup {
  -- Any revision, 'merge-base' or 'last-turn'
  base = 'HEAD',
  -- Show the session's plan in a split the first time a review opens
  plan = { enabled = true, height = 12 },
  signs = { open = '●', reply = '◆', resolved = '✓' },
  -- Set a key to false to leave it unmapped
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
  -- Choose between several sessions: function(sessions, done), call done(session or nil)
  pick_session = nil,
}
```

Highlight groups: `ClaudeReviewOpen`, `ClaudeReviewReply`, `ClaudeReviewResolved`, and for thread blocks
`ClaudeReviewBlock`, `ClaudeReviewBlockBorder`, `ClaudeReviewBlockUser`, `ClaudeReviewBlockClaude`.

In the review diff the old side is red and the new side green. Set `ClaudeReviewDiffOld`, `ClaudeReviewDiffOldText`,
`ClaudeReviewDiffNew` and `ClaudeReviewDiffNewText` to change the colours. The `Text` groups mark what changed within
a line.

## Extending

### Events

`User` autocommands. Every one has `data.review`, the review id.

| Pattern | When | Other data |
| --- | --- | --- |
| `ClaudeReviewOpened` | The diff has been opened | |
| `ClaudeReviewAttached` | A Claude session joined the review | |
| `ClaudeReviewReply` | A thread got a new reply from Claude | `thread` |
| `ClaudeReviewTurnChanged` | The turn changed | `turn` (`'user'` or `'claude'`) |
| `ClaudeReviewClosed` | The review was closed | |

```lua
vim.api.nvim_create_autocmd('User', {
  pattern = 'ClaudeReviewTurnChanged',
  callback = function(args)
    if args.data.turn == 'user' then
      vim.notify 'Your turn'
    end
  end,
})
```

### Lua API

From `require('claude-review')`:

| Function | What it does |
| --- | --- |
| `open({ base?, now? })` | Start a review or return to it |
| `comment(l1, l2, body?)` | Comment on lines of the current buffer. Asks for text without `body` |
| `reply(id, body)` | Reply on a thread, reopening it if resolved |
| `resolve(id, resolved?)` | Resolve a thread, or reopen it with `false` |
| `thread(id?)` | Open a thread, by default the one under the cursor |
| `delete(id?)` | Delete a thread, after asking |
| `expand(id?)` | Expand or collapse a thread's block |
| `jump(step?)` | Go to the next thread, or with `-1` the previous one |
| `done()` | End your turn |
| `take()` | Take the turn back |
| `close()` | Close the review. On your turn, offers to let Claude finish the work first |
| `status()` | `{ id, turn, round, attached, threads, unread }`, or `nil` with no review |
| `statusline()` | A short string for your statusline, empty with no review |

## Where state is stored

In the first of these that is set:

1. `$CLAUDE_REVIEW_STATE`
2. `$XDG_STATE_HOME/claude-review`
3. `~/.local/state/claude-review`

Neovim and Claude Code must see the same values, or they will not find each other.

Two other things are written. `:ClaudeReviewDone` records a snapshot under `refs/claude-review/<id>` in each repository,
without touching your index, stash or branches, and `:ClaudeReviewClose` removes it.

## Tests

```sh
tests/run.sh
```

## License

MIT
