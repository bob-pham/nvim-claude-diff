local config = require 'claude-review.config'
local core = require 'claude-review.core'
local git = require 'claude-review.git'
local nav = require 'claude-review.nav'
local session = require 'claude-review.session'
local store = require 'claude-review.store'
local threads = require 'claude-review.threads'
local view = require 'claude-review.view'

local M = {}

---The open review: { id, meta, state, snapshots, seen, stop } or nil.
local review
local frozen = {} -- buffers made read-only for Claude's turn
local mapped = {} -- buffers that have our keys
local group = vim.api.nvim_create_augroup('claude-review', { clear = true })

local function notify(text, level)
  vim.notify('claude-review: ' .. text, level or vim.log.levels.INFO)
end

---Lets other plugins follow a review: `User ClaudeReview<name>`.
local function emit(name, data)
  data = vim.tbl_extend('force', { review = review and review.id }, data or {})
  vim.api.nvim_exec_autocmds('User', { pattern = 'ClaudeReview' .. name, modeline = false, data = data })
end

local function need()
  if not review then
    notify('no review is open. Start one with :ClaudeReview', vim.log.levels.WARN)
  end
  return review
end

local function path_of(kind)
  return ('%s/%s.json'):format(store.review_dir(review.id), kind)
end

local function append(event)
  store.append(review.id, event)
end

---Buffers showing files under review.
local function buffers()
  return vim.iter(vim.api.nvim_list_bufs()):filter(function(buf)
    if not vim.api.nvim_buf_is_loaded(buf) or vim.bo[buf].buftype ~= '' then
      return false
    end
    local _, _, side = view.locate(buf)
    return side == 'new'
  end)
end

---@param only? string[] Map just these actions
local function map_keys(buf, only)
  if mapped[buf] then
    return
  end
  mapped[buf] = {}
  for action, spec in pairs {
    comment = { { 'n', 'x' }, ':ClaudeReviewComment<cr>', 'Comment for Claude' },
    thread = { 'n', '<cmd>ClaudeReviewThread<cr>', 'Open review thread' },
    threads = { 'n', '<cmd>ClaudeReviewThreads<cr>', 'List review threads' },
    files = { 'n', '<cmd>ClaudeReviewFiles<cr>', 'Review another file' },
    done = { 'n', '<cmd>ClaudeReviewDone<cr>', 'End your review turn' },
    close = { 'n', '<cmd>ClaudeReviewClose<cr>', 'Close the review' },
    next = { 'n', '<cmd>ClaudeReviewNext<cr>', 'Next review thread' },
    prev = { 'n', '<cmd>ClaudeReviewPrev<cr>', 'Previous review thread' },
    resolve = { 'n', '<cmd>ClaudeReviewResolve<cr>', 'Resolve or reopen thread' },
    delete = { 'n', '<cmd>ClaudeReviewDelete<cr>', 'Delete thread' },
    expand = { 'n', '<cmd>ClaudeReviewExpand<cr>', 'Expand or collapse thread' },
  } do
    local lhs = (not only or vim.list_contains(only, action)) and config.options.keys[action]
    if lhs then
      vim.keymap.set(spec[1], lhs, spec[2], { buffer = buf, silent = true, desc = spec[3] })
      table.insert(mapped[buf], { spec[1], lhs })
    end
  end
end

local function unmap_keys()
  for buf, maps in pairs(mapped) do
    if vim.api.nvim_buf_is_valid(buf) then
      for _, map in ipairs(maps) do
        pcall(vim.keymap.del, map[1], map[2], { buffer = buf })
      end
    end
  end
  mapped = {}
end

local function thaw()
  for buf in pairs(frozen) do
    if vim.api.nvim_buf_is_valid(buf) then
      vim.bo[buf].modifiable = true
    end
  end
  frozen = {}
end

local function freeze(buf)
  if vim.bo[buf].modifiable then
    frozen[buf] = true
    vim.bo[buf].modifiable = false
  end
end

---Applies whose turn it is to the buffers.
local function apply_turn()
  if review.state.turn == 'claude' then
    buffers():each(freeze)
  else
    thaw()
  end
end

local function draw()
  if review then
    threads.draw_visible(review.state)
  end
