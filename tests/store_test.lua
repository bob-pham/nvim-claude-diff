-- lua/claude-review/store.lua and git.lua, against temporary directories. Headless, no UI.
local store = require 'claude-review.store'
local git = require 'claude-review.git'

return function(t)
  local eq = t.eq

  vim.env.GIT_CONFIG_GLOBAL = '/dev/null'
  vim.env.GIT_CONFIG_NOSYSTEM = '1'

  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    local file = assert(io.open(path, 'wb'))
    file:write(text)
    file:close()
  end

  ---A test with its own temporary directory, which is also the review state.
  local function test(name, fn)
    t.test(name, function()
      local tmp = vim.fn.tempname()
      vim.fn.mkdir(tmp, 'p')
      tmp = assert(vim.uv.fs_realpath(tmp))
      vim.env.CLAUDE_REVIEW_STATE = tmp .. '/state'
      local ok, err = xpcall(fn, debug.traceback, tmp)
      vim.env.CLAUDE_REVIEW_STATE = nil
      vim.fn.delete(tmp, 'rf')
      if not ok then
        error(err, 0)
      end
    end)
  end

  local special = 'h\195\169 \240\159\154\128 "q" \'s\' \\n \\ / \t tab\nnew\r\n {"e":"close"}\n</x> \226\128\168 end'

  -- store ------------------------------------------------------------------

  test('parse: skips damaged, empty and unfinished lines', function()
    eq(store.parse '{"a":1}\n{oops\n\n{"a":2}\n{"a":3}', { { a = 1 }, { a = 2 } })
    eq(store.parse '{"a":1}', {})
    eq(store.parse '', {})
    eq(store.parse(nil), {})
    eq(store.parse '1\n"s"\nnull\ntrue\n\0\0\0\n{"a":1}\r\n', { { a = 1 } })
  end)

  test('append then load round trips special characters', function()
    local id = store.create({ { path = '/w/re po', gitdir = '/w/re po/.git', common = '/w/re po/.git' } }, 'HEAD')
    local long = ('long \195\169 '):rep(20000)
    store.append(id, {
      e = 'comment',
      id = 'm1',
      thread = 't1',
      root = '/w/re po',
      file = '-d\195\169 "x".ts',
      l1 = 1,
      l2 = 2,
      side = 'new',
      text = special,
      body = special,
    })
    store.append(id, { e = 'reply', id = 'm2', thread = 't1', body = long })
    local meta, state = store.load(id)
    eq(meta.id, id)
    eq(meta.base, 'HEAD')
    eq(meta.roots[1].path, '/w/re po')
    eq(state.threads.t1.file, '-d\195\169 "x".ts')
    eq(state.threads.t1.text, special)
    eq(state.threads.t1.messages[1].body, special)
    eq(state.threads.t1.messages[2].body, long)
    eq(select(2, store.read(store.review_dir(id) .. '/user.jsonl'):gsub('\n', '')), 2, 'one line per event')
  end)

  test('load: an unfinished line is ignored until it is complete', function()
    local id = store.create({}, 'HEAD')
    local log = store.review_dir(id) .. '/claude.jsonl'
    write(log, '{"e":"finish","n":1,"summary":"a"}\n{"e":"finish","n":1,"summary":"b"}')
    eq(select(2, store.load(id)).summary, 'a')
    write(log, '{"e":"finish","n":1,"summary":"a"}\n{"e":"finish","n":1,"summary":"b"}\n')
    eq(select(2, store.load(id)).summary, 'b')
  end)

  test('create, find_active and close', function()
    eq(store.find_active { '/w/a' }, nil, 'no state directory yet')
    local id = store.create({ { path = '/w/a', gitdir = '/w/a/.git', common = '/w/a/.git' } }, 'main')
    local meta, state = store.find_active { '/other', '/w/a' }
    eq(meta.id, id)
    eq(state.closed, false)
    eq(store.find_active { '/w/ab' }, nil)
    eq(store.find_active {}, nil)
    store.set_base(id, 'merge-base')
    eq(store.load(id).base, 'merge-base')
    store.close(id)
    eq(store.find_active { '/w/a' }, nil)
    eq(select(2, store.load(id)).closed, true)
    eq(vim.uv.fs_stat(store.dir() .. '/active/' .. id), nil)
  end)

  test('create: two reviews made in the same second are distinct', function()
    local first = store.create({ { path = '/w/a' } }, 'HEAD')
    store.close(first)
    local second = store.create({ { path = '/w/a' } }, 'HEAD')
    assert(first ~= second, 'both got id ' .. first)
    eq(select(2, store.load(second)).closed, false)
  end)

  test('load and find_active survive a missing or corrupt meta.json', function()
    eq(store.load 'nothing', nil)
    write(store.dir() .. '/reviews/bad/meta.json', '{"id":')
    write(store.dir() .. '/active/bad', '')
    write(store.dir() .. '/active/gone', '')
    eq(store.load 'bad', nil)
    eq(store.find_active { '/w/a' }, nil)
  end)

  test('read_json: missing, empty and corrupt files are nil', function(tmp)
    eq(store.read_json(tmp .. '/missing'), nil)
    for i, text in ipairs { '', '{', 'not json', '{"a":1}garbage', '\255\254' } do
      write(tmp .. '/' .. i, text)
      eq(store.read_json(tmp .. '/' .. i), nil, ('%q'):format(text))
    end
    store.write_json(tmp .. '/deep/er/x.json', { body = special })
    eq(store.read_json(tmp .. '/deep/er/x.json'), { body = special })
  end)

  -- git --------------------------------------------------------------------

  local function sh(dir, ...)
    local out = vim
      .system({ 'git', '-C', dir, '-c', 'user.name=t', '-c', 'user.email=t@t', ... }, { text = true })
      :wait(20000)
    assert(out.code == 0, out.stderr)
    return out.stdout
  end

  ---Runs `fn` inside git.async and returns its results.
  local function in_git(fn)
    local done, results
    git.async(function()
      results = { pcall(fn) }
      done = true
    end)
    assert(
      vim.wait(20000, function()
        return done
      end, 5),
      'git timed out'
    )
    assert(results[1], results[2])
    return unpack(results, 2)
  end

  local function init(dir)
    vim.fn.mkdir(dir, 'p')
    sh(dir, 'init', '-q', '-b', 'main')
    return dir
  end

  local function commit(dir)
    sh(dir, 'add', '-A')
    sh(dir, 'commit', '-qm', 'c', '--allow-empty')
  end

  local spaced, unicode, dashed = 'sp ace.txt', 'd\195\169j\195\160 \230\188\162.txt', '-dash.txt'

  local function changed(tmp)
    local repo = init(tmp .. '/repo')
    write(repo .. '/mod', 'one\ntwo\n')
    write(repo .. '/del', 'gone\n')
    write(repo .. '/old name', 'a\nb\nc\nd\ne\n')
    write(repo .. '/' .. spaced, 'x\n')
    write(repo .. '/bin', '\0\1\2')
    write(repo .. '/.gitignore', 'ignored\n')
    commit(repo)
    write(repo .. '/mod', 'one\nTWO\nthree\n')
    vim.uv.fs_unlink(repo .. '/del')
    sh(repo, 'mv', 'old name', 'new \195\169')
    write(repo .. '/' .. spaced, 'y\n')
    write(repo .. '/bin', '\0\3\4')
    write(repo .. '/' .. unicode, 'u\n')
    write(repo .. '/' .. dashed, 'd\n')
    write(repo .. '/dir/in side', 'i\n')
    write(repo .. '/ignored', 'no\n')
    return repo
  end

  local function by_path(files)
    local found = {}
    for _, file in ipairs(files) do
      assert(not found[file.path], 'listed twice: ' .. file.path)
      found[file.path] =
        { file.status, file.oldpath, file.stats and file.stats.additions, file.stats and file.stats.deletions }
    end
    return found
  end

  test('changes: modified, deleted, renamed, untracked, binary and odd names', function(tmp)
    local repo = changed(tmp)
    local files = in_git(function()
      return git.changes(repo, git.resolve(repo, 'HEAD', {}))
    end)
    eq(by_path(files), {
      mod = { 'M', nil, 2, 1 },
      del = { 'D', nil, 0, 1 },
      ['new \195\169'] = { 'R', 'old name', 0, 0 },
      [spaced] = { 'M', nil, 1, 1 },
      bin = { 'M', nil, 0, 0 },
      [unicode] = { '?' },
      [dashed] = { '?' },
      ['dir/in side'] = { '?' },
    })
  end)

  test('changes: a clean tree has none', function(tmp)
    local repo = init(tmp .. '/repo')
    write(repo .. '/a', 'a\n')
    commit(repo)
    eq(
      in_git(function()
        return git.changes(repo, git.resolve(repo, 'HEAD', {}))
      end),
      {}
    )
  end)

  local function state_of(repo)
    local index = store.read(repo .. '/.git/index')
    return {
      status = sh(repo, '--no-optional-locks', 'status', '--porcelain', '-z'),
      index = index and vim.fn.sha256(vim.base64.encode(index)),
      stash = sh(repo, 'stash', 'list'),
      branches = sh(repo, 'for-each-ref', 'refs/heads'),
    }
  end

  test('snapshot: records the tree and leaves status and the index alone', function(tmp)
    local repo = changed(tmp)
    sh(repo, 'add', 'mod') -- something staged must stay staged
    write(repo .. '/mod', 'unstaged\n')
    local before = state_of(repo)
    local sha = in_git(function()
      return git.snapshot(repo, 'r1')
    end)
    assert(sha and #sha >= 40, 'no sha')
    eq(state_of(repo), before)
    eq(vim.trim(sh(repo, 'rev-parse', 'refs/claude-review/r1')), sha)
    eq(sh(repo, 'show', sha .. ':mod'), 'unstaged\n')
    eq(sh(repo, 'show', sha .. ':' .. dashed), 'd\n')
    eq(sh(repo, 'show', sha .. ':' .. unicode), 'u\n')
    eq(sh(repo, 'ls-tree', '--name-only', sha, '--', 'ignored', 'del'), '')
    in_git(function()
      git.drop_snapshot(repo, 'r1')
    end)
    eq(sh(repo, 'for-each-ref', 'refs/claude-review'), '')
  end)

  test('snapshot: an unchanged tree has no changes since the last turn, untracked files included', function(tmp)
    local repo = init(tmp .. '/repo')
    write(repo .. '/a', 'a\n')
    commit(repo)
    write(repo .. '/untracked', 'u\n')
    local files = in_git(function()
      local snapshots = { [repo] = git.snapshot(repo, 'r1') }
      return git.changes(repo, (git.resolve(repo, 'last-turn', snapshots)))
    end)
    eq(files, {})
  end)

  test('snapshot: sees a same-size edit made in the same second as the last `git add`', function(tmp)
    local repo = init(tmp .. '/repo')
    -- Only size and mtime are compared, so the race does not depend on how fast this runs.
    sh(repo, 'config', 'core.trustctime', 'false')
    sh(repo, 'config', 'core.checkstat', 'minimal')
    local file, then_ = repo .. '/a', os.time() - 100
    write(file, 'aaa\n')
    assert(vim.uv.fs_utime(file, then_, then_))
    sh(repo, 'add', 'a')
    assert(vim.uv.fs_utime(repo .. '/.git/index', then_, then_))
    write(file, 'bbb\n')
    assert(vim.uv.fs_utime(file, then_, then_))
    eq(sh(repo, '--no-optional-locks', 'status', '--porcelain'), 'AM a\n', 'git itself sees the edit')
    local sha = in_git(function()
      return git.snapshot(repo, 'r1')
    end)
    eq(sh(repo, 'show', sha .. ':a'), 'bbb\n', 'snapshot content')
  end)

  test('a repository with no commits', function(tmp)
    local repo = init(tmp .. '/repo')
    write(repo .. '/new', 'n\n')
    write(repo .. '/staged', 's\n')
    sh(repo, 'add', 'staged')
    local sha, files = in_git(function()
      local sha = git.resolve(repo, 'HEAD', {})
      return sha, git.changes(repo, sha)
    end)
    eq(sha, '4b825dc642cb6eb9a060e54bf8d69288fbee4904')
    eq(by_path(files), { staged = { 'A', nil, 1, 0 }, new = { '?' } })
    local before = state_of(repo)
    local snap = in_git(function()
      return git.snapshot(repo, 'r1')
    end)
    eq(state_of(repo), before)
    eq(sh(repo, 'show', snap .. ':new'), 'n\n')
  end)

  test('resolve: bad bases give a reason', function(tmp)
    local repo = init(tmp .. '/repo')
    commit(repo)
    in_git(function()
      for _, base in ipairs { 'nope', '-x', '--all', '' } do
        local sha, err = git.resolve(repo, base, {})
        eq(sha, nil, base)
        assert(err and err ~= '', 'no reason for ' .. base)
      end
      local sha, err = git.resolve(repo, 'last-turn', {})
      eq(sha, nil)
      assert(err)
      eq(git.resolve(repo, 'merge-base', {}), git.resolve(repo, 'HEAD', {}))
    end)
  end)

  test('roots: from inside a repository, from a parent of several, and from neither', function(tmp)
    local a, b = init(tmp .. '/ws/a'), init(tmp .. '/ws/b c')
    vim.fn.mkdir(a .. '/sub/dir', 'p')
    vim.fn.mkdir(tmp .. '/ws/plain', 'p')
    local function root(path)
      return { path = path, gitdir = path .. '/.git', common = path .. '/.git' }
    end
    eq(
      in_git(function()
        return git.roots(a .. '/sub/dir')
      end),
      { root(a) }
    )
    local all = in_git(function()
      return git.roots(tmp .. '/ws')
    end)
    table.sort(all, function(x, y)
      return x.path < y.path
    end)
    eq(all, { root(a), root(b) })
    eq(
      in_git(function()
        return git.roots(tmp .. '/ws/plain')
      end),
      {}
    )
  end)

  test('a linked worktree has its own gitdir and a shared common one', function(tmp)
    local repo = init(tmp .. '/repo')
    write(repo .. '/a', 'a\n')
    commit(repo)
    local wt = tmp .. '/wt'
    sh(repo, 'worktree', 'add', '-q', wt, '-b', 'side')
    write(wt .. '/a', 'b\n')
    write(wt .. '/new', 'n\n')
    eq(
      in_git(function()
        return git.roots(wt)
      end),
      { { path = wt, gitdir = repo .. '/.git/worktrees/wt', common = repo .. '/.git' } }
    )
    local function both()
      return {
        store.read(repo .. '/.git/index'),
        store.read(repo .. '/.git/worktrees/wt/index'),
        sh(wt, '--no-optional-locks', 'status', '--porcelain'),
        sh(repo, '--no-optional-locks', 'status', '--porcelain'),
      }
    end
    local before = both()
    local files, sha = in_git(function()
      return git.changes(wt, git.resolve(wt, 'HEAD', {})), git.snapshot(wt, 'r1')
    end)
    eq(by_path(files), { a = { 'M', nil, 1, 1 }, new = { '?' } })
    eq(both(), before)
    eq(sh(wt, 'show', sha .. ':new'), 'n\n')
  end)
end
