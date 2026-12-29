-- Windows and buffers are real. Diffview is stood in for by the part of its layout the plugin reads,
-- so these run without it.
return function(t)
  local config = require 'claude-review.config'
  local nav = require 'claude-review.nav'
  local threads = require 'claude-review.threads'
  local view = require 'claude-review.view'
  config.setup {}

  local function write(path, lines)
    vim.fn.writefile(lines, path)
    return vim.uv.fs_realpath(path)
  end

  ---Runs `fn` with an empty directory, and leaves no windows or buffers behind.
  local function inside(fn)
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, 'p')
    local ok, err = xpcall(fn, debug.traceback, vim.uv.fs_realpath(dir))
    threads.clear()
    view.repos, view.plan_path = {}, nil
    vim.cmd 'silent! only!'
    vim.cmd 'silent! %bwipeout!'
    vim.fn.delete(dir, 'rf')
    assert(ok, err)
  end

  ---An open diff of `file.txt`, listed as changed or not.
  local function diff(root, changed)
    write(root .. '/file.txt', { 'one', 'two', 'three' })
    vim.cmd.edit(root .. '/file.txt')
    local new = { id = vim.api.nvim_get_current_win(), file = { bufnr = vim.api.nvim_get_current_buf() } }
    vim.cmd 'leftabove vnew'
    vim.bo.buftype = 'nofile'
    local old = { id = vim.api.nvim_get_current_win(), file = { bufnr = vim.api.nvim_get_current_buf() } }
    old.file.path = 'file.txt'
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'one', 'two', 'three' })
    view.repos[root] = {
      view = { tabpage = vim.api.nvim_get_current_tabpage(), cur_layout = { a = old, b = new } },
      changes = changed and { { path = 'file.txt' } } or {},
      files = { { path = 'file.txt' } },
    }
    -- as on entering a diff window
    view.unfold_unchanged(old.id)
    view.unfold_unchanged(new.id)
    return old.id, new.id
  end

  local function thread(root, file, line)
    local messages = { { by = 'user', body = 'x' } }
    return { id = 't1', root = root, file = file, side = 'new', l1 = line, l2 = line, messages = messages }
  end

  local none = { threads = {}, order = {} }
  local function one(item)
    return { threads = { t1 = item }, order = { 't1' } }
  end

  for _, case in ipairs {
    { name = 'an unchanged file stays unfolded after its last thread goes', changed = false, folds = false },
    { name = 'a changed file folds again after its last thread goes', changed = true, folds = true },
  } do
    t.test(case.name, function()
      inside(function(root)
        local old, new = diff(root, case.changed)
        local buf = vim.api.nvim_win_get_buf(new)
        threads.draw(buf, one(thread(root, 'file.txt', 2)))
        t.eq({ vim.wo[old].foldenable, vim.wo[new].foldenable }, { false, false }, 'with a thread')
        threads.draw(buf, none)
        t.eq({ vim.wo[old].foldenable, vim.wo[new].foldenable }, { case.folds, case.folds }, 'without')
      end)
    end)
  end

  ---Jumps from a window beside another to the only thread, and returns the window it lands in.
  local function jump(dir, item)
    vim.cmd 'vsplit'
    t.eq(nav.step(one(item), { { path = dir } }, 1), true)
    t.eq(vim.api.nvim_buf_get_name(0), item.root == '' and item.file or item.root .. '/' .. item.file)
    t.eq(vim.fn.line '.', item.l1)
    return vim.api.nvim_get_current_win()
  end

  t.test('a closed plan is reopened where it was first opened', function()
    inside(function(dir)
      view.plan_path = write(dir .. '/plan.md', { 'a', 'b', 'c' })
      local win = jump(dir, thread('', view.plan_path, 3))
      t.eq(vim.api.nvim_win_get_height(win), config.options.plan.height, 'height')
      t.eq(vim.api.nvim_win_get_width(win), vim.o.columns, 'width')
      t.eq(vim.wo[win].winfixheight, true, 'fixed height')
    end)
  end)

  t.test('a file that left the diff is split off without the plan layout', function()
    inside(function(dir)
      write(dir .. '/gone.txt', { 'a', 'b', 'c' })
      local win = jump(dir, thread(dir, 'gone.txt', 2))
      t.eq(vim.wo[win].winfixheight, false)
    end)
  end)
end