end

local function finish_locally()
  if review.stop then
    review.stop()
  end
  thaw()
  threads.clear()
  unmap_keys()
  view.close()
  emit 'Closed'
  review = nil
  vim.cmd.redrawstatus()
end

local function unread(thread)
  return (thread.replies or 0) > (review.seen[thread.id] or 0)
end

local show_attached, close_now

---Reads both logs again and reacts to what changed.
local function sync()
  if not review then
    return
  end
  local meta, state = store.load(review.id)
  if not meta or state.closed then
    notify 'the review was closed.'
    return finish_locally()
  end
  local before = review.state
  review.meta, review.state = meta, state
  if state.turn ~= before.turn then
    review.snapshots = store.read_json(path_of 'snapshots') or {} -- /review-done records them too
  end

  for id, thread in pairs(state.threads) do
    local old = before.threads[id]
    if (thread.replies or 0) > (old and old.replies or 0) then
      emit('Reply', { thread = id })
    end
  end
  if state.attached and not (before.attached and before.attached.pid == state.attached.pid) then
    emit 'Attached'
    if state.attached.background > 0 then
      notify(
        ('Claude left %d background command(s) running, which can still change files.'):format(
          state.attached.background
        ),
        vim.log.levels.WARN
      )
    end
    if review.wants_show then
      show_attached()
    end
  end
  if state.turn ~= before.turn then
    apply_turn()
    if state.turn == 'user' then
      -- Files changed on disk: load them, then find each thread again by its text.
      buffers():each(threads.forget)
      vim.cmd.checktime()
      git.async(function()
        view.refresh()
        draw()
      end)
      -- One line only: a longer message would stop Neovim at a "Press ENTER" prompt.
      local summary = (state.summary or ''):gsub('%s+', ' ')
      notify(core.shorten('your turn again. ' .. summary, math.max(20, vim.o.columns - 35)))
    end
    emit('TurnChanged', { turn = state.turn })
    if state.turn == 'user' and review.seen.closing == state.round then
      return close_now()
    end
  end
  draw()
  vim.cmd.redrawstatus()
end

---Whether the session this review belongs to is still running.
local function is_attached()
  local attached = review.state.attached
  return attached ~= nil and session.is_alive(attached.pid)
end

local function start_with(found, now)
  local id = review.id
  store.ring(found.pid, { type = 'start', review = id, now = now })
  vim.defer_fn(function()
    if review and review.id == id and not is_attached() then
      notify 'Claude is busy. The review opens when it finishes; :ClaudeReview! starts it now.'
    end
  end, 1500)
end

---Rings the attached session, or finds a new one if that has ended.
local function ring(bell)
  bell.review = review.id
  if is_attached() then
    return store.ring(review.state.attached.pid, bell)
  end
  local id = review.id
  session.pick(review.meta.roots[1].path, function(found)
    if review and review.id == id then
      start_with(found, bell.now)
    end
  end)
end

function show_attached()
  local id = review.id
  review.wants_show = false
  git.async(function()
    local ok, opened = view.open(review.meta, review.snapshots)
    if not (review and review.id == id) then
      return
    end
    if not ok then
      if review.meta.base ~= 'HEAD' then
        store.set_base(id, 'HEAD') -- the saved base is gone, such as a deleted branch
        review.meta.base = 'HEAD'
        show_attached()
      end
      return
    end
    local attached = store.read_json(('%s/sessions/%d.json'):format(store.dir(), review.state.attached.pid))
    local plan = session.plan(attached or review.state.attached)
    if plan and opened and not review.seen.plan then
      review.seen.plan = 1
      store.write_json(path_of 'seen', review.seen)
      view.open_plan(plan)
    elseif plan then
      view.plan_path = vim.uv.fs_realpath(plan)
    end
    apply_turn()
    vim.schedule(draw)
    emit 'Opened'
    if review.after then
      vim.schedule(review.after) -- after the threads are drawn
      review.after = nil
    end
  end)
end

