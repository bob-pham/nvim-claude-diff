-- A test runner with no dependencies: nvim --headless -u NONE -l tests/run.lua
-- No plugins are loaded. Most suites use Neovim only as the Lua interpreter; view_test opens windows.
local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
package.path = ('%s/lua/?.lua;%s/lua/?/init.lua;%s'):format(root, root, package.path)

local passed, failed = 0, 0
local t = { decode = vim.json.decode, fixtures = {} }

local function show(value, depth)
  if type(value) == 'string' then
    return #value > 200 and ('%q... (%d bytes)'):format(value:sub(1, 200), #value) or ('%q'):format(value)
  elseif type(value) ~= 'table' or depth > 4 then
    return tostring(value)
  end
  local keys, parts = {}, {}
  for key in pairs(value) do
    keys[#keys + 1] = key
  end
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)
  for _, key in ipairs(keys) do
    parts[#parts + 1] = ('%s=%s'):format(tostring(key), show(value[key], depth + 1))
  end
  return '{' .. table.concat(parts, ', ') .. '}'
end

local function same(a, b)
  if type(a) ~= 'table' or type(b) ~= 'table' then
    return a == b
  end
  for key, value in pairs(a) do
    if not same(value, b[key]) then
      return false
    end
  end
  for key in pairs(b) do
    if a[key] == nil then
      return false
    end
  end
  return true
end

function t.eq(actual, expected, label)
  if not same(actual, expected) then
    error(('%sexpected %s, got %s'):format(label and label .. ': ' or '', show(expected, 0), show(actual, 0)), 2)
  end
end

function t.test(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    passed = passed + 1
    io.write('ok   ', name, '\n')
  else
    failed = failed + 1
    io.write(('FAIL %s\n     %s\n'):format(name, (tostring(err):gsub('\nstack traceback:.*', ''))))
  end
end

local names = {}
for name in vim.fs.dir(root .. '/tests/fixtures') do
  if name:match '%.json$' then
    names[#names + 1] = name
  end
end
table.sort(names)
for _, name in ipairs(names) do
  local file = assert(io.open(root .. '/tests/fixtures/' .. name, 'rb'))
  t.fixtures[#t.fixtures + 1] = vim.json.decode(file:read '*a')
  file:close()
end

for _, suite in ipairs { 'core_test', 'store_test', 'view_test' } do
  local ok, err = pcall(function()
    dofile(('%s/tests/%s.lua'):format(root, suite))(t)
  end)
  if not ok then
    failed = failed + 1
    io.write(('FAIL %s did not run: %s\n'):format(suite, err))
  end
end

io.write(('\n%d passed, %d failed\n'):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
