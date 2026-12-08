-- Minimal test runner: `nvim -l tests/run.lua [filter]`.
-- No dependencies; specs are tests/**/*_spec.lua and use the globals below.

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = table.concat({ root .. "/lua/?.lua", root .. "/lua/?/init.lua", root .. "/tests/?.lua", package.path }, ";")
vim.opt.rtp:prepend(root)
vim.cmd("filetype on") -- `nvim -l` skips it; real editors have it

-- Hermetic: no plugins from this machine's data directory (site/, pack/), only the
-- optional ones below.
local data = vim.fn.stdpath("data") .. "/"
vim.opt.rtp = vim.tbl_filter(function(p)
  return p == root or not vim.startswith(p .. "/", data) -- keep this checkout wherever it lives
end, vim.opt.rtp:get())
vim.opt.packpath = {}

-- Optional plugins some specs drive (telescope.nvim, plenary.nvim): checkouts under
-- tests/deps/ (what CI clones), or directories listed in $RELAY_TEST_RTP (colon-separated).
for _, dir in ipairs(vim.fn.globpath(root .. "/tests/deps", "*", false, true)) do
  vim.opt.rtp:prepend(dir)
end
for dir in (vim.env.RELAY_TEST_RTP or ""):gmatch("[^:]+") do
  vim.opt.rtp:prepend(dir)
end

local filter = _G.arg and _G.arg[1] or nil
local passed, failed, failures = 0, 0, {}
local stack = {}

function _G.describe(name, fn)
  stack[#stack + 1] = name
  fn()
  stack[#stack] = nil
end

function _G.it(name, fn)
  local full = table.concat(stack, " › ") .. " › " .. name
  if filter and not full:find(filter, 1, true) then
    return
  end
  local ok, e = xpcall(fn, debug.traceback)
  if ok then
    passed = passed + 1
  else
    failed = failed + 1
    failures[#failures + 1] = full .. "\n    " .. tostring(e):gsub("\n", "\n    ")
  end
end

function _G.eq(expected, actual, msg)
  if not vim.deep_equal(expected, actual) then
    error(("%sexpected %s\n     got %s"):format(msg and (msg .. ": ") or "", vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

function _G.truthy(v, msg)
  if not v then
    error(msg or "expected a truthy value", 2)
  end
end

---A JSON file from tests/fixtures, decoded.
function _G.fixture(name)
  return vim.json.decode(table.concat(vim.fn.readfile(root .. "/tests/fixtures/" .. name), "\n"))
end

---Wait until fn() returns a value other than nil/false, or fail.
function _G.await(fn, ms, what)
  local got
  vim.wait(ms or 3000, function()
    got = fn()
    return got ~= nil and got ~= false
  end, 10)
  if got == nil or got == false then
    error("timed out waiting for " .. (what or "a result"), 2)
  end
  return got
end

---Property check over generated inputs: `gen(rng)` builds one case, `prop(case)` asserts.
---Seeded, so a failure reproduces; the failing case is printed.
function _G.property(n, gen, prop)
  local seed = tonumber(vim.env.RELAY_SEED) or 20261208
  math.randomseed(seed)
  for i = 1, n do
    local case = gen(math.random)
    local ok, e = pcall(prop, case)
    if not ok then
      error(("property failed on case %d (seed %d): %s\n    case: %s"):format(i, seed, e, vim.inspect(case)), 2)
    end
  end
end

local specs = vim.tbl_filter(function(f)
  return not f:find("/tests/deps/", 1, true) -- the optional plugins' own specs are not ours
end, vim.fn.globpath(root .. "/tests", "**/*_spec.lua", false, true))
table.sort(specs)
for _, spec in ipairs(specs) do
  local ok, e = xpcall(dofile, debug.traceback, spec)
  if not ok then
    failed = failed + 1
    failures[#failures + 1] = spec .. " (load)\n    " .. tostring(e)
  end
end

for _, f in ipairs(failures) do
  io.stderr:write("FAIL " .. f .. "\n\n")
end
io.stdout:write(("%d passed, %d failed\n"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