---Follows a review from now on.
local function follow(id)
  if review and review.id ~= id then
    finish_locally()
  end
  local stop = review and review.stop
  local meta, state = store.load(id)
  review = { id = id, meta = meta, state = state }
  review.seen = store.read_json(path_of 'seen') or {}
  review.snapshots = store.read_json(path_of 'snapshots') or {}
  review.stop = stop or store.watch(id, sync)
end

---Opens the view now, or once Claude has attached.
local function show_when_attached()
  if is_attached() then
    show_attached()
  else
    review.wants_show = true
  end
end

---The directory to look for repositories in: the current file's, or the working directory.
local function here()
  local name = vim.api.nvim_buf_get_name(0)
  local dir = vim.bo.buftype == '' and name ~= '' and vim.fs.dirname(name) or vim.fn.getcwd()
  return vim.uv.fs_realpath(dir) or vim.uv.fs_realpath(vim.fn.getcwd())
end

---The repositories at `dir`, and their paths. Must run inside `git.async`.
local function roots_at(dir)
  local roots = git.roots(dir)
  if #roots == 0 then
    roots = git.roots(vim.uv.fs_realpath(vim.fn.getcwd()))
  end
  local paths = vim.tbl_map(function(root)
    return root.path
  end, roots)
  return roots, paths
end

---Runs `fn` on the open review. A review saved by an earlier Neovim is picked up first, so that no
---command needs :ClaudeReview before it. With `show`, `fn` runs once the diff is back.
local function with_review(fn, show)
  if review then
    return fn()
  end
  local dir = here()
  git.async(function()
    local _, paths = roots_at(dir)
    local meta = #paths > 0 and store.find_active(paths)
    if not meta then
      return need()
    end
    follow(meta.id)
    if not show then
      return vim.schedule(fn)
    end
    review.after = fn
    if not is_attached() then
      ring { type = 'start' }
    end
    show_when_attached()
  end)
end

---Starts a review, or returns to the open one.
---@param opts? { base?: string, now?: boolean }
function M.open(opts)
  opts = opts or {}
  local dir = here()
  git.async(function()
    if review and opts.base and opts.base ~= review.meta.base then
      local meta = vim.tbl_extend('force', review.meta, { base = opts.base })
      if view.open(meta, review.snapshots) then
        store.set_base(review.id, opts.base)
        review.meta.base = opts.base
      end
      return
    end
    if review and is_attached() and view.is_open() then
      return view.focus()
    end

    local roots, paths = roots_at(dir)
    if #roots == 0 then
      return notify('there is no git repository here.', vim.log.levels.ERROR)
    end
    local meta = store.find_active(paths)
    if meta then
      if opts.base then
        store.set_base(meta.id, opts.base)
      end
      follow(meta.id)
      if not is_attached() then
        ring { type = 'start', now = opts.now }
      end
      return show_when_attached()
    end

    session.pick(#roots == 1 and roots[1].path or dir, function(found)
      git.async(function()
        -- A session above several repositories, such as a workspace of worktrees, reviews them all.
        if found.cwd ~= roots[1].path and session.is_inside(roots[1].path, found.cwd) then
          local all = git.roots(found.cwd)
          if #all > 0 then
            roots = all
          end
        end
        follow(store.create(roots, opts.base or config.options.base))
        review.wants_show = true
        start_with(found, opts.now)
      end)
    end)
  end)
end

---Called by Claude's side when the skill starts a review there.
function M.remote_open(id)
  vim.schedule(function()
    if store.load(id) then
      follow(id)
      show_when_attached()
    end
  end)
  return 1
end

local function anchors()
  return threads.moved(review.state)
end

---Adds a comment. Without `body`, asks for it.
function M.comment(l1, l2, body, buf)
  buf = buf or vim.api.nvim_get_current_buf()
  if not review then
    return with_review(function()
      M.comment(l1, l2, body, buf)
    end, true)
  end
  local root, file, side = view.locate(buf)
  if not root then
    return notify('this file is not part of the review.', vim.log.levels.WARN)
  end
  l1, l2 = math.min(l1, l2), math.max(l1, l2)
  local text = vim.api.nvim_buf_get_lines(buf, l1 - 1, l1, false)[1]
  local function send(typed)
    local clean = core.clean(typed)
    if not (clean and review) then
      return
    end
    local _, state = store.load(review.id)
    local id, thread = core.next_ids(state)
    append {
      e = 'comment',
      id = id,
      thread = thread,
      root = root,
      file = file,
      l1 = l1,
      l2 = l2,
      side = side,
      text = text,
      body = clean,
      anchors = anchors(),
    }
    ring { type = 'sync' }
    sync()
  end
  if body then
    return send(body)
  end
  threads.input(('%s:%d%s'):format(vim.fs.basename(file), l1, l2 > l1 and '-' .. l2 or ''), send)
