-- lua/claude-review/core.lua. No `vim` here: run.lua passes in the runner and the decoded fixtures.
local core = require 'claude-review.core'

return function(t)
  local test, eq = t.test, t.eq

  local function comment(n, more)
    local event = {
      e = 'comment',
      id = 'm' .. n,
      thread = 't' .. n,
      root = '/w/repo',
      file = 'src/app.ts',
      l1 = 10,
      l2 = 14,
      side = 'new',
      body = 'body ' .. n,
    }
    for key, value in pairs(more or {}) do
      event[key] = value
    end
    return event
  end

  local function thread(bodies, more)
    local made = { l1 = 1, l2 = 1, resolved = false, messages = {} }
    for i, body in ipairs(bodies) do
      made.messages[i] = { by = 'user', body = body }
    end
    for key, value in pairs(more or {}) do
      made[key] = value
    end
    return made
  end

  -- fixtures ---------------------------------------------------------------

  test('there are fixtures', function()
    assert(#t.fixtures > 0)
  end)

  for _, case in ipairs(t.fixtures) do
    test('fixture: ' .. case.name, function()
      local state = core.fold(case.user, case.claude)
      local want = case.expect
      for _, key in ipairs { 'turn', 'round', 'executing', 'locked', 'closed' } do
        eq(state[key], want[key], key)
      end

      local threads = {}
      for id, got in pairs(state.threads) do
        threads[id] = { l1 = got.l1, l2 = got.l2, resolved = got.resolved, messages = #got.messages }
      end
      eq(threads, want.threads, 'threads')
      eq(
        #state.order,
        (function()
          local count = 0
          for _ in pairs(want.threads) do
            count = count + 1
          end
          return count
        end)(),
        'order'
      )

      -- Pending: what the user wrote that Claude has not acknowledged, in the order written.
      local unsent, bodies = {}, {}
      for _, got in pairs(state.threads) do
        for _, message in ipairs(got.messages) do
          if message.by == 'user' then
            unsent[message.id] = not message.sent or nil
            bodies[message.id] = message.body
          end
        end
      end
      for _, gone in ipairs(state.deleted) do
        unsent[gone.id] = gone.known and not gone.sent or nil
      end
      local pending = {}
      for _, event in ipairs(case.user) do
        if (event.e == 'comment' or event.e == 'reply' or event.e == 'delete') and unsent[event.id] then
          pending[#pending + 1] = event.id
        end
        if bodies[event.id or ''] then
          eq(event.body, bodies[event.id], 'body of ' .. event.id)
        end
      end
      eq(pending, want.pending, 'pending')
    end)
  end

  -- clean ------------------------------------------------------------------

  test('clean: empty and whitespace-only text is nothing', function()
    for _, text in ipairs { '', ' ', '   \t  ', '\n\n', '\r\n\r\n', '\r', ' \t\r\n\v\f ', '\0', '\1\2\3\127', ' \0 \n ' } do
      eq(core.clean(text), nil, ('%q'):format(text))
    end
  end)

  test('clean: CRLF and lone CR become LF', function()
    eq(core.clean 'a\r\nb\rc\nd', 'a\nb\nc\nd')
    eq(core.clean 'a\r\r\nb', 'a\n\nb')
  end)

  test('clean: drops NUL, escape and other control characters', function()
    eq(core.clean 'a\0b\1c\8d\11e\12f\27[31mg\31h\127i', 'abcdef[31mghi')
  end)

  test('clean: keeps unicode, inner tabs and newlines; trims the ends', function()
    local text = 'h\195\169 \230\188\162 \240\159\154\128 e\204\129'
    eq(core.clean(text), text)
    eq(core.clean '  \n\t a\tb\n\n  c \t\n ', 'a\tb\n\n  c')
    eq(core.clean '"q" \'s\' `b` \\n {"e":1} %s %%', '"q" \'s\' `b` \\n {"e":1} %s %%')
  end)

  test('clean: invalid UTF-8 does not crash', function()
    for _, text in ipairs { '\255', '\128\128', '\195', 'a\240\159b', '\192\175', '\237\160\128' } do
      eq(core.clean(text), text, ('%q'):format(text))
    end
  end)

  test('clean: a long run of inner whitespace stays fast', function()
    local text = 'a' .. (' '):rep(40000) .. 'b'
    local start = os.clock()
    eq(core.clean(text), text)
    local took = os.clock() - start
    assert(took < 0.5, ('clean() of %d bytes ("a", 40000 spaces, "b") took %.2fs'):format(#text, took))
  end)

  -- shorten, summary, kind -------------------------------------------------

  test('shorten: cuts only past the limit', function()
    eq(core.shorten('', 0), '')
    eq(core.shorten('', 5), '')
    eq(core.shorten('abcde', 5), 'abcde')
    eq(core.shorten('abcdef', 5), 'abcde\226\128\166')
    eq(core.shorten('a', 0), '\226\128\166')
  end)

  test('shorten: never cuts a multibyte character in half', function()
    local e, rocket = '\195\169', '\240\159\154\128'
    eq(core.shorten(e:rep(5), 5), e:rep(5))
    eq(core.shorten(e:rep(6), 5), e:rep(5) .. '\226\128\166')
    eq(core.shorten('a' .. rocket .. 'bc', 2), 'a' .. rocket .. '\226\128\166')
    eq(core.shorten('a' .. rocket, 1), 'a\226\128\166')
  end)

  test('summary: the last message on one line', function()
    eq(core.summary(thread { 'first', 'two\nlines\t\there' }), 'You: two lines here')
    local theirs = thread { 'q' }
    theirs.messages[2] = { by = 'claude', body = 'a\n\nb' }
    eq(core.summary(theirs), 'Claude: a b')
    eq(core.summary(thread { '' }), 'You: ')
    eq(core.summary(thread { ('x'):rep(75) }), 'You: ' .. ('x'):rep(75))
    eq(core.summary(thread { ('x'):rep(76) }), 'You: ' .. ('x'):rep(75) .. '\226\128\166')
  end)

  test('kind: resolved, then who spoke last', function()
    local one = thread { 'q' }
    eq(core.kind(one), 'open')
    one.messages[2] = { by = 'claude', body = 'a' }
    eq(core.kind(one), 'reply')
    one.resolved = true
    eq(core.kind(one), 'resolved')
  end)

  -- transcript -------------------------------------------------------------

  test('transcript: keeps blank lines and a trailing newline', function()
    eq(core.transcript(thread { 'a\n\n\nb' }), { '### You', 'a', '', '', 'b' })
    eq(core.transcript(thread { 'a\n' }), { '### You', 'a', '' })
    eq(core.transcript(thread { '\na' }), { '### You', '', 'a' })
    eq(core.transcript(thread { 'a', 'b' }), { '### You', 'a', '', '### You', 'b' })
  end)

  test('transcript: marks a done reply', function()
    local state = core.fold({ comment(1) }, { { e = 'reply', thread = 't1', body = 'fixed', done = true } })
    eq(core.transcript(state.threads.t1), { '### You', 'body 1', '', '### Claude (done)', 'fixed' })
  end)

  local function order(user, claude)
    local bodies = {}
    for i, message in ipairs(core.fold(user, claude).threads.t1.messages) do
      bodies[i] = message.body
    end
    return bodies
  end

  test('transcript: interleaves the two logs using `after`', function()
    local claude = { { e = 'reply', thread = 't1', body = 'c1' }, { e = 'reply', thread = 't1', body = 'c2' } }
    local function reply(body, after)
      return { e = 'reply', id = body, thread = 't1', body = body, after = after }
    end
    eq(order({ comment(1), reply('u', 0) }, claude), { 'body 1', 'u', 'c1', 'c2' })
    eq(order({ comment(1), reply('u', 1) }, claude), { 'body 1', 'c1', 'u', 'c2' })
    eq(order({ comment(1), reply('u', 2) }, claude), { 'body 1', 'c1', 'c2', 'u' })
    eq(order({ comment(1), reply('u', 1), reply('v', 2) }, claude), { 'body 1', 'c1', 'u', 'c2', 'v' })
    eq(order({ comment(1), reply('u', 9) }, claude), { 'body 1', 'c1', 'c2', 'u' }, 'after past the end')
    eq(order({ comment(1), reply 'u' }, claude), { 'body 1', 'u', 'c1', 'c2' }, 'no after')
  end)

  -- relocate ---------------------------------------------------------------

  local function at(lines, l1, l2, text)
    return { core.relocate(lines, { l1 = l1, l2 = l2, text = text }) }
  end

  test('relocate: stays when the text has not moved', function()
    eq(at({ 'a', 'b', 'c', 'd' }, 2, 3, 'b'), { 2, 3 })
  end)

  test('relocate: follows text moved down or up', function()
    eq(at({ 'n', 'n', 'n', 'a', 'b', 'c' }, 2, 3, 'b'), { 5, 6 })
    eq(at({ 'b', 'c', 'x', 'x', 'x' }, 4, 5, 'b'), { 1, 2 })
  end)

  test('relocate: picks the nearest duplicate, the upper one on a tie', function()
    eq(at({ 'd', 'x', 'x', 'x', 'd', 'x' }, 4, 4, 'd'), { 5, 5 })
    eq(at({ 'd', 'x', 'x', 'x', 'd', 'x' }, 2, 2, 'd'), { 1, 1 })
    eq(at({ 'd', 'x', 'd' }, 2, 2, 'd'), { 1, 1 })
  end)

  test('relocate: keeps its place when the text is gone', function()
    eq(at({ 'a', 'b', 'c' }, 2, 3, 'zzz'), { 2, 3 })
    eq(at({ 'a', 'b', 'c' }, 2, 9, 'zzz'), { 2, 3 }, 'end clamped')
    eq(at({ 'a', ' b' }, 1, 1, 'b'), { 1, 1 }, 'whitespace matters')
  end)

  test('relocate: matches text literally', function()
    eq(at({ 'x', 'f(a.*)[1]%s' }, 1, 1, 'f(a.*)[1]%s'), { 2, 2 })
  end)

  test('relocate: an empty file', function()
    eq(at({}, 5, 8, 'a'), { 1, 1 })
    eq(at({}, 1, 1, nil), { 1, 1 })
  end)

  test('relocate: a blank or missing first line is not searched for', function()
    eq(at({ '', 'a', 'b', 'c' }, 3, 4, ''), { 3, 4 })
    eq(at({ '  ', 'a', 'b', 'c' }, 3, 4, '  '), { 3, 4 })
    eq(at({ 'a', 'b', 'c' }, 2, 2, nil), { 2, 2 })
  end)

  test('relocate: l1 beyond the end', function()
    eq(at({ 'a', 'b', 'c' }, 50, 52, 'a'), { 1, 3 })
    eq(at({ 'a', 'b', 'c' }, 50, 52, 'zzz'), { 3, 3 })
    eq(at({ 'a', 'b', 'c' }, 0, 0, 'zzz'), { 1, 1 })
  end)

  -- next_ids ---------------------------------------------------------------

  local function ids(user, claude)
    return { core.next_ids(core.fold(user, claude or {})) }
  end

  test('next_ids: counts messages and threads', function()
    eq(ids {}, { 'm1', 't1' })
    eq(ids { comment(1) }, { 'm2', 't2' })
    eq(ids { comment(1), { e = 'reply', id = 'm2', thread = 't1', body = 'x' }, comment(3, { thread = 't2' }) }, {
      'm4',
      't3',
    })
    eq(ids({ comment(1) }, { { e = 'reply', thread = 't1', body = 'c' } }), { 'm2', 't2' }, 'Claude takes no ids')
  end)

  test('next_ids: a reply to a missing thread still uses its message id', function()
    eq(ids { comment(1), { e = 'reply', id = 'm2', thread = 't9', body = 'x' } }, { 'm3', 't2' })
  end)

  test('next_ids: does not reuse ids when an earlier line was lost to damage', function()
    -- The line for comment m1/t1 was damaged and skipped, leaving only m2/t2.
    local message, made = core.next_ids(core.fold({ comment(2) }, {}))
    assert(made ~= 't2', 'next thread id is t2, which already exists')
    assert(message ~= 'm2', 'next message id is m2, which already exists')
  end)

  test('facing: the level line on the other side of a diff', function()
    local hunks = { { 2, 0, 3, 2 }, { 5, 2, 7, 1 } } -- two lines added after 2, then two became one
    eq(core.facing(hunks, 2, 'old'), 2)
    eq(core.facing(hunks, 3, 'old'), 5)
    eq(core.facing(hunks, 6, 'old'), 7)
    eq(core.facing(hunks, 7, 'old'), 8)
    eq(core.facing(hunks, 4, 'new'), 2)
    eq(core.facing(hunks, 7, 'new'), 5)
  end)
end
