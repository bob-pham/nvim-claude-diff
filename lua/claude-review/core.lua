-- Pure logic, with no `vim` in it, so it can be tested without an editor or a Claude session.
-- claude/hooks/core.ts is its counterpart; tests/fixtures holds cases both must agree on.
local M = {}

---Makes typed text safe to store and send. Returns nil when nothing is left.
function M.clean(text)
  text = text:gsub('\r\n?', '\n'):gsub('[%z\1-\8\11-\31\127]', '')
  local first, last = text:find '%S', #text
  while last > 0 and text:find('^%s', last) do -- a '%s+$' pattern is quadratic on long runs of spaces
    last = last - 1
  end
  return first and text:sub(first, last) or nil
end

---Computes the state of a review from the two logs.
function M.fold(user, claude)
  local state = { threads = {}, order = {}, deleted = {}, round = 0, turn = 'user', closed = false }
  local over, executed, acked = {}, {}, {}
  local last_message, last_thread = 0, 0
  local function number(id)
    return tonumber((id or ''):match '%d+$') or 0
  end

  for _, ev in ipairs(user) do
    if ev.e == 'comment' then
      state.threads[ev.thread] = {
        id = ev.thread,
        root = ev.root,
        file = ev.file,
        l1 = ev.l1,
        l2 = ev.l2,
        side = ev.side,
        text = ev.text,
        resolved = false,
        messages = { { id = ev.id, by = 'user', body = ev.body } },
      }
      state.order[#state.order + 1] = ev.thread
      last_message = math.max(last_message, number(ev.id))
      last_thread = math.max(last_thread, number(ev.thread))
    elseif ev.e == 'reply' then
      local thread = state.threads[ev.thread]
      if thread then
        table.insert(thread.messages, { id = ev.id, by = 'user', body = ev.body, after = ev.after })
      end
      last_message = math.max(last_message, number(ev.id))
    elseif ev.e == 'resolve' then
      if state.threads[ev.thread] then
        state.threads[ev.thread].resolved = ev.resolved
      end
    elseif ev.e == 'delete' then
      local thread = state.threads[ev.thread]
      if thread then
        state.threads[ev.thread] = nil
        for i, id in ipairs(state.order) do
          if id == ev.thread then
            table.remove(state.order, i)
            break
          end
        end
        state.deleted[#state.deleted + 1] = { id = ev.id, thread = thread }
      end
      last_message = math.max(last_message, number(ev.id))
    elseif ev.e == 'end' then
      state.round = math.max(state.round, ev.n)
    elseif ev.e == 'take' then
      over[ev.n] = true
    elseif ev.e == 'close' then
      state.closed = true
    end

    for id, at in pairs(ev.anchors or {}) do
      local thread = state.threads[id]
      if thread then
        thread.l1, thread.l2, thread.text = at[1], at[2], at[3]
      end
    end
  end

  -- Each user reply records how many of Claude's it came after, which puts the two logs in order.
  local replies, answered = {}, {}
  for _, ev in ipairs(claude) do
    if ev.e == 'attached' then
      state.attached = { pid = ev.pid, session = ev.session, cwd = ev.cwd, background = ev.background or 0 }
    elseif ev.e == 'ack' then
      for _, id in ipairs(ev.ids) do
        acked[id] = true
      end
    elseif ev.e == 'reply' and not state.threads[ev.thread] then
      answered[ev.thread] = true
    elseif ev.e == 'reply' then
      replies[ev.thread] = replies[ev.thread] or {}
      table.insert(replies[ev.thread], { by = 'claude', body = ev.body, done = ev.done })
    elseif ev.e == 'end' then -- handed over with /review-done
      state.round = math.max(state.round, ev.n)
    elseif ev.e == 'exec' then
      executed[ev.n] = true
    elseif ev.e == 'finish' then
      over[ev.n] = true
      state.summary = ev.summary
    end
  end
  for id, theirs in pairs(replies) do
    local thread, merged, used = state.threads[id], {}, 0
    for _, message in ipairs(thread.messages) do
      while used < math.min(message.after or 0, #theirs) do
        used = used + 1
        merged[#merged + 1] = theirs[used]
      end
      merged[#merged + 1] = message
    end
    for i = used + 1, #theirs do
      merged[#merged + 1] = theirs[i]
    end
    thread.messages, thread.replies = merged, #theirs
  end

  for _, thread in pairs(state.threads) do
    for _, message in ipairs(thread.messages) do
      message.sent = message.by == 'user' and acked[message.id] or nil
    end
  end

  -- A deletion only needs telling when Claude has seen something of the thread. Only core.ts delivers
  -- it; `known` and `sent` are here so the shared fixtures can check both sides agree.
  for _, gone in ipairs(state.deleted) do
    gone.known = answered[gone.thread.id] == true
    for _, message in ipairs(gone.thread.messages) do
      gone.known = gone.known or acked[message.id] == true
    end
    gone.sent = acked[gone.id] == true
  end

  if state.round > 0 and not over[state.round] then
    state.turn = 'claude'
  end
  state.executing = state.turn == 'claude' and executed[state.round] == true
  state.locked = state.attached ~= nil and not state.closed and not state.executing
  -- The highest numbers used, not counts: a damaged line must not make an id come round again.
  state.last_message, state.last_thread = last_message, last_thread
  return state
end

---'resolved', 'reply' when Claude spoke last, or 'open'.
function M.kind(thread)
  if thread.resolved then
    return 'resolved'
  end
  return thread.messages[#thread.messages].by == 'claude' and 'reply' or 'open'
end

---A thread's file as an absolute path. The plan has an empty root and is absolute already.
function M.path(thread)
  return thread.root == '' and thread.file or thread.root .. '/' .. thread.file
end

---Who wrote a message, as shown above it.
function M.speaker(message)
  return (message.by == 'claude' and 'Claude' or 'You') .. (message.done and ' (done)' or '')
end

---Shortens to `limit` characters without cutting one in half.
function M.shorten(text, limit)
  local count, stop = 0, #text
  for at in text:gmatch '()[%z\1-\127\194-\244][\128-\191]*' do
    count = count + 1
    if count == limit + 1 then
      stop = at - 1
    end
  end
  return count > limit and text:sub(1, stop) .. '…' or text
end

---The last message on one line.
function M.summary(thread)
  local last = thread.messages[#thread.messages]
  local text = last.body:gsub('%s+', ' ')
  return M.shorten(('%s: %s'):format(last.by == 'claude' and 'Claude' or 'You', text), 80)
end

---Finds a thread's lines after the file changed under it: the nearest line with its first line's text.
function M.relocate(lines, thread)
  local count = math.max(#lines, 1)
  local l1 = math.max(1, math.min(thread.l1, count))
  if thread.text and thread.text:find '%S' then
    for distance = 0, count do
      if lines[l1 - distance] == thread.text then
        l1 = l1 - distance
        break
      elseif lines[l1 + distance] == thread.text then
        l1 = l1 + distance
        break
      end
    end
  end
  return l1, math.min(l1 + thread.l2 - thread.l1, count)
end

---The line of the other side of a diff that is level with `line` of `side`. `hunks` are
---{ old start, old count, new start, new count }; 0 means before the first line.
function M.facing(hunks, line, side)
  local offset = 0
  for _, hunk in ipairs(hunks) do
    local start, count, other, others = hunk[1], hunk[2], hunk[3], hunk[4]
    if side == 'new' then
      start, count, other, others = other, others, start, count
    end
    if line < (count == 0 and start + 1 or start) then
      break
    elseif line < start + count then
      return others == 0 and other or other + math.min(line - start, others - 1)
    end
    offset = offset + others - count
  end
  return line + offset
end

---The next free message and thread ids.
function M.next_ids(state)
  return ('m%d'):format(state.last_message + 1), ('t%d'):format(state.last_thread + 1)
end

---A thread as markdown lines.
function M.transcript(thread)
  local lines = {}
  for i, message in ipairs(thread.messages) do
    if i > 1 then
      lines[#lines + 1] = ''
    end
    lines[#lines + 1] = '### ' .. M.speaker(message)
    for line in (message.body .. '\n'):gmatch '([^\n]*)\n' do
      lines[#lines + 1] = line
    end
  end
  return lines
end

return M