end

function M.reply(id, body)
  local clean = need() and core.clean(body)
  if not clean then
    return
  end
  local _, state = store.load(review.id)
  local thread = state.threads[id]
  if not thread then
    return notify('no thread ' .. id, vim.log.levels.WARN)
  end
  if thread.resolved then
    append { e = 'resolve', thread = id, resolved = false }
  end
  append {
    e = 'reply',
    id = core.next_ids(state),
    thread = id,
    body = clean,
    after = thread.replies or 0,
    anchors = anchors(),
  }
  ring { type = 'sync' }
  sync()
end

function M.resolve(id, resolved)
  if need() then
    append { e = 'resolve', thread = id, resolved = resolved ~= false }
    sync()
  end
end

---Runs `fn` on a thread: the one with `id`, or the one under the cursor.
local function on_thread(id, fn, buf, line)
  buf, line = buf or vim.api.nvim_get_current_buf(), line or vim.fn.line '.'
  if not review then
    return with_review(function()
      on_thread(id, fn, buf, line)
    end, true)
  end
  if not id then
    threads.draw(buf, review.state)
  end
  local thread = id and review.state.threads[id] or threads.at(buf, line, review.state)
  if not thread then
    return notify(id and 'no thread ' .. id or 'no thread here.')
  end
  fn(thread)
end

---Deletes a thread, after asking. Claude is told not to act on it.
function M.delete(id)
  on_thread(id, function(thread)
    local question = ('Delete thread %s?'):format(thread.id)
    if review.state.turn == 'claude' then
      question = question .. " It is Claude's turn: the change may already be made."
    end
    if vim.fn.confirm(question, '&Delete\n&Cancel', 2) ~= 1 then
      return
    end
    local _, state = store.load(review.id)
    append { e = 'delete', id = core.next_ids(state), thread = thread.id, anchors = anchors() }
    ring { type = 'sync' }
    sync()
  end)
end

---Resolves a thread, or reopens a resolved one.
function M.toggle_resolved(id)
  on_thread(id, function(thread)
    M.resolve(thread.id, not thread.resolved)
  end)
end

---Expands or collapses a thread's block.
function M.expand(id)
  on_thread(id, function(thread)
    threads.toggle(thread)
    draw()
  end)
end

---Opens a thread by id, or the one under the cursor.
function M.thread(id)
  on_thread(id, function(thread)
    if unread(thread) then
      review.seen[thread.id] = thread.replies
      store.write_json(path_of 'seen', review.seen)
      vim.cmd.redrawstatus()
    end
    threads.show(thread, {
      reply = function()
        threads.input('Reply to ' .. thread.id, function(body)
          M.reply(thread.id, body)
        end)
      end,
      resolve = function()
        M.resolve(thread.id, not review.state.threads[thread.id].resolved)
      end,
      delete = function()
        M.delete(thread.id)
      end,
    })
  end)
end

---Lists every thread in the quickfix window.
function M.threads()
  if not review then
    return with_review(M.threads, true)
  end
  local items = {}
  for _, id in ipairs(review.state.order) do
    local thread = review.state.threads[id]
    items[#items + 1] = {
      filename = thread.root == '' and thread.file or thread.root .. '/' .. thread.file,
      lnum = thread.l1,
      end_lnum = thread.l2,
      text = ('[%s %s%s] %s'):format(id, core.kind(thread), unread(thread) and ', new' or '', core.summary(thread)),
    }
  end
  vim.fn.setqflist({}, ' ', { title = 'Claude review', items = items })
  vim.cmd.copen()
end

---Jumps to the next thread, or with `step` -1 to the previous one.
function M.jump(step)
  if not review then
    return with_review(function()
      M.jump(step)
    end, true)
  end
  if not nav.step(review.state, review.meta.roots, step or 1) then
    notify 'there are no open threads.'
  end
