-- Integration: a private tmux server, with `cat` standing in for Claude.
if vim.fn.executable("tmux") ~= 1 then
  io.stdout:write("skip tmux_spec: no tmux\n")
  return
end

local tmux_adapter = require("relay.shell.tmux")

local server = "relay-test-" .. vim.uv.os_getpid()
local TMUX = { "tmux", "-L", server, "-f", "/dev/null" }

local function tmux(args)
  return vim.system(vim.list_extend(vim.list_extend({}, TMUX), args), { text = true }):wait()
end

---Start a pane running `cat > out` and return its pane id and output path.
local function cat_pane()
  local out = vim.fn.tempname()
  local done = tmux({ "new-session", "-d", "-P", "-F", "#{pane_id}", "-x", "120", "-y", "30", "exec cat > " .. out })
  assert(done.code == 0, done.stderr)
  local pane = vim.trim(done.stdout)
  -- Wait until the pane actually runs cat.
  vim.wait(2000, function()
    return vim.trim(tmux({ "display-message", "-p", "-t", pane, "#{pane_current_command}" }).stdout) == "cat"
  end, 20)
  return pane, out
end

local function deliver(pane, text, delivery, commands)
  local got
  local target = { transport = "tmux", agent = "claude", pane = pane, window = "@0", cwd = "/", label = "test pane" }
  tmux_adapter.deliver(target, text, delivery, { tmux = TMUX, claude_commands = commands or { "cat" }, submit_delay_ms = 50 }, function(r)
    got = r
  end)
  vim.wait(3000, function()
    return got ~= nil
  end, 10)
  return got
end

local function read_eventually(path, want)
  local content
  vim.wait(3000, function()
    content = table.concat(vim.fn.filereadable(path) == 1 and vim.fn.readfile(path, "b") or {}, "\n")
    return content == want
  end, 20)
  return content
end

describe("tmux adapter (private server)", function()
  it("pastes a draft without pressing Enter", function()
    local pane, out = cat_pane()
    eq({ ok = true }, deliver(pane, "line one\nline two", "draft"))
    -- cat only sees complete lines: the first arrives, the second waits for an Enter.
    eq("line one\n", read_eventually(out, "line one\n"))
  end)

  it("submits with a separate Enter", function()
    local pane, out = cat_pane()
    eq({ ok = true }, deliver(pane, "ask this", "submit"))
    eq("ask this\n", read_eventually(out, "ask this\n"))
  end)

  it("refuses a pane that no longer runs the agent", function()
    local pane = cat_pane()
    eq({ ok = false, error = { kind = "target_gone", label = "test pane" } }, deliver(pane, "x", "draft", { "claude" }))
  end)

  it("refuses a pane that does not exist", function()
    eq("target_gone", deliver("%999", "x", "draft").error.kind)
  end)

  tmux({ "kill-server" })
end)
