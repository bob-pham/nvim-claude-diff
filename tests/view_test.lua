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

  t.test('a block fits the window in this tab, not a wider one in another', function()
    inside(function(root)
      write(root .. '/file.txt', { 'one', 'two', 'three' })
      vim.cmd.edit(root .. '/file.txt') -- full width, left open in the first tab
      view.repos[root] = { changes = {}, files = { { path = 'file.txt' } } }
      vim.cmd 'tab split'
      vim.cmd 'vsplit'
      vim.cmd 'vertical resize 30'
      local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
      threads.draw(buf, one(thread(root, 'file.txt', 2)))
      local widest = 0
      for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
        for _, line in ipairs(mark[4].virt_lines or {}) do
          local text = table.concat(vim.tbl_map(function(chunk)
            return chunk[1]
          end, line))
          widest = math.max(widest, vim.fn.strdisplaywidth(text))
        end
      end
      vim.cmd 'redraw' -- shows the sign column
      t.eq(widest, 30 - vim.fn.getwininfo(win)[1].textoff)
    end)
  end)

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

  t.test('a jump does not leave this tab for a window in another', function()
    inside(function(dir)
      view.plan_path = write(dir .. '/plan.md', { 'a', 'b', 'c' })
      vim.cmd.edit(view.plan_path)
      vim.cmd 'tabnew'
      local tab = vim.api.nvim_get_current_tabpage()
      jump(dir, thread('', view.plan_path, 3))
      t.eq(vim.api.nvim_get_current_tabpage(), tab)
    end)
  end)

  t.test('a thread float fits its wrapped text, and its title keeps the id', function()
    inside(function(dir)
      local item = thread(dir, ('deep/'):rep(30) .. 'file.txt', 1)
      item.messages[1].body = ('word '):rep(100)
      threads.show(item, {})
      local win = vim.api.nvim_get_current_win()
      t.eq(vim.api.nvim_win_get_height(win), vim.api.nvim_win_text_height(win, {}).all, 'height')
      local title = vim.api.nvim_win_get_config(win).title[1][1]
      t.eq({ title:find('t1  …', 1, true), title:find 'file%.txt $' ~= nil }, { 2, true }, title)
      t.eq(vim.fn.strdisplaywidth(title) <= vim.api.nvim_win_get_width(win), true, 'title width')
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