end

---Adds an unchanged file to the diff, or with `all`, toggles showing every tracked file.
function M.files(all)
  if not review then
    return with_review(function()
      M.files(all)
    end, true)
  end
  git.async(function()
    if all then
      for _, root in ipairs(review.meta.roots) do
        if view.repos[root.path] then
          view.add(root.path)
        end
      end
      return
    end
    local items = {}
    for _, root in ipairs(review.meta.roots) do
      for _, path in ipairs(view.repos[root.path] and git.tracked(root.path) or {}) do
        items[#items + 1] = { root = root.path, path = path }
      end
    end
    vim.ui.select(items, {
      prompt = 'Add to review',
      format_item = function(item)
        return #review.meta.roots > 1 and vim.fs.basename(item.root) .. '/' .. item.path or item.path
      end,
    }, function(item)
      if item then
        git.async(function()
          view.add(item.root, { item.path })
        end)
      end
    end)
  end)
end

---Hands over to Claude.
---@param closing? boolean Close the review once Claude has finished
function M.done(closing)
  if not review then
    return with_review(function()
      M.done(closing)
    end, true)
  end
  if review.state.turn == 'claude' then
    return notify "it is already Claude's turn."
  end
  local unsaved = buffers()
    :filter(function(buf)
      return vim.bo[buf].modified
    end)
    :totable()
  if #unsaved > 0 then
    local question = ('%d file(s) under review have unsaved changes.'):format(#unsaved)
    if vim.fn.confirm(question, '&Save and end turn\n&Cancel', 1) ~= 1 then
      return
    end
    for _, buf in ipairs(unsaved) do
      vim.api.nvim_buf_call(buf, function()
        vim.cmd.write()
      end)
    end
  end
  git.async(function()
    for _, root in ipairs(review.meta.roots) do
      review.snapshots[root.path] = git.snapshot(root.path, review.id)
    end
    store.write_json(path_of 'snapshots', review.snapshots)
    review.seen.closing = closing and review.state.round + 1 or nil
    store.write_json(path_of 'seen', review.seen)
    append { e = 'end', n = review.state.round + 1, anchors = anchors() }
    ring { type = 'end' }
    sync()
    notify "Claude's turn."
  end)
end

---Takes the turn back without waiting for Claude to finish.
function M.take()
  if not review then
    return with_review(M.take)
  end
  if review.state.turn == 'user' then
    return notify 'it is already your turn.'
  end
  review.seen.closing = nil
  store.write_json(path_of 'seen', review.seen)
  append { e = 'take', n = review.state.round }
  ring { type = 'sync' }
  sync()
end

---Ends the review and lets Claude edit freely.
---Closes the review at once.
function close_now()
  local current = review
  store.close(current.id)
  if current.state.attached and session.is_alive(current.state.attached.pid) then
    store.ring(current.state.attached.pid, { type = 'sync', review = current.id })
  end
  git.async(function()
    for _, root in ipairs(current.meta.roots) do
      git.drop_snapshot(root.path, current.id)
    end
  end)
  finish_locally()
end

---Closes the review. During your turn, offers to let Claude do the work first.
function M.close()
  if not review then
    return with_review(M.close)
  end
  if review.state.turn == 'user' and is_attached() then
    local choice = vim.fn.confirm(
      'Close the review. Should Claude do the work you asked for first?',
      '&Finish, then close\n&Close now\nCa&ncel',
      1
    )
    if choice == 1 then
      return M.done(true)
    elseif choice ~= 2 then
      return
    end
  end
  close_now()
end

---A snapshot for other plugins: { id, turn, round, threads, unread }, or nil.
function M.status()
  if not review then
    return nil
  end
  local count = 0
  for _, thread in pairs(review.state.threads) do
    count = count + (unread(thread) and 1 or 0)
  end
  return {
    id = review.id,
    turn = review.state.turn,
    round = review.state.round,
    attached = review.state.attached ~= nil,
    threads = vim.deepcopy(review.state.threads),
    unread = count,
  }
end

function M.statusline()
  local status = M.status()
  if not status then
    return ''
  end
  local turn = not status.attached and 'waiting for Claude' or status.turn == 'user' and 'your turn' or "Claude's turn"
  return ('review: %s%s'):format(turn, status.unread > 0 and (', %d new'):format(status.unread) or '')
end

function M.setup(opts)
  config.setup(opts)
  threads.highlights()
  if config.options.keys.start then
    vim.keymap.set('n', config.options.keys.start, '<cmd>ClaudeReview<cr>', { desc = "Review Claude's changes" })
  end
  for action, spec in pairs {
    comment = { { 'n', 'x' }, ':ClaudeReviewComment<cr>', 'Comment for Claude' },
    thread = { { 'n' }, '<cmd>ClaudeReviewThread<cr>', 'Open review thread' },
    threads = { { 'n' }, '<cmd>ClaudeReviewThreads<cr>', 'List review threads' },
    files = { { 'n' }, '<cmd>ClaudeReviewFiles<cr>', 'Review another file' },
    done = { { 'n' }, '<cmd>ClaudeReviewDone<cr>', 'End your review turn' },
    close = { { 'n' }, '<cmd>ClaudeReviewClose<cr>', 'Close the review' },
    resolve = { { 'n' }, '<cmd>ClaudeReviewResolve<cr>', 'Resolve or reopen thread' },
    delete = { { 'n' }, '<cmd>ClaudeReviewDelete<cr>', 'Delete thread' },
    expand = { { 'n' }, '<cmd>ClaudeReviewExpand<cr>', 'Expand or collapse thread' },
  } do
    local lhs = config.options.keys[action]
    for _, mode in ipairs(lhs and spec[1] or {}) do
      if vim.fn.maparg(lhs, mode) == '' then
        vim.keymap.set(mode, lhs, spec[2], { silent = true, desc = spec[3] })
      end
    end
  end
end

vim.api.nvim_create_autocmd('ColorScheme', { group = group, callback = threads.highlights })
threads.highlights()

vim.api.nvim_create_autocmd({ 'BufWinEnter', 'WinEnter' }, {
  group = group,
  callback = function(args)
    if review and view.locate(args.buf) then
      map_keys(args.buf)
      threads.draw(args.buf, review.state)
      if review.state.turn == 'claude' and vim.bo[args.buf].buftype == '' then
        freeze(args.buf)
      end
    end
  end,
})

vim.api.nvim_create_autocmd('BufWritePost', {
  group = group,
  callback = function(args)
    if review and view.locate(args.buf) then
      git.async(view.refresh)
    end
  end,
})

-- Blocks are wrapped to the window, and faced by blank lines that depend on the text.
local redraw_timer = assert(vim.uv.new_timer())
vim.api.nvim_create_autocmd({ 'WinResized', 'TextChanged', 'InsertLeave' }, {
  group = group,
  callback = function()
    if review then
      redraw_timer:start(40, 0, vim.schedule_wrap(draw))
    end
  end,
})

vim.api.nvim_create_autocmd('User', {
  group = group,
  pattern = 'DiffviewDiffBufWinEnter',
  callback = function()
    if not review then
      return
    end
    local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
    vim.schedule(function()
      if not (review and vim.api.nvim_buf_is_valid(buf)) then
        return
      end
      local root, path, side = view.locate(buf)
      if root then
        if view.wants_focus and side == 'new' and vim.api.nvim_win_is_valid(win) then
          view.wants_focus = false
          vim.api.nvim_set_current_win(win) -- Diffview starts in its file panel
        end
        map_keys(buf)
        threads.draw(buf, review.state)
        if vim.api.nvim_win_is_valid(win) then
          view.paint(win, side)
          if view.is_unchanged(root, path) then
            vim.wo[win].foldenable = false -- otherwise an unchanged file is one closed fold
          end
        end
      end
    end)
  end,
})

-- The keys that make sense in the file list.
function view.on_panel(buf)
  if review then
    map_keys(buf, { 'next', 'prev', 'threads', 'files', 'done', 'close' })
  end
end

vim.api.nvim_create_autocmd('User', { group = group, pattern = 'DiffviewViewEnter', callback = view.on_enter })

return M
